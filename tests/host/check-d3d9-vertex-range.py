#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Direct3D 9 draws store only the vertex bytes they read
(build/dxmt-patches/0003-d3d9-vertex-range-per-draw.patch).

DXMT's mirrored vertex buffers (all of a 32-bit game's, and those of a 64-bit
one that are not dynamic) were renamed and copied whole before every draw after
a write lock, and before every draw while a lock is held. The patch stores the
bytes the draw reads. It keeps the whole copy for draws it cannot bound and for
locks that rewrite bytes a recorded draw reads.

Compiles the patched functions out of the patched source against fakes, with
the address and undefined-behaviour sanitizers, and runs them:
- random locks (every flag, nested, held across draws, every pool), writes and
  draws, on the patched path and on the whole-buffer path side by side. The
  model GPU runs the recorded draws late, fetches with the arithmetic of the
  generated shaders (32-bit wrap, clamp to the last vertex) and must read the
  same bytes on both paths. Covers negative and huge BaseVertexIndex, 16- and
  32-bit indices, indices past the index buffer, stride 0, elements past the
  stride, offsets past the buffer, one buffer on several streams, instancing,
  UP draws and running out of video memory;
- how much each usage pattern stores, and how often it renames;
- MADEIRA_D3D9_VERTEX_RANGE=0 is the whole-buffer refresh.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
patches = root / 'build/dxmt-patches'
patch = (patches / '0003-d3d9-vertex-range-per-draw.patch').read_text(encoding='utf-8')
catalog = (root / 'app/Madeira/ConfigCatalog.generated.swift').read_text(encoding='utf-8')
gen = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


check('ConfigOption(key: "env.MADEIRA_D3D9_VERTEX_RANGE"' in catalog and '"env.MADEIRA_D3D9_VERTEX_RANGE": {' in gen,
      'catalog lists env.MADEIRA_D3D9_VERTEX_RANGE')
added = '\n'.join(l[1:] for l in patch.splitlines() if l.startswith('+') and not l.startswith('+++'))
check('env::getEnvVar("MADEIRA_D3D9_VERTEX_RANGE") != "0"' in added, 'on by default, MADEIRA_D3D9_VERTEX_RANGE=0 turns it off')

