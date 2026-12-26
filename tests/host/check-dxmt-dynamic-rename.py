#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Renaming a dynamic buffer does not walk its retired names
(build/dxmt-patches/0004-dynamic-rename-no-walk.patch).

DXMT gives a dynamic buffer a new name (Metal buffer) on every
Map(WRITE_DISCARD) and whole-buffer UpdateSubresource, and keeps the old names
until the GPU is done with them. Each rename walked all of them, so a constant
buffer updated once per draw cost draws x draws a frame. The patch bisects the
list, and keeps the walk for a list that is not sorted by sequence id.

Compiles the pinned and the patched dxmt_dynamic.cpp against small fakes and
checks, under ASan and UBSan:
- thousands of random programs (bursts, command lists, frames in flight, a GPU
  that stalls, ids read before another thread's commit, instances beyond the
  statistics table) make the same decisions in both: which name each rename
  gets, when it is new, which names are freed and when, and every statistic but
  the duplicate count;
- neither frees or hands out a name the GPU may still use;
- the same with DXMT_DYN_KEEP set, and with MADEIRA_DYN_BISECT=0;
- a rename looks at a few names, not at all of them (it counts, no timing);
- the object keeps its size, so no other file's idea of it changes;
and under TSan that a game thread, two recording threads and the thread that
releases command lists can share one buffer.
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
NAME = '0098-dynamic-rename-no-walk.patch'
patches = sorted((root / 'build/dxmt-patches').glob('*.patch'))
patch = (root / 'build/dxmt-patches' / NAME).read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


