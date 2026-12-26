#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""An interrupted Epic, GOG or EA download goes on where it stopped.

Compiles the production downloaders with tests/host/store-resume/main.swift, as the
app ships them (unoptimized), and downloads small games from a server here that
stops, drops connections and lies. Every case compares the installed files byte for
byte, and most count what the server sent.

* Epic, GOG: a pause or a kill at the start, in the middle and at the last chunk; an
  unfinished file that is damaged, cut, too long, complete, of an older build or no
  longer needed; a full disk; expired addresses; a file whose own checksum is wrong.
* EA: drops at the start, in the middle and at the last byte; answers that ignore the
  range, give another one, refuse it or come from a changed archive; wrong bytes.

Needs swiftc on macOS. Never contacts a store.
"""
import hashlib
import io
import json
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
import zlib
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / 'app/Madeira'
SOURCES = [APP / 'SwiftEpic/EpicFormats.swift', APP / 'SwiftEpic/EpicDownloader.swift', APP / 'SwiftGOG/GOGDownloader.swift',
           APP / 'SwiftEA/EAFormats.swift', APP / 'SwiftEA/EADownloader.swift', Path(__file__).parent / 'store-resume/main.swift']
CHUNK = 50_000
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


class Server(ThreadingHTTPServer):
    """GET and HEAD of `files` by path; `rule(name, first, count)` may change an answer."""
    daemon_threads = True
    request_queue_size = 128

    def __init__(self):
        self.files, self.rule, self.lock = {}, None, threading.Lock()
        self.reset()
        super().__init__(('127.0.0.1', 0), Handler)
        threading.Thread(target=self.serve_forever, daemon=True).start()
        self.base = f'http://127.0.0.1:{self.server_port}/'

    def reset(self):
        self.sent, self.requests = 0, {}

    def handle_error(self, *args):
        pass


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.do_GET(body=False)

    def do_GET(self, body=True):
        server, name = self.server, self.path.lstrip('/')
        data, status, headers, cut = server.files.get(name.split('/')[-1]), 200, {'ETag': '"1"'}, None
        first, last = 0, len(data or b'') - 1
        asked = re.match(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if asked:
            first, last, status = int(asked[1]), min(last, int(asked[2])), 206
        with server.lock:
            count = server.requests[name] = server.requests.get(name, 0) + body
        if data is None:
            status = 404
        change = server.rule(name, first, count) if server.rule and body else None
        if change:
            status, cut = change.get('status', status), change.get('cut')
            headers.update(change.get('headers', {}))
            data = change.get('data', data)
            if status == 200:
                first, last = 0, len(data) - 1
            first += change.get('shift', 0)
        payload = data[first:last + 1] if status in (200, 206) else b''
        if cut == 0:
            self.close_connection = True
            return
        self.send_response(status)
        self.send_header('Content-Length', str(len(payload)))
        if status == 206:
            self.send_header('Content-Range', f'bytes {first}-{last}/{len(data)}')
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        if body:
            out = payload if cut is None else payload[:cut]
            self.wfile.write(out)
            with server.lock:
                server.sent += len(out)
        if cut is not None and cut < len(payload):
            time.sleep(0.1)   # URLSession throws away what came just before a drop
            self.close_connection = True


class Build:
    """Files cut into chunks. Epic's cross file borders; GOG's start with each file."""

    def __init__(self, store, files):
        self.store, self.files, self.chunks, self.list = store, files, [], []
        self.packed = {}
        stream, known = b''.join(files.values()), {}

        def chunk(data):
            sha1 = hashlib.sha1(data).digest()
            if sha1 not in known:
                known[sha1] = len(self.chunks)
                packed = zlib.compress(data, 1)
                if store == 'epic':
                    packed = (struct.pack('<IIII', 0xB1FE3AA2, 3, 66, len(packed)) + struct.pack('<IIII', int.from_bytes(sha1[:4], 'big'), 2, 3, 4)
                              + bytes(8) + b'\1' + sha1 + b'\2' + struct.pack('<I', len(data)) + packed)
                digest = hashlib.md5(packed).hexdigest()
                self.chunks.append(dict(sha1=sha1.hex(), md5=hashlib.md5(data).hexdigest(), packedMD5=digest, size=len(data), packed=len(packed)))
                self.packed[sha1.hex() if store == 'epic' else digest] = packed
            return known[sha1]

        at = 0
        for name, data in files.items():
            parts, end = [], at + len(data)
            while store == 'epic' and at < end:
                start = at // CHUNK * CHUNK
                window = stream[start:start + CHUNK]
                size = min(end, start + len(window)) - at
                parts.append([chunk(window), at - start, size])
                at += size
            for lo in range(0, len(data) if store == 'gog' else 0, CHUNK):
                piece = data[lo:lo + CHUNK]
                parts.append([chunk(piece), 0, len(piece)])
            at = end
            self.list.append(dict(name=name, sha1=hashlib.sha1(data).hexdigest(), md5=hashlib.md5(data).hexdigest(), parts=parts))


class Game:
    """One install folder, its server and the driver runs on it."""

    def __init__(self, work, driver, store, label, build=None):
        self.store, self.label, self.build, self.driver = store, f'{store}: {label}', build, driver
        self.home = work / re.sub(r'\W+', '-', self.label)
        self.home.mkdir()
        self.folder = self.home / 'game'
        self.server = Server()
        if build:
            self.server.files = dict(build.packed)

    def start(self, **more):
        spec = dict(store=self.store, base=self.server.base, folder=str(self.folder), journal=str(self.home / 'journal/game.journal'))
        if self.build:
            spec.update(chunks=self.build.chunks, files=self.build.list)
        else:
            spec['base'] += 'build.zip'
        spec.update(more)
        path = self.home / 'spec.json'
        path.write_text(json.dumps(spec))
        self.server.reset()
        self.process = subprocess.Popen([str(self.driver), str(path)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def finish(self):
        out, _ = self.process.communicate(timeout=60)
        return json.loads(out or '{"ok": false, "killed": true}')

    def run(self, **more):
        self.start(**more)
        return self.finish()

    def interrupt(self, parts, how='pause'):
        """Downloads the first `parts` parts of the big file, then pauses or kills the run."""
        big, gate = next(f for f in self.build.list if f['name'] == BIG), threading.Event()
        key = 'sha1' if self.store == 'epic' else 'packedMD5'
        later = {self.build.chunks[p[0]][key] for p in big['parts'][parts:]}
        size = sum(p[2] for p in big['parts'][:parts])
        self.server.rule = lambda name, first, count: gate.wait(30) and {'cut': 0} if name.split('/')[-1] in later else None
        self.start()
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and not (self.part.exists() and self.part.stat().st_size >= size):
            time.sleep(0.005)
        if how == 'kill':
            self.process.kill()
        result = self.finish_paused() if how == 'pause' else self.finish()
        gate.set()
        self.server.rule = None
        return result

    def finish_paused(self):
        out, _ = self.process.communicate('pause\n', timeout=60)
        return json.loads(out)

    @property
    def part(self):
        return self.folder / 'Data/.big.bin.madeira-part'

    def tree(self):
        return {str(p.relative_to(self.folder)): p.read_bytes() for p in self.folder.rglob('*') if p.is_file()}

    def chunks_sent(self):
        return sum(self.server.requests.values())

    def require(self, ok, what, result=None):
        require(ok, f'{self.label}: {what}' + ('' if ok else f' {result} sent={self.server.sent} requests={self.chunks_sent()}'))


rng = random.Random(11)
BIG = 'Data/big.bin'
FILES = {'a.txt': rng.randbytes(7_000), BIG: rng.randbytes(1_000_000), 'Data/Sub/z.txt': rng.randbytes(60_000), 'empty': b''}


def chunked(work, driver, store):
    build = Build(store, FILES)
    count = len(next(f for f in build.list if f['name'] == BIG)['parts'])
    whole = len(build.chunks)
    # The big file's first part is a piece of an Epic chunk: it has no checksum of its own, and
    # neither has the chunk the file ends in.
    extra = 1 if store == 'epic' else 0

    def game(label):
        return Game(work, driver, store, label, build)

    def interrupted():
        for how in ('pause', 'kill'):
            # Epic's first part comes with the file before it.
            for label, parts in (('before its first new chunk', extra), ('in the middle', count // 2), ('at the last chunk', count - 1)):
                g = game(f'{how} {label}')
                stopped = g.interrupt(parts, how)
                kept = g.part.exists()
                r = g.run()
                left = whole - parts + 1 if store == 'epic' else whole - 1 - parts
                g.require(stopped.get('paused' if how == 'pause' else 'killed') and kept and r['ok'] and g.tree() == FILES
                          and g.chunks_sent() <= left, f'the rest is fetched, not the file again ({g.chunks_sent()} of {whole} chunks)', r)

    def quick():
        g = game('paused and resumed quickly')
        total = 0
        for parts in (2, 3, 3, 6, 9, 9, 15):
            g.interrupt(parts)
            total += g.chunks_sent()
        r = g.run()
        g.require(r['ok'] and g.tree() == FILES, 'the files are right after seven pauses', r)
        # The server holds back what each run may not have, so only the window's requests repeat.
        g.require(g.chunks_sent() <= whole - 15 + extra, f'the last run fetches only the rest ({g.chunks_sent()})', r)

    def leftovers():
        big = FILES[BIG]
        damaged = bytearray(big[:600_000])
        damaged[250_000] ^= 1
        old = bytearray(big)
        old[:300_000] = rng.randbytes(300_000)
        for label, content, most in (
                ('damaged', bytes(damaged), whole - 11 + 1 + extra), ('cut inside a chunk', big[:612_345], whole - 11 + extra),
                ('too long', big + b'more' * 9_000, whole - count + 2 * extra), ('complete, not renamed', big, whole - count + 2 * extra),
                ('of an older build', bytes(old) + b'tail', whole - count + 7 + extra), ('of another file', rng.randbytes(1_200_000), whole),
                ('empty', b'', whole)):
            g = game(f'an unfinished file {label}')
            g.part.parent.mkdir(parents=True)
            g.part.write_bytes(content)
            r = g.run()
            g.require(r['ok'] and g.tree() == FILES and g.chunks_sent() <= most, f'{g.chunks_sent()} of {whole} chunks fetched', r)

    def abandoned():
        g = game('abandoned files')
        g.run()
        for path in ('Data/.big.bin.madeira-part', 'Data/.gone.bin.madeira-part', 'Old/Folder/.x.madeira-part'):
            (g.folder / path).parent.mkdir(parents=True, exist_ok=True)
            (g.folder / path).write_bytes(b'x' * 100)
        r = g.run(previous=build.list)
        g.require(r['ok'] and r['kept'] == len(FILES) and g.tree() == FILES and g.server.sent == 0, 'removed when no file needs them', r)

    def failing():
        g = game('no server')
        g.interrupt(count // 2)
        g.server.rule = lambda *a: {'status': 503}
        r = g.run()
        message = 'A game file could not be downloaded from ' + ('Epic (chunk("http 503"))' if store == 'epic' else 'GOG (chunk("http 503"))')
        g.require(not r['ok'] and r.get('error', '').startswith(message[:40]) and '503' in r['error'] and g.part.exists(), 'today\'s message, and the file stays', r)
        g.require(max(g.server.requests.values()) <= 6, 'a chunk is asked for six times at most', r)
        g.server.rule = None
        r = g.run()
        g.require(r['ok'] and g.tree() == FILES and g.chunks_sent() <= whole - count // 2 + extra, 'then it goes on', r)

        g = game('connections that drop inside chunks')
        g.server.rule = lambda name, first, n: {'cut': rng.randrange(1, 40_000)} if n % 3 else None
        r = g.run()
        g.require(r['ok'] and g.tree() == FILES, 'the files are right', r)

        g = game('a write fails')
        r = g.run(fileSizeLimit=500_000)
        g.require(not r['ok'] and 'error' in r and not g.part.exists(), 'the file goes, so a full disk gets its space back', r)

        if store == 'gog':
            g = game('expired addresses')
            g.interrupt(count // 2)
            g.server.rule = lambda name, *a: {'status': 403} if name.startswith('signed1') else None
            r = g.run()
            g.require(r['ok'] and g.tree() == FILES, 'renewed, and the file goes on', r)

    def wrong():
        g = game('a wrong checksum for the whole file')
        g.interrupt(count // 2)
        files = [dict(f, sha1='11' * 20, md5='11' * 16) if f['name'] == BIG else f for f in build.list]
        r = g.run(files=files)
        g.require(not r['ok'] and 'checksum' in r.get('error', '') and max(g.server.requests.values()) <= 2 and not g.part.exists(),
                  'the file starts over once, then stops', r)

    return [interrupted, quick, leftovers, abandoned, failing, wrong]


def ea(work, driver):
    files = {'Game/packed.bin': rng.randbytes(20_000) * 9 + rng.randbytes(500_000), 'Game/stored.bin': rng.randbytes(400_000), 'Game/small.txt': b'x' * 50}
    archive = io.BytesIO()
    with zipfile.ZipFile(archive, 'w') as z:
        for name, data in files.items():
            z.writestr(name, data, compress_type=zipfile.ZIP_STORED if 'stored' in name else zipfile.ZIP_DEFLATED)
        entries = {i.filename: (i.header_offset, i.compress_size) for i in z.infolist()}
    archive = archive.getvalue()
    starts = {offset: name for name, (offset, _) in entries.items()}
    # Every packed byte once, the table of contents and the local headers.
    once = sum(size for _, size in entries.values()) + min(len(archive), 256 << 10) + 5_000

    def owner(first):
        """The entry a range belongs to, and how far into the entry it starts; None for the table of contents."""
        for offset in sorted(starts, reverse=True):
            if first >= offset:
                return (starts[offset], first - offset) if first < offset + 30 + len(starts[offset]) + entries[starts[offset]][1] else None
        return None

    def game(label, rule):
        g = Game(work, driver, 'ea', label)
        g.server.files = {'build.zip': archive}
        seen, lock = {}, threading.Lock()

        def apply(name, first, count):
            mine = owner(first)
            if len(archive) - first <= 30 or not mine:
                return None
            with lock:
                n = seen[mine[0]] = seen.get(mine[0], 0) + 1
            return rule(mine[0], mine[1], n)
        # The first request reads the table of contents.
        g.server.rule = lambda name, first, count: None if count == 1 else apply(name, first, count)
        g.seen = seen
        return g

    def drops():
        for label, cut in (('before the first byte', 0), ('inside the header', 11), ('after the header', 60), ('in the middle', 90_000)):
            g = game(f'drop {label}', lambda name, at, n, cut=cut: {'cut': cut} if n == 1 else None)
            r = g.run()
            g.require(r['ok'] and g.tree() == files and g.server.sent <= once + cut, 'the rest is fetched', r)
        g = game('drop at the last byte', lambda name, at, n: {'cut': 30 + len(name) + entries[name][1] - 1} if n == 1 else None)
        r = g.run()
        g.require(r['ok'] and g.tree() == files and g.server.sent <= once + entries['Game/stored.bin'][1], 'only the last byte is asked for again', r)
        g.require(all(n == 2 for n in g.seen.values()), 'one more request a file', g.seen)
        g = game('a drop every 30 KB', lambda name, at, n: {'cut': 30_000})
        r = g.run()
        g.require(r['ok'] and g.tree() == files and g.server.sent <= once * 5 // 4,
                  f'a link that moves forward finishes ({g.server.sent} of {once} bytes)', r)

    def answers():
        cases = (('ignores the range', {'status': 200}), ('gives another range', {'shift': 777}), ('refuses the range', {'status': 416}),
                 ('has expired the address', {'status': 403}))
        for label, answer in cases:
            g = game(f'a server that {label} once', lambda name, at, n, answer=answer: {'cut': 90_000} if n == 1 else answer if n == 2 and at else None)
            r = g.run()
            g.require(r['ok'] and g.tree() == files and g.server.sent <= once + len(archive) * 2, 'the files are right', r)
        g = game('the archive has a new ETag', lambda name, at, n: {'cut': 90_000} if n == 1 else {'headers': {'ETag': '"2"'}})
        r = g.run()
        big = [n for name, n in g.seen.items() if name != 'Game/small.txt']
        g.require(r['ok'] and g.tree() == files and all(n == 3 for n in big), 'its files start over', r)
        other = bytes(b ^ 0x55 for b in archive)
        g = game('the archive became another one', lambda name, at, n: {'cut': 90_000} if n == 1 else {'headers': {'ETag': '"2"'}, 'data': other})
        r = g.run()
        g.require(not r['ok'] and r.get('error', '').startswith('A game file could not be downloaded from EA') and not (g.folder / 'Game/stored.bin').exists(),
                  'nothing wrong is installed', r)

    def ends():
        # 503, not a dropped connection: URLSession repeats a request by itself when that gets no answer.
        g = game('no server', lambda name, at, n: {'status': 503})
        r = g.run()
        g.require(not r['ok'] and '(HTTP 503)' in r.get('error', '') and set(g.seen.values()) == {12}, 'today\'s message after today\'s attempts', r)
        g = game('a server that dies', lambda name, at, n: {'cut': 90_000} if n == 1 else {'status': 503})
        r = g.run()
        g.require(not r['ok'] and max(g.seen.values()) <= 13, 'the attempts end', (r, g.seen))
        g = game('new tags and drops for ever', lambda name, at, n: {'cut': 90_000, 'headers': {'ETag': f'"{n}"'}})
        r = g.run()
        g.require(not r['ok'] and max(g.seen.values()) <= 40, 'the attempts end', (r, g.seen))
        damaged = bytearray(archive)
        damaged[entries['Game/stored.bin'][0] + 5_000] ^= 1
        g = game('wrong bytes', lambda name, at, n: {'data': bytes(damaged)})
        r = g.run()
        g.require(not r['ok'] and 'checksum stored.bin' in r.get('error', '') and g.seen['Game/stored.bin'] == 2
                  and set(g.tree()) == set(files) - {'Game/stored.bin'}, 'that file is fetched twice, the others install', (r, g.seen))
        broken = archive[:entries['Game/packed.bin'][0] + 60_000] + b'\xff' * 5_000 + archive[entries['Game/packed.bin'][0] + 65_000:]
        g = game('bytes that do not unpack', lambda name, at, n: {'data': broken})
        r = g.run()
        g.require(not r['ok'] and g.seen['Game/packed.bin'] == 2 and set(g.tree()) == set(files) - {'Game/packed.bin'}, 'the same', (r, g.seen))
        g = game('wrong bytes once', lambda name, at, n: {'data': bytes(damaged)} if n == 1 else None)
        r = g.run()
        g.require(r['ok'] and g.tree() == files, 'the second copy is right', r)

    def stops():
        gate = threading.Event()
        g = game('kill', lambda name, at, n: {'cut': 90_000} if n == 1 else gate.wait(30) and {'cut': 0})
        g.start()
        part = g.folder / 'Game/.stored.bin.madeira-part'
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and not (part.exists() and part.stat().st_size > 80_000):
            time.sleep(0.005)
        g.process.kill()
        g.finish()
        kept = part.exists()
        (g.folder / 'Game/.old.bin.madeira-part').write_bytes(b'old')
        gate.set()
        g.server.rule = None
        r = g.run()
        g.require(kept and r['ok'] and g.tree() == files, 'the next run installs every file and removes what was left', r)

    return [drops, answers, ends, stops]


def main():
    swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc')
    if sys.platform != 'darwin' or not swiftc:
        print('SKIP: needs swiftc on macOS')
        return
    work = Path(tempfile.mkdtemp(prefix='store-resume-'))
    try:
        driver = work / 'driver'
        built = subprocess.run([swiftc, '-swift-version', '5', '-Onone', '-o', str(driver), *map(str, SOURCES)], capture_output=True, text=True)
        require(built.returncode == 0, 'the production downloaders compile' + built.stderr[-3000:] * (built.returncode != 0))
        if built.returncode == 0:
            cases = chunked(work, driver, 'epic') + chunked(work, driver, 'gog') + ea(work, driver)
            with ThreadPoolExecutor(6) as pool:
                for done in [pool.submit(case) for case in cases]:
                    done.result()
    finally:
        shutil.rmtree(work, ignore_errors=True)


main()
print('\nAll store resume checks passed.' if failures == 0 else f'\n{failures} store resume check(s) failed.')
sys.exit(1 if failures else 0)
