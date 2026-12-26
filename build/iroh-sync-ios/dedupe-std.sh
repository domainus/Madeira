#!/bin/bash
# The app links three Rust static libraries: libmadeira_rppairing.a, libmadeira_xodus.a,
# and libmadeira_iroh.a. Each carries its own copy of the Rust standard library, so the link
# fails on names more than one library defines.
#
# This gives libmadeira_iroh.a's copies of any global symbol already defined in
# libmadeira_rppairing.a or libmadeira_xodus.a a private `$madeira_iroh` suffix.
# The `madeira_iroh_*` C entry points are never renamed.
# `_rust_eh_personality` is made weak instead of renamed so Apple's linker keeps a single
# Rust unwind personality routine across all three libraries (avoiding "Too many personality
# routines for compact unwind to encode").
#
# Uses the llvm-nm/llvm-objcopy shipped with the Rust toolchain (llvm-tools).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="${1:-$REPO_ROOT/app/Madeira/libmadeira_iroh.a}"
shift 1 2>/dev/null || true

if [[ $# -gt 0 ]]; then
    OTHERS=("$@")
else
    OTHERS=(
        "$REPO_ROOT/app/Madeira/libmadeira_rppairing.a"
        "$REPO_ROOT/app/Madeira/libmadeira_xodus.a"
    )
fi

EXISTING=()
for other in "${OTHERS[@]}"; do
    [[ -s "$other" ]] && EXISTING+=("$other")
done
if [[ ${#EXISTING[@]} -eq 0 ]]; then
    echo "dedupe-std: no sibling Rust staticlibs present, nothing to rename"
    exit 0
fi

TOOLS="$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | sed -n 's/^host: //p')/bin"
[[ -x "$TOOLS/llvm-objcopy" ]] || rustup component add llvm-tools

OTHER_SYMS="$(mktemp)"
MAP="$(mktemp)"
cleanup() {
    [[ -e "$OTHER_SYMS" ]] && rm -- "$OTHER_SYMS"
    [[ -e "$MAP" ]] && rm -- "$MAP"
}
trap cleanup EXIT

for other in "${EXISTING[@]}"; do
    "$TOOLS/llvm-nm" -g --defined-only -j "$other" 2>/dev/null || true
done | sort -u > "$OTHER_SYMS"

comm -12 "$OTHER_SYMS" <("$TOOLS/llvm-nm" -g --defined-only -j "$LIB" 2>/dev/null | sort -u) |
    grep -v -e '^_madeira_' -e '^_rust_eh_personality$' -e '^$' |
    awk '{print $1" "$1"$madeira_iroh"}' > "$MAP" || true

echo "dedupe-std: renaming $(wc -l < "$MAP") names in $(basename "$LIB") against ${#EXISTING[@]} sibling archive(s)"
[[ -s "$MAP" ]] && "$TOOLS/llvm-objcopy" --redefine-syms="$MAP" "$LIB"
"$TOOLS/llvm-objcopy" --weaken-symbol=_rust_eh_personality "$LIB"

left=$(comm -12 "$OTHER_SYMS" <("$TOOLS/llvm-nm" -g --defined-only -j "$LIB" 2>/dev/null | sort -u) | grep -c . || true)
# Besides _rust_eh_personality, remaining shared names are LLVM bitcode members
# (compiler_builtins) that objcopy cannot rename; the linker loads one copy of those.
echo "dedupe-std: names left in both (rust_eh_personality and bitcode members, not renamed): $left"