FAKES = r'''
#include "d3d9_buffer_map.hpp"
#include "d3d9_vertex_range.hpp"
#include <algorithm>
#include <atomic>
#include <cassert>
#include <climits>
#include <cstdio>
#include <cstring>
#include <memory>
#include <random>
#include <string>
#include <vector>
using namespace dxmt;
#define CHECK(x) do { if (!(x)) { std::printf("line %d: %s\n", __LINE__, #x); std::exit(1); } } while (0)
static const char *g_env = "";
namespace env { static std::string getEnvVar(const char *) { return g_env; } }
struct Logger { static void warn(const std::string &) {} static void info(const std::string &) {} };
struct Generation {
  std::vector<uint8_t> bytes;
  uint64_t *stored, *stores;
  void updateContents(uint64_t offset, const void *data, uint64_t length, uint32_t) {
    CHECK(length > 0 && offset + length <= bytes.size());
    std::memcpy(bytes.data() + offset, data, length);
    *stored += length; ++*stores;
  }
};
struct Dynamic {
  std::shared_ptr<Generation> now;
  int fail = 0, renames = 0;
  uint64_t stored = 0, stores = 0;
  std::shared_ptr<Generation> immediateName() { return now; }
  uint32_t immediateSuballocation() { return 0; }
  Dynamic *operator->() { return this; }
  Dynamic *ptr() { return this; }
};
struct MTLD3D9VertexBuffer;
struct MTLD3D9Device {
  template <typename T> struct Ref { T *p = nullptr; T *ptr() const { return p; } T *operator->() const { return p; } };
  struct Decl {
    std::vector<D3DVERTEXELEMENT9> e;
    const D3DVERTEXELEMENT9 *elements() const { return e.data(); }
    UINT elementCount() const { return (UINT)e.size(); }
  } decl;
  Ref<Decl> m_vertexDeclaration{&decl};
  Ref<MTLD3D9VertexBuffer> m_vertexBuffers[16];
  UINT m_streamOffsets[16] = {}, m_streamStrides[16] = {}, m_streamFreq[16] = {};
  uint64_t m_currentCmdSeq = 2;
  std::atomic<uint64_t> m_cachedSignaled{1};
  bool drain_ok = true; int drains = 0, in_place = 0;
  void (*gpu_finish)(void *) = nullptr; void *gpu_arg = nullptr;
  bool drainForDynamicRename() { ++drains; if (drain_ok && gpu_finish) gpu_finish(gpu_arg); return drain_ok; }
  void noteRenameInPlace() { ++in_place; }
  void refreshVertexStreams(D3D9VertexReads vertices);
};
static constexpr uint32_t D3D9_MAX_VERTEX_STREAMS = 16;
// A fresh generation holds none of the mirror's bytes.
static HRESULT renameDynamicBuffer(MTLD3D9Device *, Dynamic *d, uint64_t, uint64_t) {
  if (d->fail > 0) { --d->fail; return D3DERR_OUTOFVIDEOMEMORY; }
  ++d->renames;
  d->now = std::make_shared<Generation>(Generation{std::vector<uint8_t>(d->now->bytes.size(), 0xcd), &d->stored, &d->stores});
  return D3D_OK;
}
struct MTLD3D9VertexBuffer {
  MTLD3D9Device *m_device;
  Dynamic m_dynamic;
  void *m_hostPtr;
  UINT m_size;
  D3DPOOL m_pool;
  bool m_dirty = false, m_writeLocked = false, m_direct = false, m_renameDue = false, m_renameEachStore = false;
  UINT m_currentBegin = 0, m_currentEnd = 0, m_readBegin = 0, m_readEnd = 0;
  uint64_t m_storeCost = 0;
  D3D9BufferLockCount m_lockCount;
  MTLD3D9VertexBuffer(MTLD3D9Device *device, std::vector<uint8_t> &mirror, D3DPOOL pool) :
      m_device(device), m_hostPtr(mirror.data()), m_size((UINT)mirror.size()), m_pool(pool) {
    m_dynamic.now = std::make_shared<Generation>(Generation{std::vector<uint8_t>(m_size, 0), &m_dynamic.stored, &m_dynamic.stores});
    init();
  }
  MTLD3D9VertexBuffer(const MTLD3D9VertexBuffer &) = delete;
  bool isDirty() const { return m_dirty; }
  UINT size() const { return m_size; }
  void init();
  void lock(DWORD Flags);
  void unlock();
  void refreshWholeMirror();
  void refreshRange(UINT begin, UINT end);
};
'''

