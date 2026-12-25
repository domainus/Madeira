#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Checking Steam files already on disk: right answers, and no wasted reading.

Compiles the production DepotDownloader.checkFile() with a counting pread and
lseek, and checks on temporary files:
  - good, damaged, short, missing and zero-filled chunks are each judged as a
    plain read-and-hash of the whole file judges them;
  - a small file asks for no more than its own length (a 16 MB buffer per file,
    filled byte by byte in a Debug build, cost 20 ms of CPU a file);
  - holes an interrupted download left are not read, except where the chunk
    expected there is all zeros: that one is read and passes;
  - a file system other than APFS, or one that cannot report holes, gets the same
    answers by reading everything;
  - a file compressed by the file system (stored outside its data) still passes.
No network. Needs macOS (APFS temporary folder), swiftc and python3.
"""
from pathlib import Path
import ctypes
import os
import stat
import struct
import subprocess
import sys
import tempfile
import zlib

if sys.platform != 'darwin':
    print('SKIP: needs macOS')
    raise SystemExit(0)

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/SwiftSteam/Content/DepotDownloader.swift').read_text()


def block(signature):
    start = source.index(signature)
    brace = source.index('{', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


def write_compressed(path, data):
    """A file as macOS stores a compressed one: zlib data in an attribute, none in the file."""
    value = b'fpmc' + struct.pack('<IQ', 3, len(data)) + zlib.compress(data, 9)
    path.write_bytes(b'')
    libc = ctypes.CDLL(None, use_errno=True)
    show_compression = 0x20
    if libc.setxattr(bytes(path), b'com.apple.decmpfs', value, ctypes.c_size_t(len(value)), 0, show_compression):
        raise OSError(ctypes.get_errno(), 'setxattr')
    os.chflags(path, stat.UF_COMPRESSED)
    assert path.read_bytes() == data


check = block('private nonisolated static func checkFile(')
assert 'repeating: 0, count: blockSize' not in check, 'the read buffer is filled one byte at a time in a Debug build'

code = r'''
import Foundation
import CommonCrypto
struct DepotManifest {
    struct ChunkEntry { let sha: Data; let offset: UInt64; let uncompressedSize: UInt32 }
}
// These shadow the C functions inside checkFile().
nonisolated(unsafe) var largestRead = 0, bytesRead = 0, seeks = 0
nonisolated(unsafe) var holesUnsupported = false, otherFileSystem = false
func pread(_ fd: Int32, _ buffer: UnsafeMutableRawPointer!, _ count: Int, _ offset: off_t) -> Int {
    largestRead = max(largestRead, count)
    let n = Darwin.pread(fd, buffer, count, offset)
    bytesRead += max(0, n)
    return n
}
func lseek(_ fd: Int32, _ offset: off_t, _ whence: Int32) -> off_t {
    seeks += 1
    if holesUnsupported { errno = ENOTTY; return -1 }
    return Darwin.lseek(fd, offset, whence)
}
func fstatfs(_ fd: Int32, _ volume: UnsafeMutablePointer<statfs>!) -> Int32 {
    let result = Darwin.fstatfs(fd, volume)
    if otherFileSystem { volume.pointee.f_fstypename.0 = CChar(UInt8(ascii: "x")) }
    return result
}
enum Harness {
''' + check + '\n' + block('private nonisolated static func sha1(') + r'''
    static func run(_ path: String, _ chunks: [DepotManifest.ChunkEntry]) -> [Bool] {
        largestRead = 0; bytesRead = 0; seeks = 0
        return try! checkFile(path, chunks: chunks)
    }
    static func hash(_ data: Data) -> Data { sha1(data) }
}
var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { print("FAIL: \(what)"); failures += 1 } }
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let MB = 1 << 20
func bytes(_ seed: Int, _ count: Int = MB) -> Data {
    var x = UInt64(seed) &* 0x9E3779B97F4A7C15 | 1
    var words = [UInt64](); words.reserveCapacity(count / 8 + 1)
    for _ in 0...(count / 8) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; words.append(x) }
    return words.withUnsafeBytes { Data($0.prefix(count)) }
}
func entry(_ data: Data, at offset: Int) -> DepotManifest.ChunkEntry {
    .init(sha: Harness.hash(data), offset: UInt64(offset), uncompressedSize: UInt32(data.count))
}
/// A file sized first, as prepare() does, with `parts` written into it.
func make(_ name: String, size: Int, _ parts: [(Int, Data)]) -> String {
    let path = folder.appendingPathComponent(name).path
    let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
    precondition(fd >= 0 && ftruncate(fd, off_t(size)) == 0)
    for (offset, data) in parts {
        precondition(data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(offset)) } == data.count)
    }
    close(fd)
    return path
}

// Small file: one read of its own length; one flipped byte fails it.
let small = bytes(1, 8000)
var path = make("small", size: 8000, [(0, small)])
check(Harness.run(path, [entry(small, at: 0)]) == [true], "a good small file fails")
check(largestRead == 8000, "a small file asks for \(largestRead) bytes")
var damaged = small; damaged[5000] ^= 1
path = make("damaged", size: 8000, [(0, damaged)])
check(Harness.run(path, [entry(small, at: 0)]) == [false], "a damaged small file passes")
path = make("zeroed", size: 8000, [])
check(Harness.run(path, [entry(small, at: 0)]) == [false], "an empty small file passes")
check(Harness.run(folder.appendingPathComponent("missing").path, [entry(small, at: 0)]) == [false], "a missing file passes")
path = make("short", size: 5000, [(0, small.prefix(5000))])
check(Harness.run(path, [entry(small, at: 0)]) == [false], "a short file passes")

// An interrupted download: 200 MB, of which 5 chunks were written. Chunk 1 is
// damaged on disk, chunk 100 half written; chunk 150 is all zeros in the game.
let count = 200, written = [0, 1, 2, 60, 100]
let content = (0..<count).map { $0 == 150 ? Data(count: MB) : bytes($0 + 10) }
let wanted = content.enumerated().map { entry($1, at: $0 * MB) }
var bad = content[1]; bad[MB - 1] ^= 0x80
let parts = written.map { ($0 * MB, $0 == 1 ? bad : $0 == 100 ? content[100].prefix(MB / 2) : content[$0]) }
path = make("partial", size: count * MB, parts)
let expected = (0..<count).map { [0, 2, 60, 150].contains($0) }
check(Harness.run(path, wanted) == expected, "a partly downloaded file is judged wrongly")
// One 16 MB block at each of the five places with something to hash, at most.
check(bytesRead <= 5 * 16 * MB, "holes are read: \(bytesRead / MB) MB of \(count) MB")
holesUnsupported = true
check(Harness.run(path, wanted) == expected, "wrong answers where the file system cannot report holes")
check(bytesRead >= count * MB && seeks == 1, "the fallback read \(bytesRead / MB) MB after \(seeks) questions")
holesUnsupported = false
otherFileSystem = true
check(Harness.run(path, wanted) == expected && bytesRead >= count * MB && seeks == 0, "holes are trusted outside APFS")
otherFileSystem = false
// Only some chunks still pending, as on a resume with a journal.
let some = [2, 59, 60, 61, 150, 199]
check(Harness.run(path, some.map { wanted[$0] }) == some.map { expected[$0] }, "a subset of chunks is judged wrongly")

// A complete file: every chunk passes and the holes question is never asked.
let full = Array(content[10..<40])
path = make("full", size: full.count * MB, full.enumerated().map { ($0 * MB, $1) })
check(Harness.run(path, full.enumerated().map { entry($1, at: $0 * MB) }).allSatisfy { $0 }, "a complete file fails")
check(seeks == 0, "a complete file asks \(seeks) times for holes")

// Compressed by the file system: SEEK_DATA finds nothing, yet the bytes are all there.
let packed = folder.appendingPathComponent("packed").path
check(lseek(open(packed, O_RDONLY), 0, SEEK_DATA) == -1, "the compressed fixture reports data")
check(Harness.run(packed, [entry(Data(String(repeating: "madeira ", count: 7500).utf8), at: 0)]) == [true], "a compressed file fails")
exit(failures == 0 ? 0 : 1)
'''

with tempfile.TemporaryDirectory(prefix='madeira-depot-verify-') as directory:
    folder = Path(directory)
    (folder / 'main.swift').write_text(code)
    (folder / 'files').mkdir()
    write_compressed(folder / 'files/packed', b'madeira ' * 7500)
    subprocess.run(os.environ.get('SWIFTC', 'swiftc').split() + ['-swift-version', '5', str(folder / 'main.swift'), '-o', str(folder / 'check')], check=True)
    result = subprocess.run([str(folder / 'check'), str(folder / 'files')], capture_output=True, text=True)
    print(result.stdout + result.stderr, end='')
    assert result.returncode == 0, 'checkFile() failed'
print('PASS: installed files are judged as a full read judges them; small files and undownloaded holes cost no extra reading')
