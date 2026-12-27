#!/usr/bin/env bash
# Build the llama-server Nib ships: llama.cpp at a fixed version plus our patch
# (scripts/llama/). One self-contained binary: no Homebrew libraries, no web UI,
# macOS 13 and any Apple Silicon Mac.
#
# Usage: scripts/build-llama-server.sh          # → .build/llama/llama-server
#
# package.sh runs this when the binary is missing or the version/patch changed.

set -euo pipefail
cd "$(dirname "$0")/.."

TAG="b9158"
COMMIT="3e037f313c2c4cfce897d9be8f43954283a61de1"
PATCH="$PWD/scripts/llama/keep-table-on-disk.patch"
DIR="$PWD/.build/llama"
STAMP="$COMMIT $(cat "$PATCH" "$0" | shasum -a 256 | cut -c1-16)"

if [[ -x "$DIR/llama-server" && "$(cat "$DIR/stamp" 2>/dev/null)" == "$STAMP" ]]; then
  echo "▸ llama-server is up to date"; exit 0
fi

echo "▸ Building llama-server ($TAG + patch)…"
rm -rf "$DIR"; mkdir -p "$DIR"
git -c advice.detachedHead=false clone -q --depth 1 --branch "$TAG" https://github.com/ggml-org/llama.cpp "$DIR/src"
[[ "$(git -C "$DIR/src" rev-parse HEAD)" == "$COMMIT" ]] || { echo "✗ $TAG is not the expected commit" >&2; exit 1; }
git -C "$DIR/src" apply "$PATCH"

# LLAMA_USE_PREBUILT_WEBUI=OFF: otherwise the build runs npm install.
cmake -S "$DIR/src" -B "$DIR/build" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_CPU_ARM_ARCH=armv8.2-a+dotprod+fp16 \
  -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_OPENMP=OFF -DLLAMA_OPENSSL=OFF -DLLAMA_CURL=OFF \
  -DLLAMA_BUILD_WEBUI=OFF -DLLAMA_USE_PREBUILT_WEBUI=OFF \
  -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF > "$DIR/configure.log"
cmake --build "$DIR/build" --target llama-server -j "$(( $(sysctl -n hw.ncpu) - 2 ))" > "$DIR/build.log" 2>&1 \
  || { tail -20 "$DIR/build.log" >&2; exit 1; }
cp "$DIR/build/bin/llama-server" "$DIR/llama-server"; strip -x "$DIR/llama-server"

# Anything outside the system would be missing on other Macs.
if otool -L "$DIR/llama-server" | awk 'NR>1{print $1}' | grep -vE '^(/usr/lib/|/System/)'; then
  echo "✗ the server depends on libraries that are not part of macOS" >&2; exit 1
fi
codesign --force -s - "$DIR/llama-server" 2>/dev/null
echo "$STAMP" > "$DIR/stamp"
rm -rf "$DIR/src" "$DIR/build"
echo "✓ $DIR/llama-server"