MAIN = r'''
static std::mt19937 rng;
static uint32_t rnd(uint32_t n) { return rng() % n; }

// One vertex buffer on both paths: `now` is the patched one, `old` refreshes whole.
struct Buffer {
  std::vector<uint8_t> mirror, in_use;
  MTLD3D9VertexBuffer now, old;
  DWORD usage;
  bool plain = false, writable = false, failed = false;   // what the locks held now allow
  Buffer(MTLD3D9Device *d, UINT size, D3DPOOL pool, DWORD usage) :
      mirror(size), in_use(size), now(d, mirror, pool), old(d, mirror, pool), usage(usage) {}
  void lock(DWORD flags) {
    flags = sanitize_buffer_lock_flags(flags, now.m_pool, usage, false);
    now.lock(flags); old.lock(flags);
    if (flags & D3DLOCK_READONLY) return;
    writable = true;
    if (!(flags & D3DLOCK_NOOVERWRITE)) { plain = true; std::fill(in_use.begin(), in_use.end(), 0); }
  }
  void unlock() { now.unlock(); old.unlock(); if (!now.m_lockCount.count) plain = writable = false; }
  void write(UINT at, UINT n) {
    for (UINT i = at; i < at + n && i < mirror.size(); ++i) if (plain || !in_use[i]) mirror[i] = (uint8_t)rng();
  }
};
struct Fetch { std::shared_ptr<Generation> now, old; uint64_t at; uint32_t n; };
struct Model {
  MTLD3D9Device dev;
  std::vector<std::unique_ptr<Buffer>> vb;
  Buffer *bound[16] = {};
  std::vector<Fetch> queue;   // recorded, not run
  Model() { dev.gpu_arg = this; dev.gpu_finish = [](void *m) { static_cast<Model *>(m)->run(); }; }
  void run() {
    for (auto &f : queue) CHECK(!std::memcmp(&f.now->bytes[f.at], &f.old->bytes[f.at], f.n));
    queue.clear();
  }
  // Record a draw of the vertices `ids`. `reads` is what the patched entry point passes.
  void draw(const D3D9VertexReads &reads, const std::vector<uint32_t> &ids, uint32_t instances) {
    dev.refreshVertexStreams(reads);
    for (auto *b : bound) if (b) b->old.refreshWholeMirror();
    for (const auto &e : dev.decl.e) {
      if (e.Stream >= 16 || !bound[e.Stream]) continue;
      Buffer &b = *bound[e.Stream];
      const uint32_t stride = dev.m_streamStrides[e.Stream], length = b.now.m_size, freq = dev.m_streamFreq[e.Stream];
      const uint32_t last_base = length >= stride ? length - stride : 0;
      auto fetch = [&](uint32_t index) {
        uint32_t base = stride * index;
        base = base < last_base ? base : last_base;
        const uint64_t at = uint64_t(dev.m_streamOffsets[e.Stream]) + base + e.Offset;
        if (at >= length) return;
        const uint32_t n = (uint32_t)std::min<uint64_t>(decl_element_byte_size(e.Type), length - at);
        queue.push_back({b.now.m_dynamic.now, b.old.m_dynamic.now, at, n});
        std::fill_n(b.in_use.begin() + at, n, 1);
      };
      // The fixed-function shader fetches an instanced stream by vertex too.
      for (uint32_t id : ids) fetch(id);
      if (freq & D3DSTREAMSOURCE_INSTANCEDATA)
        for (uint32_t i = 0; i < instances; ++i) fetch(i / std::max(freq & 0x007fffffu, 1u));
    }
  }
};

static void random_run(uint32_t seed, UINT max_size, int steps) {
  rng.seed(seed);
  const uint64_t costs[] = {kVertexStoreOverhead, kVertexCurrentOverhead};
  if (seed % 8) { kVertexStoreOverhead = rnd(48); kVertexCurrentOverhead = rnd(8); }
  Model m;
  for (int i = 0; i < 3; ++i) {
    static const D3DPOOL pools[] = {D3DPOOL_DEFAULT, D3DPOOL_DEFAULT, D3DPOOL_DEFAULT, D3DPOOL_MANAGED, D3DPOOL_SYSTEMMEM};
    m.vb.push_back(std::make_unique<Buffer>(&m.dev, 48 + rnd(max_size), pools[rnd(5)], rnd(2) ? D3DUSAGE_DYNAMIC : 0));
  }
  std::vector<uint8_t> ib(16 + rnd(400));
  auto fill_ib = [&](bool wide) {   // mostly small indices, now and then anything
    for (size_t i = 0; i + 4 <= ib.size(); i += wide ? 4 : 2) {
      uint32_t v = rnd(40) ? rnd(24) : rng();
      std::memcpy(&ib[i], &v, wide ? 4 : 2);
    }
  };
  bool wide = false; fill_ib(wide);
  auto new_decl = [&] {
    m.dev.decl.e.clear();
    for (uint32_t n = 1 + rnd(5); n--;) {
      static const WORD streams[] = {0, 0, 0, 1, 1, 2, 5, 17};
      m.dev.decl.e.push_back({streams[rnd(8)], (WORD)(4 * (rnd(12) ? rnd(8) : rnd(60))), (BYTE)rnd(D3DDECLTYPE_UNUSED), 0, 0, 0});
    }
    m.dev.decl.e.push_back(D3DDECL_END());
  };
  auto bind = [&](uint32_t s) {
    Buffer *b = rnd(10) ? m.vb[rnd(3)].get() : nullptr;
    m.bound[s] = b;
    m.dev.m_vertexBuffers[s].p = b ? &b->now : nullptr;
    m.dev.m_streamStrides[s] = rnd(12) ? 4 * (1 + rnd(8)) : rnd(3) ? rnd(3) * 7 : rnd(4096);
    m.dev.m_streamOffsets[s] = rnd(2) ? 0 : 4 * rnd(rnd(12) ? 64 : max_size);
    m.dev.m_streamFreq[s] = 1;
  };
  new_decl();
  for (uint32_t s : {0, 1, 2, 5}) bind(s);
  for (int step = 0; step < steps; ++step) {
    Buffer &b = *m.vb[rnd(3)];
    const uint32_t op = rnd(20);
    if (op < 3) { if (b.now.m_lockCount.count < 3) {
      static const DWORD flags[] = {0, D3DLOCK_DISCARD, D3DLOCK_NOOVERWRITE, D3DLOCK_NOOVERWRITE, D3DLOCK_NOOVERWRITE,
                                    D3DLOCK_READONLY, D3DLOCK_DISCARD | D3DLOCK_NOOVERWRITE, D3DLOCK_NOSYSLOCK};
      b.lock(flags[rnd(8)]); } }
    else if (op < 5) b.unlock();   // now and then unbalanced
    else if (op < 9) { if (b.writable) b.write(rnd(b.now.m_size), 1 + rnd(rnd(8) ? 128 : b.now.m_size)); }
    else if (op == 9) { if (rnd(4) == 0) wide = !wide; fill_ib(wide); }   // also stands for a held index lock
    else if (op == 10) { if (rnd(3) == 0) new_decl(); else { static const uint32_t s[] = {0, 0, 1, 2, 5}; bind(s[rnd(5)]); } }
    else if (op == 11) {
      if (rnd(3)) for (auto &f : m.dev.m_streamFreq) f = 1;
      else { m.dev.m_streamFreq[0] = rnd(4) ? D3DSTREAMSOURCE_INDEXEDDATA | (1 + rnd(6)) : 1 + rnd(3);
             m.dev.m_streamFreq[1 + rnd(2)] = D3DSTREAMSOURCE_INSTANCEDATA | rnd(3); }
    } else if (op == 12) { if (rnd(2)) m.run(); else if (seed % 4 == 0) { b.now.m_dynamic.fail = rnd(3); b.old.m_dynamic.fail = rnd(3); b.failed = true; } }
    else {
      const uint32_t n = 1 + rnd(24), kind = rnd(8);
      const uint32_t instances = m.dev.m_streamFreq[0] & D3DSTREAMSOURCE_INDEXEDDATA ? m.dev.m_streamFreq[0] & 0x7fffffu : 1;
      std::vector<uint32_t> ids;
      if (kind < 3) {   // DrawPrimitive
        const uint32_t start = rnd(20) ? rnd(rnd(3) ? 64 : max_size / 16) : rng();
        for (uint32_t i = 0; i < n; ++i) ids.push_back(start + i);
        m.draw({D3D9VertexReads::kRange, start, n}, ids, 1);
      } else if (kind < 7) {   // DrawIndexedPrimitive
        const int32_t base = rnd(6) ? (int32_t)rnd(rnd(3) ? 48 : max_size / 16) : rnd(3) ? -(int32_t)rnd(24) : (int32_t)rng();
        const uint32_t size = wide ? 4 : 2, start = rnd((uint32_t)(ib.size() / size) + 4);
        const bool known = uint64_t(start + n) * size <= ib.size();
        for (uint32_t i = 0; i < n; ++i) {
          uint32_t v = rng();   // what the GPU reads past the index buffer is anything
          if (uint64_t(start + i + 1) * size <= ib.size()) { v = 0; std::memcpy(&v, &ib[(start + i) * size], size); }
          ids.push_back(v + (uint32_t)base);
        }
        D3D9VertexReads reads;
        if (known) reads = {D3D9VertexReads::kIndices, base, n, &ib[start * size], size};
        m.draw(reads, ids, instances);
      } else {   // the UP draws: the bound streams are read by vertex number, nothing is passed
        for (uint32_t i = 0; i < n; ++i) ids.push_back(i);
        m.draw({}, ids, instances);
      }
    }
  }
  m.run();
  kVertexStoreOverhead = costs[0]; kVertexCurrentOverhead = costs[1];
  // Never more renames than the whole refresh made (each keeps memory until the GPU is done), nor over 1.5 times its bytes.
  for (auto &b : m.vb)
    CHECK(b->failed || (b->now.m_dynamic.renames <= b->old.m_dynamic.renames && b->now.m_dynamic.stored * 2 <= b->old.m_dynamic.stored * 3));
}

struct Bench : Model {
  Buffer *b;
  Bench(UINT size, D3DPOOL pool = D3DPOOL_DEFAULT) {
    vb.push_back(std::make_unique<Buffer>(&dev, size, pool, D3DUSAGE_DYNAMIC)); b = vb[0].get();
    dev.decl.e = {{0, 0, D3DDECLTYPE_FLOAT3, 0, 0, 0}, {0, 12, D3DDECLTYPE_D3DCOLOR, 0, 0, 0}, D3DDECL_END()};
    bind(0, 0);
  }
  void bind(uint32_t s, UINT offset) {
    bound[s] = b; dev.m_vertexBuffers[s].p = &b->now; dev.m_streamStrides[s] = 16; dev.m_streamOffsets[s] = offset;
  }
  void draw24(uint32_t first) {
    std::vector<uint32_t> ids; for (uint32_t i = 0; i < 24; ++i) ids.push_back(first + i);
    Model::draw({D3D9VertexReads::kRange, first, 24}, ids, 1);
  }
  uint64_t stored() { return b->now.m_dynamic.stored; }
  int renames() { return b->now.m_dynamic.renames; }
};
static constexpr UINT MB = 1 << 20, MESH = 24 * 16;

// One buffer of 32 meshes, short locks and draws of one mesh, a late GPU: what is current and what was read must be right mesh by mesh.
static void mesh_run(uint32_t seed) {
  rng.seed(seed);
  Bench m(32 * MESH, rnd(2) ? D3DPOOL_DEFAULT : D3DPOOL_MANAGED);
  for (int i = 0; i < 200; ++i) {
    if (rnd(3) == 0) {
      static const DWORD flags[] = {0, 0, D3DLOCK_NOOVERWRITE, D3DLOCK_DISCARD};
      m.b->lock(flags[rnd(4)]); m.b->write(rnd(32) * MESH, MESH);
      if (rnd(4) == 0) { m.draw24(rnd(32) * 24); m.b->write(rnd(32) * MESH, MESH); m.draw24(rnd(32) * 24); }
      m.b->unlock();
    }
    m.draw24(rnd(32) * 24);
    if (rnd(24) == 0) m.run();
  }
  m.run();
}

int main(int argc, char **argv) {
  if (argc > 1) {   // the kill switch: exactly the whole-buffer refresh
    g_env = "0";
    Bench m(MB);
    for (int i = 0; i < 10; ++i) { m.b->lock(D3DLOCK_NOOVERWRITE); m.b->write(i * MESH, MESH); m.b->unlock(); m.draw24(i * 24); }
    m.run();
    CHECK(m.stored() == 10ull * MB && m.renames() == 10 && m.b->old.m_dynamic.stored == m.stored());
    std::puts("ok"); return 0;
  }
  const uint64_t costs[] = {kVertexStoreOverhead, kVertexCurrentOverhead};
  kVertexStoreOverhead = 0; kVertexCurrentOverhead = 64;
  for (uint32_t seed = 1; seed <= 600; ++seed) mesh_run(seed);
  kVertexStoreOverhead = costs[0]; kVertexCurrentOverhead = costs[1];
  for (uint32_t seed = 1; seed <= 800; ++seed) random_run(seed, 1500, 250);
  for (uint32_t seed = 1; seed <= 24; ++seed) random_run(seed, 200000, 250);

  { Bench m(MB);   // a NOOVERWRITE lock per draw
    for (int i = 0; i < 300; ++i) { m.b->lock(D3DLOCK_NOOVERWRITE); m.b->write(i * MESH, MESH); m.b->unlock(); m.draw24(i * 24); }
    CHECK(m.stored() == 300u * MESH && m.renames() == 0); m.run(); }
  { Bench m(MB);   // held mapped across the draws
    m.b->lock(D3DLOCK_NOOVERWRITE);
    for (int i = 0; i < 300; ++i) { m.b->write(i * MESH, MESH); m.draw24(i * 24); }
    m.b->unlock(); CHECK(m.stored() == 300u * MESH && m.renames() == 0); m.run(); }
  { Bench m(MB, D3DPOOL_MANAGED);   // a plain lock per draw, mesh by mesh: nothing a recorded draw reads changes
    for (int i = 0; i < 300; ++i) { m.b->lock(0); m.b->write(i * MESH, MESH); m.b->unlock(); m.draw24(i * 24); }
    CHECK(m.stored() == 300u * MESH && m.renames() == 0); m.run(); }
  { Bench m(MB, D3DPOOL_MANAGED);   // the same after every byte was drawn: one whole refresh, then mesh by mesh
    m.b->lock(0); m.b->write(0, MB); m.b->unlock(); m.Model::draw({}, {0}, 1);
    for (int i = 0; i < 300; ++i) { m.b->lock(0); m.b->write(i * MESH, MESH); m.b->unlock(); m.draw24(i * 24); }
    CHECK(m.stored() == 2ull * MB + 299 * MESH && m.renames() == 2); m.run(); }
  { Bench m(MB);   // DISCARD per draw, always the same bytes: the whole refresh, once per lock as before
    for (int i = 0; i < 100; ++i) { m.b->lock(D3DLOCK_DISCARD); m.b->write(0, MESH); m.b->unlock(); m.draw24(0); m.draw24(0); }
    CHECK(m.stored() == 100ull * MB && m.renames() == 100); m.run(); }
  { Bench m(4 * MB);   // written once, drawn in scattered pieces: bounded, then nothing more is stored
    m.b->lock(0); m.b->write(0, 4 * MB); m.b->unlock();
    for (int i = 0; i < 20000; ++i) m.draw24(rnd(4 * MB / 16 - 24));
    CHECK(m.stored() <= 6ull * MB && m.renames() <= 1 && !m.b->now.m_dirty); m.run(); }
  { Bench m(4 * MB, D3DPOOL_MANAGED);   // written once, only one mesh ever drawn: completed, so its draws stop scanning indices
    m.b->lock(0); m.b->write(0, 4 * MB); m.b->unlock();
    for (int i = 0; i < 600; ++i) m.draw24(0);
    CHECK(m.stored() == 4ull * MB && m.renames() == 0 && !m.b->now.m_dirty); m.run(); }
  { Bench m(MB, D3DPOOL_MANAGED);   // one buffer on two streams, under a plain lock: one generation holds both ranges
    m.dev.decl.e = {{0, 0, D3DDECLTYPE_FLOAT3, 0, 0, 0}, {3, 12, D3DDECLTYPE_D3DCOLOR, 0, 0, 0}, D3DDECL_END()};
    m.bind(3, 4096);
    m.b->lock(0);
    for (int i = 0; i < 5; ++i) { m.b->write(0, 8192); m.draw24(0); }
    m.b->unlock(); CHECK(m.stored() == 4096 + MESH + 4ull * MB && m.renames() == 4); m.run(); }
  { Bench m(4096);   // more index bytes than the buffer holds are not scanned
    m.b->lock(D3DLOCK_NOOVERWRITE); m.b->write(0, 4096); m.b->unlock();
    std::vector<uint16_t> idx(4096, 0); std::vector<uint32_t> ids(1, 0);
    m.Model::draw({D3D9VertexReads::kIndices, 0, idx.size(), idx.data(), 2}, ids, 1);
    CHECK(m.stored() == 4096); m.run(); }

  // Out of video memory, in refreshWholeMirror's order.
  for (int fail = 1; fail <= 2; ++fail) {
    Bench m(MB); m.b->lock(0); m.b->write(0, MB); m.b->unlock();
    m.b->now.m_dynamic.fail = fail; m.draw24(0);
    CHECK(m.dev.drains == 1 && m.dev.in_place == fail - 1 && m.renames() == 2 - fail && m.stored() == MB); m.run(); }
  { Bench m(MB); m.b->lock(0); m.b->write(0, MB); m.b->unlock();
    m.dev.drain_ok = false; m.b->now.m_dynamic.fail = 1; m.draw24(0);
    CHECK(m.dev.drains == 1 && m.stored() == 0 && m.b->now.m_dirty);   // the draw reads stale contents
    m.queue.clear(); m.draw24(0); CHECK(m.renames() == 1 && m.stored() == MB); m.run(); }
  std::puts("ok");
}
'''


