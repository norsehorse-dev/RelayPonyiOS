#!/usr/bin/env bash
# Build RelayPonyPake's pake-ffi into an XCFramework plus Swift bindings, for RelayPonyKit.
# Run from the repo root: bash scripts/build-pake.sh
# Prereqs: rustup (toolchain pinned by RelayPonyPake's rust-toolchain.toml), Xcode command line tools.
#
# Adapted from PassPony's scripts/build-core.sh. Adds a macOS slice so `swift test` in
# RelayPonyKit can run the real PAKE on the Mac.
#
# The simulator and macOS slices are universal (arm64 + x86_64). A build for the generic iOS
# Simulator destination compiles both architectures, and an arm64-only simulator slice fails to
# link the x86_64 half with "Undefined symbols ... _uniffi_relaypony_pake_ffi_*".

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="${RELAYPONY_PAKE:-$HOME/Apps/RelayPonyPake}"
KIT="$REPO/RelayPonyKit"
OUT_VENDOR="$KIT/Vendor"
OUT_GEN="$KIT/Sources/RelayPonyPake"
FFI=relaypony_pake_ffi

[[ -d "$CORE/crates/pake-ffi" ]] || { echo "RelayPonyPake not found at $CORE (set RELAYPONY_PAKE)"; exit 1; }

# Match the app and RelayPonyKit minimums (Package.swift: iOS 17, macOS 14).
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export MACOSX_DEPLOYMENT_TARGET=14.0

pushd "$CORE" >/dev/null

rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin x86_64-apple-darwin

export RUSTFLAGS="--remap-path-prefix=$CORE=/relaypony-pake --remap-path-prefix=$HOME=/home${RUSTFLAGS:+ $RUSTFLAGS}"

cargo build --locked --release -p pake-ffi --target aarch64-apple-ios
cargo build --locked --release -p pake-ffi --target aarch64-apple-ios-sim
cargo build --locked --release -p pake-ffi --target x86_64-apple-ios
cargo build --locked --release -p pake-ffi --target aarch64-apple-darwin
cargo build --locked --release -p pake-ffi --target x86_64-apple-darwin
# Bindings come from a host debug build: the release profile strips the metadata bindgen reads.
cargo build --locked -p pake-ffi

TARGET_DIR="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')"
HOST_LIB="$TARGET_DIR/debug/lib$FFI.dylib"
[[ -f "$HOST_LIB" ]] || { echo "Host library not found at $HOST_LIB"; exit 1; }

BINDINGS=/tmp/relaypony-pake-bindings
rm -rf "$BINDINGS"
cargo run -q --locked -p pake-ffi --features cli --bin uniffi-bindgen -- \
  generate --library "$HOST_LIB" --language swift --out-dir "$BINDINGS" --no-format

popd >/dev/null

mkdir -p "$OUT_GEN"
cp "$BINDINGS/$FFI.swift" "$OUT_GEN/$FFI.swift"

HEADERS=/tmp/relaypony-pake-headers
rm -rf "$HEADERS"; mkdir -p "$HEADERS"
cp "$BINDINGS/${FFI}FFI.h" "$HEADERS/"
cp "$BINDINGS/${FFI}FFI.modulemap" "$HEADERS/module.modulemap"

# One fat library per platform: an xcframework takes a single library per platform variant.
FAT=/tmp/relaypony-pake-fat
rm -rf "$FAT"; mkdir -p "$FAT/ios-sim" "$FAT/macos"
lipo -create \
  "$TARGET_DIR/aarch64-apple-ios-sim/release/lib$FFI.a" \
  "$TARGET_DIR/x86_64-apple-ios/release/lib$FFI.a" \
  -output "$FAT/ios-sim/lib$FFI.a"
lipo -create \
  "$TARGET_DIR/aarch64-apple-darwin/release/lib$FFI.a" \
  "$TARGET_DIR/x86_64-apple-darwin/release/lib$FFI.a" \
  -output "$FAT/macos/lib$FFI.a"

rm -rf "$OUT_VENDOR/${FFI}FFI.xcframework"
mkdir -p "$OUT_VENDOR"
xcodebuild -create-xcframework \
  -library "$TARGET_DIR/aarch64-apple-ios/release/lib$FFI.a" -headers "$HEADERS" \
  -library "$FAT/ios-sim/lib$FFI.a" -headers "$HEADERS" \
  -library "$FAT/macos/lib$FFI.a" -headers "$HEADERS" \
  -output "$OUT_VENDOR/${FFI}FFI.xcframework"

echo "Done. Produced:"
echo "  $OUT_VENDOR/${FFI}FFI.xcframework"
echo "  $OUT_GEN/$FFI.swift"
