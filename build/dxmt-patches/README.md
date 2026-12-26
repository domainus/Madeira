# Madeira's DXMT patches

Changes to DXMT (the `dxmt` submodule) that live in this repository until
they are in DXMT's own repository. `apply.sh` applies them, in file-name
order, to the `dxmt` working tree before `build/dxmt-ios/build.sh` (the
native Direct3D 9 frontend in `libdxmt_combined.a`),
`build/wine-i386/build.sh` (the 32-bit DLLs) and
`build/windows-runtime/build.sh` (the 64-bit DLLs) build DXMT; it skips a
patch that is already applied, and `apply.sh --revert` takes them out. The
`dxmt` submodule pin does not change.

`build/madeira-d3d12/build-pe.sh` compiles DXMT's BC decoder into
`madeira_d3d12.dll` but does not call `apply.sh`: `build/windows-runtime/build.sh`
has already applied the patches when it runs it. Run `apply.sh` first when you
run `build-pe.sh` on its own.

| Patch | What it fixes |
|---|---|
| `0001-d3d9-index-range-per-draw.patch` | A 32-bit Direct3D 9 indexed draw copies only the index bytes it reads, instead of the whole index buffer before every draw after a lock (Call of Duty: Black Ops drew at 2 to 20 FPS). `env.MADEIRA_D3D9_INDEX_RANGE = 0` goes back to the whole copy. Checked by `tests/host/check-d3d9-index-range.py` |
| `0002-bcn-neon-decode.patch` | A GPU that cannot sample BC textures (iPhones before the A17 Pro, and iPads without the feature, such as the A16 one) gets them decoded on the CPU by the thread that uploads them, one bit and one texel at a time. ARM64 and ARM64EC builds now decode a block at a time in NEON, to the same bytes. The i386 DLLs keep the scalar decoder. Checked by `tests/host/check-bcn-neon.py` |
| `0003-d3d9-vertex-range-per-draw.patch` | A 32-bit Direct3D 9 draw (and a 64-bit one from a buffer that is not dynamic) copies only the vertex bytes it reads, instead of every bound vertex buffer whole before every draw after a lock. Instanced draws, UP draws, draws that reach past a buffer and locks that rewrite vertices already drawn keep the whole copy. `env.MADEIRA_D3D9_VERTEX_RANGE = 0` goes back to it for all. Checked by `tests/host/check-d3d9-vertex-range.py` |
| `0004-dynamic-rename-no-walk.patch` | Each time a game replaces the contents of a dynamic buffer, DXMT looked at every old copy it still kept, so a Direct3D 11 constant buffer updated once per draw (Dark Souls III: about 600 draws a frame) cost milliseconds of the game's own thread every frame. It now bisects the list, and walks it only when a command list released on another thread left it unsorted; the copies reused and freed are the same. `env.MADEIRA_DYN_BISECT = 0` goes back to the walk. Checked by `tests/host/check-dxmt-dynamic-rename.py` |

A patch must apply on the current `dxmt` pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).