def body(source, head):
    start = source.index(head)
    return source[start:source.index('\n}\n', start) + 3]


def block(source, function, first_line):
    begin = source.index(first_line, source.index(function))
    return source[begin:source.index('\n  }\n', begin) + 5]


def fixture(source, device):
    vb = 'MTLD3D9VertexBuffer::'
    helpers = source.index('bool\nvertexRangeEnabled() {')
    end = 'constexpr uint64_t kVertexCurrentOverhead = 4096;\n'
    lock = block(source, vb + 'Lock(', '  if (buffer_lock_updates_dirty(Flags)) {')
    assert 'm_renameEachStore = true;' in lock
    init = source.index('  if (m_pool != D3DPOOL_DEFAULT)', source.index(vb + 'MTLD3D9VertexBuffer('))
    return '\n'.join([
        FAKES,
        # Variables here: the random runs lower them, so that small buffers use ranges too.
        re.sub(r'constexpr (uint64_t kVertex\w+Overhead)', r'static \1', source[helpers:source.index(end) + len(end)]),
        'void ' + vb + 'init() {\n' + source[init:source.index('  AddRefPrivate();', init)] + '}',
        body(source, 'void\n' + vb + 'refreshWholeMirror() {'),
        body(source, 'void\n' + vb + 'refreshRange(UINT begin, UINT end) {'),
        'void ' + vb + 'lock(DWORD Flags) {\n' + lock + '  m_lockCount.increment();\n}',
        'void ' + vb + 'unlock() {\n' + block(source, vb + 'Unlock() {', '  if (m_lockCount.decrement() == 0) {') + '}',
        body(device, 'void\nMTLD3D9Device::refreshVertexStreams(D3D9VertexReads vertices) {'),
        MAIN])


