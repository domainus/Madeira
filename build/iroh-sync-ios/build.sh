#!/bin/bash
# Build libmadeira_iroh.a (Unifideck-compatible iroh P2P save sync,
# app/Madeira/IrohSync.swift) for iOS arm64 and copy it to app/Madeira/,
# where the app target links it. The C interface is app/Madeira/MadeiraIroh.h.
#
# Dependencies come from crates.io at the versions in Cargo.lock (iroh,
# iroh-blobs, iroh-docs, iroh-gossip are Apache-2.0 / MIT). Their licence
# notices are regenerated into app/Madeira/legal/LICENSES-iroh-crates.txt.
# Needs rustup with the aarch64-apple-ios target
# (`rustup target add aarch64-apple-ios`) and python3.
set -euo pipefail

BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$BUILD_DIR/../.." && pwd)"
TARGET=aarch64-apple-ios
export IPHONEOS_DEPLOYMENT_TARGET=17.0

if [[ "${GITHUB_ACTIONS:-}" == true && -s "$REPO_ROOT/app/Madeira/libmadeira_iroh.a" &&
      -s "$REPO_ROOT/app/Madeira/legal/LICENSES-iroh-crates.txt" ]]; then
    echo "Using the input-matched iroh iOS cache"
    exit 0
fi

cd "$BUILD_DIR"
rustup target add "$TARGET"
cargo build --release --locked --target "$TARGET"
cp "target/$TARGET/release/libmadeira_iroh.a" "$REPO_ROOT/app/Madeira/libmadeira_iroh.a"
echo "-> app/Madeira/libmadeira_iroh.a"
bash "$BUILD_DIR/dedupe-std.sh"
mkdir -p "$REPO_ROOT/app/Madeira/legal"
python3 "$BUILD_DIR/notices.py" "$REPO_ROOT/app/Madeira/legal/LICENSES-iroh-crates.txt"
