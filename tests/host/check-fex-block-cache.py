#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""The file format of FEX's translated-code cache (build/fex-patches/0002, option BlockCache).

A cache file holds machine code, so nothing damaged, cut off or made by another FEX build may come
out of it. Takes BlockCache.h and the file half of BlockCache.cpp out of the patch, builds them with
small stand-ins for FEX's headers under AddressSanitizer, and reads files that were flipped at every
byte, cut at every length, given bad sizes with valid checksums, and written with a full disk.
Threads sharing one cache run under ThreadSanitizer.
Also checks that the option is off by default and that both modules get the build id it relies on.
"""
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PATCH = next((ROOT / 'build/fex-patches').glob('0002-*.patch'), None)
failures = 0


def check(ok, text):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + text)
    failures += not ok


if PATCH is None:
    print('FAIL: build/fex-patches/0002-*.patch is missing')
    sys.exit(1)
files = {m[1]: m[2] for m in re.finditer(r'^diff --git a/(\S+) .*?\n(.*?)(?=^diff --git |\Z)',
                                         PATCH.read_text(), re.M | re.S)}


def added(path):
    return ''.join(line[1:] + '\n' for line in files[path].split('\n@@', 1)[1].splitlines()[1:] if line.startswith('+'))


option = added('FEXCore/Source/Interface/Config/Config.json.in')
check('"BlockCache": {' in option and '"Default": "0"' in option, 'the option is off by default')
for module in ('ARM64EC', 'WOW64'):
    check('-Wl,--build-id' in added(f'Source/Windows/{module}/CMakeLists.txt'), f'{module} is linked with a build id')

STUBS = {
    'FEXCore/fextl/memory.h': '#include <memory>\nnamespace fextl { template<class T> using unique_ptr = std::unique_ptr<T>; using std::make_unique; }',
    'FEXCore/fextl/vector.h': '#include <vector>\nnamespace fextl { template<class T> using vector = std::vector<T>; }',
    'FEXCore/fextl/unordered_set.h': '#include <unordered_set>\nnamespace fextl { template<class T> using unordered_set = std::unordered_set<T>; }',
    'FEXCore/Utils/MathUtils.h': '#include <cstdint>\ninline uint64_t AlignUp(uint64_t v, uint64_t a) { return (v + a - 1) / a * a; }\nnamespace FEXCore { using ::AlignUp; }',
    'Interface/Core/CPUBackend.h': '#include <cstdint>\nnamespace FEXCore::CPU { struct CPUBackend { struct JITCodeHeader { uint32_t OffsetToBlockTail; }; }; }',
    # Any hash that notices each changed bit will do
    'xxhash.h': '''#include <cstddef>
#include <cstdint>
inline uint64_t XXH3_64bits_withSeed(const void* d, size_t n, uint64_t h) {
  h ^= 0xcbf29ce484222325;
  for (size_t i = 0; i < n; i++) { h = (h ^ static_cast<const uint8_t*>(d)[i]) * 0x100000001b3; h ^= h >> 29; }
  return h;
}
inline uint64_t XXH3_64bits(const void* d, size_t n) { return XXH3_64bits_withSeed(d, n, 0); }
''',
}

MAIN = r'''
#include <cstdio>
#include <cstdlib>
#include <map>
#include <thread>
using namespace FEXCore;
using Bytes = std::vector<std::byte>;
static int Fails;
static void Check(bool ok, const char* text) { printf("%s: %s\n", ok ? "PASS" : "FAIL", text); Fails += !ok; }

struct Memory : BlockCacheStorage { // Contents is the file as it was opened, File as it is now
  Bytes& File; Bytes Opened; bool W; size_t Room;
  Memory(Bytes& F, bool W = true, size_t Room = ~size_t {}) : File(F), Opened(F), W(W), Room(Room) {}
  std::span<const std::byte> Contents() const override { return Opened; }
  bool IsWritable() const override { return W; }
  bool Write(uint64_t O, std::span<const std::byte> D) override {
    const size_t N = std::min(D.size(), Room); Room -= N;
    if (File.size() < O + N) File.resize(O + N);
    std::copy_n(D.begin(), N, File.begin() + O);
    return N == D.size();
  }
};
static const BlockCache::Key A {1, 2}, B {1, 3};
static BlockCache Open(Bytes& F, BlockCache::Key K = A, bool W = true, size_t Room = ~size_t {}) { return BlockCache {std::make_unique<Memory>(F, W, Room), K}; }

struct Sample { // Block n, recomputed to compare
  std::vector<uint8_t> Code; std::vector<BlockCache::Reloc> Relocs; std::vector<BlockCache::EntryPoint> Entries; std::vector<BlockCache::GuestRange> Ranges; std::vector<uint32_t> Pages;
  Sample(uint32_t n) : Code(12 + n % 3 * 4 + 32) {
    for (size_t i = 0; i < Code.size(); i++) Code[i] = n * 31 + i;
    for (uint32_t i = 0; i < n % 3; i++) Relocs.push_back({.Offset = 8 + i * 4, .RVA = n + i, .Type = BlockCache::RelocType(i), .Register = uint8_t(i), .Pad = 0});
    Entries.push_back({n * 16, 4}); Ranges.push_back({n * 16, 16}); Pages.push_back(n * 16 & ~4095u);
  }
  BlockCache::Block Get(uint64_t Hash) { return {.GuestHash = Hash, .Code = Code, .Relocs = Relocs, .EntryPoints = Entries, .Ranges = Ranges, .Pages = Pages}; }
};
template<typename T> static bool Same(std::span<T> a, std::span<T> b) { return a.size_bytes() == b.size_bytes() && !memcmp(a.data(), b.data(), a.size_bytes()); }

static void Add(Bytes& F, uint32_t From, uint32_t To, size_t Room = ~size_t {}) { auto C = Open(F, A, true, Room); for (uint32_t n = From; n < To; n++) C.Record(n * 16, 0, Sample(n).Get(n)); C.Save(); }
// Returns how many of blocks [0, N) are found; Wrong counts blocks that differ from what was saved
static int Wrong;
static uint32_t Count(Bytes& F, uint32_t N, BlockCache::Key K = A) {
  auto C = Open(F, K, false); uint32_t Found = 0;
  for (uint32_t n = 0; n < N; n++) for (auto* E = C.Find(n * 16, 0); E; E = C.FindNext(E)) {
    std::vector<uint64_t> Buffer; BlockCache::Block X; if (!C.Load(*E, Buffer, X)) continue;
    Sample S(n); auto Y = S.Get(n); Found++;
    Wrong += !(X.GuestHash == Y.GuestHash && Same(X.Code, Y.Code) && Same(X.Relocs, Y.Relocs) && Same(X.EntryPoints, Y.EntryPoints) && Same(X.Ranges, Y.Ranges) && Same(X.Pages, Y.Pages));
  }
  return Found;
}

// Guest threads share one cache. Record and Save may skip work when a lock is taken, the next Save or launch makes up for it.
static int Threads() {
  Bytes F; Add(F, 0, 200); { auto C = Open(F); std::vector<std::thread> T; std::atomic<int> Bad {};
    for (int t = 0; t < 4; t++) T.emplace_back([&] { for (uint32_t n = 0; n < 1000; n++) { if (auto* E = C.Find(n * 16, 0)) { std::vector<uint64_t> Buffer; BlockCache::Block X; Bad += !C.Load(*E, Buffer, X) || X.GuestHash != n; } else C.Record(n * 16, 0, Sample(n).Get(n)); if (n % 50 == 0) C.Save(); } });
    for (auto& t : T) t.join(); C.Save(); Wrong += Bad; }
  Add(F, 0, 1000); Check(Count(F, 1000) == 1000 && !Wrong, "four threads sharing a cache lose, repeat and damage nothing"); return Fails != 0;
}

int main(int argc, char**) {
  if (argc > 1) return Threads();
  Bytes F; Add(F, 0, 6); const size_t First = F.size(); Add(F, 6, 10); const Bytes Good = F;
  Check(Count(F, 10) == 10 && !Wrong, "blocks of two launches come back unchanged");
  Add(F, 0, 10); Check(F == Good, "known blocks are not written again");
  Check(Count(F, 10, B) == 0, "another FEX build, setting or CPU (another key) finds nothing");

  size_t Lost = 0;
  for (size_t i = 0; i < Good.size(); i++) for (int bit : {0, 7}) { F = Good; F[i] ^= std::byte(1 << bit); Lost += Count(F, 10) < 10; }
  Check(!Wrong && Lost > Good.size(), "a flipped bit anywhere loses blocks and never returns a changed one");

  uint32_t Repaired = 0;
  for (size_t n = 0; n < Good.size(); n++) { F.assign(Good.begin(), Good.begin() + n); Count(F, 10); Add(F, 0, 10); Repaired += Count(F, 10) == 10; }
  Check(!Wrong && Repaired == Good.size(), "a file cut at any length is safe, and the next launch completes it");

  // The key in the header is replaced, the chunks still belong to the old one
  F = Good; memcpy(&F[8], &B, sizeof(B)); Check(Count(F, 10, B) == 0, "chunks of another key stay invalid under a new header");

  // Sizes that lie, with checksums that match (AddressSanitizer watches the bounds)
  srand(1);
  for (int i = 0; i < 20000; i++) {
    F = Good; ChunkHeader H; const size_t Head = sizeof(FileHeader); memcpy(&H, &F[Head], sizeof(H)); std::vector<BlockCache::IndexEntry> Index(H.NumEntries); memcpy(Index.data(), &F[Head + sizeof(H)], Index.size() * sizeof(Index[0]));
    const size_t Payload = Head + sizeof(H) + Index.size() * sizeof(Index[0]); auto& E = Index[rand() % Index.size()]; const uint32_t Odd[] = {0, 1, 4, 24, 4096, 0x7fffffff, 0xfffffff0, 0xffffffff, uint32_t(rand())}; const uint32_t V = Odd[rand() % 9];
    if (i % 3 == 0) memcpy(&F[Payload + E.Offset + rand() % 6 * 4], &V, 4); else (i % 3 == 1 ? E.Offset : E.Size) = V;
    if (uint64_t {E.Offset} + E.Size <= F.size() - Payload) E.Checksum = XXH3_64bits(&F[Payload + E.Offset], E.Size);
    H.Checksum = ChunkChecksum(A, H, Index); memcpy(&F[Head], &H, sizeof(H)); memcpy(&F[Head + sizeof(H)], Index.data(), Index.size() * sizeof(Index[0]));
    auto C = Open(F, A, false); for (uint32_t n = 0; n < 10; n++) for (auto* X = C.Find(n * 16, 0); X; X = C.FindNext(X)) { std::vector<uint64_t> Buffer; BlockCache::Block Y; if (!C.Load(*X, Buffer, Y)) continue; for (auto& R : Y.Relocs) if (R.Offset + (R.Type == BlockCache::RelocType::GuestRIPMove ? 16 : 8) > Y.Code.size()) Wrong++; for (auto b : Y.Code) if (b == 255) Y.Code[0] ^= 1; }
  }
  Check(!Wrong, "sizes that lie, with valid checksums, stay in bounds");

  bool Safe = true;
  for (size_t Room = 0; Room < Good.size(); Room += 7) { F.clear(); Add(F, 0, 6, Room); Safe &= F.size() <= Room; Count(F, 10); Add(F, 0, 10); Safe &= Count(F, 10) == 10; }
  Check(!Wrong && Safe, "a full disk leaves a file the next launch can use and complete");

  F = Good; { auto C = Open(F, A, false); C.Record(5000, 0, Sample(11).Get(11)); C.Save(); } Check(F == Good, "a second process that can't write leaves the file alone");
  F.assign(BlockCache::MAX_FILE_SIZE - 100, std::byte {}); std::copy(Good.begin(), Good.end(), F.begin()); { auto C = Open(F); Check(C.NumEntries() == 10, "zeroes after the last chunk are ignored"); }

  F.clear(); { auto C = Open(F); std::vector<uint8_t> Big(1 << 20, 7); auto S = Sample(0); auto X = S.Get(0); X.Code = Big; for (uint32_t n = 0; n < 80; n++) { C.Record(n * 16, 0, X); C.Save(); } }
  Check(F.size() <= BlockCache::MAX_FILE_SIZE && F.size() > BlockCache::MAX_FILE_SIZE / 2, "a file stops growing at the limit");
  (void)First; return Fails != 0;
}
'''

source = added('FEXCore/Source/Interface/Core/BlockCache.cpp')
file_half = source[:source.index('namespace FEXCore::Context {')]
# Headers that only the other half needs
file_half = re.sub(r'#include (?:"Interface/(?!Core/CPUBackend)[^"]*"|<FEXCore/(?:HLE|Utils/LogManager|Utils/SHMStats)[^>]*>|<git_version\.h>)\n', '', file_half)
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    for name, text in {**STUBS, 'FEXCore/Core/BlockCache.h': added('FEXCore/include/FEXCore/Core/BlockCache.h')}.items():
        (tmp / name).parent.mkdir(parents=True, exist_ok=True)
        (tmp / name).write_text('#pragma once\n' + text)
    (tmp / 'test.cpp').write_text(file_half + MAIN)
    runs = {'all file checks': ('address,undefined', []), 'the thread check': ('thread', ['threads'])}
    builds = {name: subprocess.Popen(['clang++', '-std=c++20', '-O1', '-w', f'-fsanitize={kind}', '-I', str(tmp), str(tmp / 'test.cpp'),
                                      '-o', str(tmp / kind)], stderr=subprocess.PIPE, text=True) for name, (kind, _) in runs.items()}
    for name, (kind, args) in runs.items():
        errors = builds[name].communicate()[1]
        check(builds[name].returncode == 0, f'the file half of BlockCache.cpp builds on its own ({kind})')
        if builds[name].returncode:
            print(errors[-4000:])
            continue
        run = subprocess.run([str(tmp / kind), *args], capture_output=True, text=True,
                             env={**os.environ, 'UBSAN_OPTIONS': 'halt_on_error=1'})
        print(run.stdout, end='')
        check(run.returncode == 0, f'{name} passed' if not run.returncode else f'{name}: ' + run.stderr[-3000:])

print(f'check-fex-block-cache: {"OK" if not failures else f"{failures} FAILED"}')
sys.exit(1 if failures else 0)