def run_tests(folder, dxmt):
    d3d9 = folder / 'src/d3d9'
    source = (d3d9 / 'd3d9_buffer.cpp').read_text(encoding='utf-8')
    device = (d3d9 / 'd3d9_device.cpp').read_text(encoding='utf-8')
    main = folder / 'main.cpp'
    main.write_text(fixture(source, device), encoding='utf-8')
    cxx = shutil.which('c++') or shutil.which('clang++') or shutil.which('g++')
    includes = [d3d9, dxmt / 'src/d3d9', dxmt / 'src/util', dxmt / 'include/native/directx', dxmt / 'include/native/windows']
    build = subprocess.run([cxx, '-std=c++20', '-O1', '-g', '-w', '-fsanitize=address,undefined', '-fno-sanitize-recover=all',
                            *('-I%s' % i for i in includes), str(main), '-o', str(folder / 'range')],
                           capture_output=True, text=True)
    if build.returncode:
        print(build.stderr[-4000:])
    for args, label in [([], 'the patched path reads the bytes the whole-buffer path reads and never renames more'),
                        (['off'], 'MADEIRA_D3D9_VERTEX_RANGE=0 is the whole-buffer refresh')]:
        r = subprocess.run([str(folder / 'range'), *args], capture_output=True, text=True) if not build.returncode else None
        ok = r is not None and r.returncode == 0 and r.stdout.strip() == 'ok'
        if r is not None and not ok:
            print((r.stdout + r.stderr)[-3000:])
        check(ok, label)
    # Every draw says what it reads; the UP draws leave the bound streams to the whole refresh.
    calls = [re.sub(r'\s+', ' ', c) for c in re.findall(r'draw\.cap = BuildDrawCapture\((.*?)\);\n', device, re.S)]
    check(sum(c == '0, 0' for c in calls) == 4 and len(calls) == 9 and sum('D3D9VertexReads::kRange' in c for c in calls) == 2
          and sum('D3D9VertexReads::kIndices' in c for c in calls) == 2 and calls.count(
              'static_cast<UINT>(ib_begin), static_cast<UINT>(ib_end), vertices') == 1,
          'the five draws from bound buffers name their vertices, the four UP draws do not')
    check('ib_end - ib_begin == index_count * ib_index_size)' in device, 'indices past the index buffer are not known')


dxmt = root / 'dxmt'
if not (dxmt / '.git').exists() or not shutil.which('git'):
    print('SKIP: dxmt submodule not checked out, patch not applied or run')
else:
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        (folder / 'src/d3d9').mkdir(parents=True)
        # The pinned files from git: the build may have patched the checkout already.
        names = [n for n in re.findall(r'^diff --git a/(\S+)', patch, re.M) if n != 'src/d3d9/d3d9_vertex_range.hpp']
        for name in names:
            (folder / name).write_bytes(subprocess.run(['git', 'show', 'HEAD:' + name], cwd=dxmt, check=True, capture_output=True).stdout)
        applied = True
        for p in sorted(patches.glob('*.patch')):
            if p.name[:4] <= '0003':
                r = subprocess.run(['git', 'apply', '--include=src/d3d9/*', str(p)], cwd=folder, capture_output=True, text=True)
                applied = applied and r.returncode == 0
                print(r.stderr, end='')
        check(applied, 'the patch applies on the pinned dxmt after the ones before it')
        if applied:
            run_tests(folder, dxmt)

print('PASS' if failures == 0 else 'FAILED (%d)' % failures)
sys.exit(1 if failures else 0)