files = [l.split(' b/')[-1] for l in patch.splitlines() if l.startswith('diff --git')]
check(files == ['src/dxmt/dxmt_dynamic.cpp', 'src/dxmt/dxmt_dynamic.hpp'], 'touches dxmt_dynamic only')
check('"env.MADEIRA_DYN_BISECT": {' in (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8') and
      'ConfigOption(key: "env.MADEIRA_DYN_BISECT"' in
      (root / 'app/Madeira/ConfigCatalog.generated.swift').read_text(encoding='utf-8'),
      'catalog lists env.MADEIRA_DYN_BISECT')

FAKES = {
    'thread.hpp': '#pragma once\n#include <mutex>\nnamespace dxmt { using mutex = std::mutex; }\n',
    'util_env.hpp': '''#pragma once
#include <cstdlib>
#include <string>
namespace dxmt::env { inline std::string getEnvVar(const char *n) { const char *v = std::getenv(n); return v ? v : ""; } }
''',
    'log/log.hpp': '#pragma once\n#define ERR(...) ((void)0)\n',
    'dxmt_texture.hpp': '''#pragma once
#include "dxmt_buffer.hpp"
namespace dxmt {
enum class TextureAllocationFlag : uint32_t { A };
struct TextureAllocation { void *mappedMemory = nullptr; void incRef() {} void decRef() {} };
struct Texture {
  TextureAllocation *current() { return nullptr; }
  Rc<TextureAllocation> allocate(Flags<TextureAllocationFlag>) { return {}; }
};
}
''',
    'dxmt_buffer.hpp': '''#pragma once
#include <atomic>
#include <cstdint>
#include "rc/util_rc_ptr.hpp"
#include "thread.hpp"
#include "util_flags.hpp"
namespace dxmt {
enum class BufferAllocationFlag : uint32_t { A };
inline std::atomic<uint64_t> g_looks{0};           // names a rename looked at
struct Bytes { uint64_t v; operator uint64_t() const { g_looks.fetch_add(1, std::memory_order_relaxed); return v; } };
struct BufferAllocation {
  uint64_t id; Bytes census_bytes_;
  std::atomic<uint64_t> busy_until{0};             // the GPU may read this name until it has completed that id
  std::atomic<uint32_t> refs{0};
  static inline void (*destroyed)(BufferAllocation *) = nullptr;
  void incRef() { refs.fetch_add(1, std::memory_order_relaxed); }
  void decRef() { if (refs.fetch_sub(1, std::memory_order_acq_rel) == 1) { if (destroyed) destroyed(this); delete this; } }
  bool hasSuballocatoin(uint32_t) const { return false; }
  void *mappedMemory(uint32_t) const { return nullptr; }
};
struct Buffer {
  uint64_t length_; std::atomic<uint64_t> next{0}; Rc<BufferAllocation> first;
  Buffer(uint64_t l) : length_(l), first(make()) {}
  BufferAllocation *make() { return new BufferAllocation{next++, {length_ < 256 ? 256 : length_}}; }
  uint64_t length() { return length_; }
  BufferAllocation *current() { return first.ptr(); }
  Rc<BufferAllocation> allocate(Flags<BufferAllocationFlag>, const char *) { return make(); }
};
}
''',
    'dxmt_mem_census.hpp': '''#pragma once
#include <atomic>
#include <cstdint>
namespace dxmt {
using A = std::atomic<uint64_t>;
enum { DYN_CENSUS_SLOTS = 64 };
struct DynStat { A length, push_update, push_recycle, pops, reuse_hit, reuse_miss, depth, eligible_n, eligible_bytes,
                 inelig_n, inelig_bytes, wfa_min, wfa_max, dup_ptrs, trimmed_n, trimmed_bytes; };
struct MemCensus { A dyn_reuse_hit, dyn_reuse_miss, dyn_fifo_depth, dyn_fifo_depth_max, dyn_seq_current,
                   dyn_seq_coherent, dyn_seq_lag_max; };
struct LiveCount { A created, destroyed; };
inline DynStat g_dyn_stats[DYN_CENSUS_SLOTS];
inline MemCensus g_mem_census;
inline LiveCount g_live_dynbuf;
inline std::atomic<uint32_t> g_dyn_next_id{0};
inline A g_trim_total_n, g_trim_total_bytes, g_trim_regret;
inline void mem_census_report(const char *) {}
}
''',
}

# Built once with each dxmt_dynamic.cpp, in a namespace each.
DRIVER = r'''
#include "dxmt_dynamic.cpp"
#include <cstdio>
#include <deque>
#include <random>
#include <thread>
#include <vector>
using namespace dxmt;
typedef std::vector<uint64_t> Trace;
static Trace *g_trace;
static uint64_t g_coherent;
static std::atomic<uint64_t> g_unsafe{0};
static Flags<BufferAllocationFlag> kFlags(BufferAllocationFlag::A);

static void onDestroy(BufferAllocation *a) {
  if (!g_trace) return;
  if (a->busy_until > g_coherent) g_unsafe++;
  g_trace->push_back(1000000 + a->id);
}

// One buffer's life. Everything the allocator decides goes into the trace.
extern "C" uint64_t NAME(random)(uint64_t seed, Trace *trace) {
  std::mt19937_64 rng(seed);
  auto pick = [&](uint64_t n) { return rng() % n; };
  g_dyn_next_id = pick(8) ? 3 : DYN_CENSUS_SLOTS + 5;   // the second has no row in the statistics table
  const bool lists = pick(2), races = pick(2);
  const uint64_t per_frame = 1 + pick(pick(4) ? 40 : 400), flight = 1 + pick(8), commit = 1 + pick(per_frame);
  for (auto &s : g_dyn_stats) { s.trimmed_n = 0; s.trimmed_bytes = 0; s.reuse_hit = 0; s.reuse_miss = 0; }
  g_trim_total_n = 0; g_trim_total_bytes = 0; g_trim_regret = 0; g_unsafe = 0; g_coherent = 0; g_trace = nullptr;
  BufferAllocation::destroyed = onDestroy;
  {
    Rc<DynamicBuffer> d;
    Buffer buffer(16u << pick(13));
    d = new DynamicBuffer(&buffer, kFlags);
    g_trace = trace;
    struct List { std::vector<Rc<BufferAllocation>> names; uint64_t release_at; };
    std::deque<List> executed;
    uint64_t seq = 1, done = 0;
    const DynStat &st = g_dyn_stats[d->census_id_ < DYN_CENSUS_SLOTS ? d->census_id_ : 0];
    auto allocate = [&](uint64_t coherent) {
      bool fresh = false;
      g_coherent = coherent;
      auto a = d->allocate(coherent, &fresh);
      if (a->busy_until > coherent) g_unsafe++;
      a->busy_until = ~0ull;
      for (uint64_t v : {a->id, (uint64_t)fresh, st.depth.load(), st.eligible_n.load(), st.eligible_bytes.load(),
                         st.inelig_n.load(), st.inelig_bytes.load(), st.wfa_min.load(), st.wfa_max.load(),
                         st.trimmed_n.load(), st.trimmed_bytes.load(), g_trim_total_n.load(),
                         g_trim_total_bytes.load(), g_trim_regret.load(), g_mem_census.dyn_fifo_depth.load()})
        trace->push_back(v);
      return a;
    };
    bool owned = false;
    for (uint64_t i = 0; i < per_frame * (flight + 4) && i < 600; i++) {
      if (i % commit == 0) seq++;
      // The GPU follows `flight` commits behind, sometimes stops, sometimes catches up.
      const uint64_t target = seq > flight ? seq - flight : 0;
      if (pick(16)) done = std::max(done, target);
      if (!pick(200)) done = seq - 1;
      // A recording thread may still hold an older coherent id than the game thread's last one.
      const uint64_t coherent = lists && done > 2 && !pick(5) ? done - pick(3) : done;
      if (lists && !pick(20)) {
        List l;
        for (uint64_t n = 1 + pick(std::min<uint64_t>(per_frame, 60)); n; n--) l.names.push_back(allocate(coherent));
        if (!owned) d->immediateName()->busy_until = seq;
        d->updateImmediateName(seq, Rc(l.names.back()), 0, true);
        owned = true;
        l.release_at = i + pick(per_frame * 2);
        executed.push_back(std::move(l));
      } else {
        auto a = allocate(coherent);
        if (!owned) d->immediateName()->busy_until = seq;
        d->updateImmediateName(seq, std::move(a), 0, false);
        owned = false;
      }
      while (!executed.empty() && executed.front().release_at <= i) {
        // MTLD3D11CommandList::Reset reads the id once, then retires every name; the game may commit in between.
        const uint64_t id = races && seq > 3 ? seq - pick(3) : seq;
        auto &names = executed.front().names;
        while (!names.empty()) {
          BufferAllocation *a = names.back().ptr();
          a->busy_until = id;
          if (owned && a == d->immediateName().ptr()) owned = false;
          d->recycle(id, std::move(names.back()));
          names.pop_back();
        }
        executed.pop_front();
      }
    }
    g_trace = nullptr;
  }
  return g_unsafe;
}

// Names looked at per rename, for a buffer renamed 1000 times a frame with 3 frames in flight.
extern "C" double NAME(looks)() {
  Buffer buffer(448);
  Rc<DynamicBuffer> d = new DynamicBuffer(&buffer, kFlags);
  uint64_t seq = 1, before = 0;
  for (int frame = 0; frame < 6; frame++) {
    if (frame == 4) before = g_looks;
    for (int i = 0; i < 1000; i++) {
      if (i % 250 == 0) seq++;
      d->updateImmediateName(seq, d->allocate(seq > 12 ? seq - 12 : 0), 0, false);
    }
  }
  return double(g_looks - before) / 2000;
}
extern "C" size_t NAME(size)() { return sizeof(DynamicBuffer); }

// The game thread renames and commits, two threads record command lists, one releases them, the GPU follows.
extern "C" uint64_t NAME(threads)(int frames) {
  Buffer buffer(448);
  Rc<DynamicBuffer> d = new DynamicBuffer(&buffer, kFlags);
  std::atomic<uint64_t> current{1}, coherent{0}, unsafe{0};
  std::atomic<bool> stop{false};
  std::mutex m;
  std::deque<std::vector<Rc<BufferAllocation>>> recorded, executed;
  auto take = [&](auto &q, auto &out) { std::lock_guard<std::mutex> l(m); if (q.empty()) return false; out = std::move(q.front()); q.pop_front(); return true; };
  auto give = [&](auto &q, auto &&in) { std::lock_guard<std::mutex> l(m); q.push_back(std::move(in)); };
  auto allocate = [&] {
    const uint64_t c = coherent.load(std::memory_order_acquire);
    auto a = d->allocate(c);
    if (a->busy_until.exchange(~0ull) > c) unsafe++;
    return a;
  };
  std::vector<std::thread> threads;
  for (int t = 0; t < 2; t++) threads.emplace_back([&] {
    while (!stop) {
      { std::lock_guard<std::mutex> l(m); if (recorded.size() > 3) { std::this_thread::yield(); continue; } }
      std::vector<Rc<BufferAllocation>> names;
      for (int i = 0; i < 50; i++) names.push_back(allocate());
      give(recorded, std::move(names));
      std::this_thread::yield();
    }
  });
  threads.emplace_back([&] {
    std::vector<Rc<BufferAllocation>> names;
    while (!stop) {
      if (!take(executed, names)) { std::this_thread::yield(); continue; }
      const uint64_t id = current.load(std::memory_order_relaxed);
      while (!names.empty()) { names.back()->busy_until = id; d->recycle(id, std::move(names.back())); names.pop_back(); }
    }
  });
  bool owned = false;
  for (int f = 0; f < frames; f++) {
    for (int i = 0; i < 200; i++) {
      const uint64_t seq = current.load(std::memory_order_relaxed);
      auto a = allocate();
      if (!owned) d->immediateName()->busy_until = seq;
      d->updateImmediateName(seq, std::move(a), 0, false);
      owned = false;
      std::vector<Rc<BufferAllocation>> names;
      if (i % 50 == 49) {
        if (take(recorded, names)) {
          d->immediateName()->busy_until = seq;
          d->updateImmediateName(seq, Rc(names.back()), 0, true);
          owned = true;
          // As when the list's last name is replaced before the list is released.
          d->updateImmediateName(seq, allocate(), 0, false);
          owned = false;
          give(executed, std::move(names));
        }
        const uint64_t now = current.fetch_add(1) + 1;
        coherent.store(now > 8 ? now - 8 : 0, std::memory_order_release);
      }
    }
  }
  stop = true;
  for (auto &t : threads) t.join();
  return unsafe;
}
'''

MAIN = r'''
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
typedef std::vector<uint64_t> Trace;
#define BUILD(n) extern "C" uint64_t n##_random(uint64_t, Trace *); extern "C" double n##_looks(); extern "C" size_t n##_size(); extern "C" uint64_t n##_threads(int);
BUILD(pinned) BUILD(patched)
int main(int argc, char **argv) {
  if (!std::strcmp(argv[1], "threads")) {
    const uint64_t bad = patched_threads(std::atoi(argv[2]));
    if (bad) std::printf("%llu names handed out while in use\n", (unsigned long long)bad);
    else std::puts("ok");
    return bad != 0;
  }
  if (!std::strcmp(argv[1], "looks")) { std::printf("%.1f %.1f %d\n", pinned_looks(), patched_looks(), pinned_size() == patched_size()); return 0; }
  uint64_t events = 0;
  for (uint64_t seed = std::strtoull(argv[2], nullptr, 10), end = std::strtoull(argv[3], nullptr, 10); seed < end; seed++) {
    Trace a, b;
    const uint64_t ua = pinned_random(seed, &a), ub = patched_random(seed, &b);
    if (ua || ub) { std::printf("seed %llu: name in use freed or handed out, pinned %llu patched %llu\n", (unsigned long long)seed, (unsigned long long)ua, (unsigned long long)ub); return 1; }
    if (a != b) {
      size_t i = 0;
      while (i < a.size() && i < b.size() && a[i] == b[i]) i++;
      std::printf("seed %llu: traces differ at %zu of %zu/%zu\n", (unsigned long long)seed, i, a.size(), b.size());
      return 1;
    }
    events += a.size();
  }
  std::printf("ok %llu trace entries\n", (unsigned long long)events);
}
'''


def run(*command, cwd=None, env=None):
    r = subprocess.run([str(c) for c in command], cwd=cwd, capture_output=True, text=True, env=dict(os.environ, **(env or {})))
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-4000:])
    return r


