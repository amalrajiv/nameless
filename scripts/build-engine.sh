#!/bin/zsh
# Builds the Rust WireGuard bridge (Engine/nameless-wg-ffi) and packages it as
# Engine/build/NamelessWGFFI.xcframework for SwiftPM and Xcode. Run before `swift test`.
# Needs Rust (rustup) and Xcode. Dependencies are pinned by Engine/nameless-wg-ffi/Cargo.lock.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -d /opt/homebrew/opt/rustup/bin ]] && export PATH=/opt/homebrew/opt/rustup/bin:$PATH
CRATE=Engine/nameless-wg-ffi
TARGET=aarch64-apple-darwin
cargo build --manifest-path $CRATE/Cargo.toml --release --locked --target $TARGET
LIB=$CRATE/target/$TARGET/release/libnameless_wg_ffi.a
if nm -g "$LIB" 2>&1 | grep -q "Not an int attribute"; then
  echo "FAIL: archive contains LLVM bitcode Apple's linker cannot read"; exit 1
fi
OUT=Engine/build/NamelessWGFFI.xcframework
rm -rf "$OUT"
mkdir -p Engine/build
xcodebuild -create-xcframework -library "$LIB" -headers Engine/include -output "$OUT" >/dev/null
echo "Built $OUT"
