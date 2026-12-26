#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Reading a large game file or archive does not keep it in memory.

FileHandle's reads are autoreleased, so a loop that never suspends keeps every block
unless each read has its own autorelease pool: a 15 GB repair once ended Madeira.
Compiles the production readers (Epic and EA Repair, the zip reader itch.io, DLsite and
JAST use, DLsite's split archives) with tests/host/read-memory/main.swift, unoptimized
as the app ships, runs each on a 256 MB file and checks its result and its peak memory.

Needs swiftc on macOS.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / 'app/Madeira'
SOURCES = [APP / 'SwiftEpic/EpicFormats.swift', APP / 'SwiftEA/EAFormats.swift', APP / 'SwiftEA/EADownloader.swift',
           Path(__file__).parent / 'read-memory/main.swift']
SIZE, LIMIT = 256 << 20, 64
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def main():
    swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc')
    if sys.platform != 'darwin' or not swiftc:
        print('SKIP: needs swiftc on macOS')
        return
    work = Path(tempfile.mkdtemp(prefix='read-memory-'))
    try:
        library = (APP / 'DLsiteLibrary.swift').read_text()
        join = library[library.index('    static func joinSplitParts('):]
        join = join[:join.index('\n    }\n') + 7]
        (work / 'join.swift').write_text('import Foundation\nenum Join {\n' + join + '}\n')
        # Without the .7z half, which reads in C.
        zips = (APP / 'SwiftItch/ItchArchive.swift').read_text()
        (work / 'zip.swift').write_text(zips[:zips.index('// MARK: .7z')])
        driver = work / 'driver'
        built = subprocess.run([swiftc, '-swift-version', '5', '-Onone', '-o', str(driver), *map(str, SOURCES), str(work / 'join.swift'), str(work / 'zip.swift')],
                               capture_output=True, text=True)
        require(built.returncode == 0, 'the production readers compile' + built.stderr[-3000:] * (built.returncode != 0))
        if built.returncode:
            return

        big = work / 'big.bin'
        block = os.urandom(1 << 20)
        with open(big, 'wb') as f:
            for _ in range(SIZE >> 20):
                f.write(block)
        crc, sha1 = 0, hashlib.sha1()
        for _ in range(SIZE >> 20):
            crc = zlib.crc32(block, crc)
            sha1.update(block)
        archives = {}
        for name, method in (('stored', zipfile.ZIP_STORED), ('packed', zipfile.ZIP_DEFLATED)):
            archives[name] = work / f'{name}.zip'
            with zipfile.ZipFile(archives[name], 'w', method, compresslevel=0) as z:
                z.write(big, 'big.bin')
        entry = dict(name='big.bin', method=0, crc32=crc, compressedSize=SIZE, uncompressedSize=SIZE, localHeaderOffset=0)
        cases = (('Epic Repair', 'epic', big, sha1.hexdigest()), ('EA Repair', 'ea', big, 'true'),
                 ('a stored zip entry', 'zip', archives['stored'], str(SIZE)), ('a packed zip entry', 'zip', archives['packed'], str(SIZE)),
                 ('joining a split archive', 'join', big, 'joined'))
        for label, mode, source, answer in cases:
            out = work / 'out'
            r = subprocess.run([str(driver), mode, str(source), str(out), json.dumps(entry)], capture_output=True, text=True)
            lines = r.stdout.split()
            made = [p for p in ([out / 'big.bin'] if mode == 'zip' else [out] if mode == 'join' else [])]
            same = all(p.stat().st_size == SIZE * (2 if mode == 'join' else 1) for p in made)
            peak = int(lines[-1]) if r.returncode == 0 else -1
            require(r.returncode == 0 and lines[0] == answer and same, f'{label}: the result is right {r.stderr[-300:]}')
            require(0 <= peak < LIMIT, f'{label}: {peak} MB at most for {SIZE >> 20} MB')
            shutil.rmtree(out, ignore_errors=True) if out.is_dir() else out.unlink(missing_ok=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)


main()
print('\nAll read memory checks passed.' if failures == 0 else f'\n{failures} read memory check(s) failed.')
sys.exit(1 if failures else 0)