def build(folder, sources, sanitize, util):
    cxx = shutil.which('clang++') or shutil.which('c++') or shutil.which('g++')
    out = folder / sanitize.split(',')[0]
    flags = [cxx, '-std=c++20', '-O1', '-g', '-w', '-pthread', '-fsanitize=' + sanitize, '-fno-sanitize-recover=all']
    jobs = [[*flags, '-Ddxmt=dxmt_' + n, '-DNAME(x)=%s_##x' % n, '-I', folder / n, '-I', folder / 'fakes', '-I', util,
             '-c', folder / n / 'driver.cpp', '-o', '%s-%s.o' % (out, n)] for n in sources]
    jobs.append([*flags, '-c', folder / 'main.cpp', '-o', '%s-main.o' % out])
    with ThreadPoolExecutor(3) as pool:
        if any(r.returncode for r in pool.map(lambda j: run(*j), jobs)):
            return None
    return out if run(*flags, *['%s-%s.o' % (out, n) for n in [*sources, 'main']], '-o', out).returncode == 0 else None


dxmt = root / 'dxmt'
if not (dxmt / '.git').exists() or not shutil.which('git'):
    print('SKIP: dxmt submodule not checked out, patch not applied or run')
else:
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        head = run('git', 'rev-parse', 'HEAD', cwd=dxmt).stdout.strip()
        tree, scripts = folder / 'dxmt', folder / 'build/dxmt-patches'
        shutil.copytree(root / 'build/dxmt-patches', scripts)
        ready = run('git', 'clone', '-q', '--shared', dxmt, tree).returncode == 0 and \
            run('git', 'checkout', '-q', '--detach', head, cwd=tree).returncode == 0
        for name in ('pinned', 'patched', 'fakes'):
            (folder / name).mkdir()
        for name, text in FAKES.items():
            (folder / 'fakes' / name).parent.mkdir(exist_ok=True)
            (folder / 'fakes' / name).write_text(text)
        (folder / 'main.cpp').write_text(MAIN)

        def keep(name):
            for f in ('dxmt_dynamic.cpp', 'dxmt_dynamic.hpp'):
                shutil.copy(tree / 'src/dxmt' / f, folder / name / f)
            (folder / name / 'driver.cpp').write_text(DRIVER)

        keep('pinned')
        alone = ready and run('git', 'apply', '--check', scripts / NAME, cwd=tree).returncode == 0
        check(alone, 'the patch applies on the pinned dxmt without the others')
        applied = run('bash', scripts / 'apply.sh')
        ok = ready and applied.returncode == 0 and (
            applied.stdout.count(': applied ') == len(patches) or
            ((tree / '.madeira-patches').exists() and f': applied {NAME}' in applied.stdout))
        check(ok, 'every dxmt patch applies in order on the pinned dxmt')
        if ok:
            keep('patched')
            util = tree / 'src/util'
            with ThreadPoolExecutor(2) as pool:
                exact, races = pool.map(lambda s: build(folder, ['pinned', 'patched'], s, util), ['address,undefined', 'thread'])
            check(exact and races, 'both versions build')
        if ok and exact and races:
            looks = run(exact, 'looks').stdout.split()
            check(len(looks) == 3 and float(looks[0]) > 1000 and float(looks[1]) < 4,
                  'names looked at per rename, pinned and patched: ' + ' '.join(looks[:2]))
            check(looks[2:] == ['1'], 'sizeof(DynamicBuffer) is unchanged')
            cases = [('same decisions as the walk, seeds %d to %d' % (a, a + 750), ['random', a, a + 750], {}) for a in range(0, 3000, 750)]
            cases += [('the same with DXMT_DYN_KEEP set', ['random', 0, 400], {'DXMT_DYN_KEEP': '200', 'DXMT_DYN_KEEP_KB': '1024'}),
                      ('MADEIRA_DYN_BISECT=0 walks, same decisions', ['random', 0, 400], {'MADEIRA_DYN_BISECT': '0'})]
            with ThreadPoolExecutor(4) as pool:
                results = [pool.submit(run, exact, *a, env=e) for _, a, e in cases]
                threads = pool.submit(run, races, 'threads', 60)
            for (label, _, _), r in zip(cases, results):
                check(r.result().returncode == 0 and r.result().stdout.startswith('ok'), label)
            check(threads.result().returncode == 0 and threads.result().stdout.strip() == 'ok',
                  'four threads share a buffer: no data race, no name in use handed out')
            walked = run(exact, 'looks', env={'MADEIRA_DYN_BISECT': '0'}).stdout.split()
            check(len(walked) == 3 and float(walked[1]) > 1000, 'MADEIRA_DYN_BISECT=0 brings the walk back')

print('PASS' if failures == 0 else 'FAILED (%d)' % failures)
sys.exit(1 if failures else 0)
