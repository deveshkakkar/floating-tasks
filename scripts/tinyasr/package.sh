#!/bin/bash
# Build locally, never fetch models during app startup or Xcode builds.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
revision=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
src=${1:-"$root/.voice-source"}
if [[ ! -d "$src" ]]; then
  git clone --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr "$src"
  git -C "$src" sparse-checkout set --no-cone '/Cargo.toml' '/src/' '/include/' '/models/en-es-it-pt.tzf.gz' '/models/silero_vad.onnx.gz' '/LICENSE'
  git -C "$src" checkout --detach "$revision"
fi
cd "$src"
test "$(git rev-parse HEAD)" = "$revision"
test -z "$(git status --porcelain --untracked-files=all -- src include Cargo.toml LICENSE models)"
shasum -a 256 -c <<'HASHES'
7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20  models/en-es-it-pt.tzf.gz
4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13  models/silero_vad.onnx.gz
56637eb7785bbe79e38f97dc445ff47773f4f24ae1aa18bf379d1aec177962d5  include/tinyasr.h
HASHES
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export CARGO_TARGET_DIR="$PWD/target"
cargo build --release --features c-api --target aarch64-apple-ios --target x86_64-apple-ios --target aarch64-apple-ios-sim
out=$(mktemp -d "$root/.voice-build.XXXXXX")
trap 'rm -rf "$out"' EXIT
mkdir -p "$out"/{include,iphoneos,iphonesimulator,Voice}
cp include/tinyasr.h "$out/include"
echo 'module TinyASR { header "tinyasr.h" link "tinyasr" export * }' > "$out/include/module.modulemap"
cp target/aarch64-apple-ios/release/libtinyasr.a "$out/iphoneos"
xcrun lipo -create target/{x86_64-apple-ios,aarch64-apple-ios-sim}/release/libtinyasr.a -output "$out/iphonesimulator/libtinyasr.a"
gzip -dc models/en-es-it-pt.tzf.gz > "$out/Voice/english.tzf"
gzip -dc models/silero_vad.onnx.gz > "$out/Voice/silero.onnx"
cp LICENSE "$out/Voice/TinyASR-License.txt"
cp "$root/scripts/tinyasr/Silero-License.txt" "$out/Voice/"
mkdir -p "$root/.voice"
cp -R "$out/." "$root/.voice/"
