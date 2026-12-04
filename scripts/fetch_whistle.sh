#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
# The 3.3.1 SDK is the release matching the vendored headers and macOS library.
sdk=https://huggingface.co/Cactus-Compute/needle3/resolve/93e88ede867e4311c39151285e74df513e4b835b
model=https://huggingface.co/Cactus-Compute/whistle/resolve/88cb00eeb8928ddbcd410b491584f938ba030b07/whistle.cact
platform=${1:-linux-x86_64}
case "$platform" in
    macos-arm64) dest="$root/vendor/needle"; weights="$root/models/whistle.cact" ;;
    linux-x86_64) dest="$root/third_party/whistle"; weights="$dest/whistle.cact" ;;
    *) echo "Unsupported Whistle SDK platform: $platform" >&2; exit 2 ;;
esac
mkdir -p "$dest" "$(dirname "$weights")"
stage=$(mktemp -d "$dest/.fetch.XXXXXX")
trap 'rm -rf "$stage"' EXIT

fetch() {
    local url=$1 file=$2
    if [[ -s "$file" ]]; then return; fi
    curl -fsSL --retry 2 "$url" -o "$stage/download"
    mv "$stage/download" "$file"
}

fetch "$sdk/$platform/needle.h" "$dest/needle.h"
fetch "$sdk/$platform/libneedle.a" "$dest/libneedle.a"
if [[ "$platform" == linux-x86_64 && ! -s "$dest/libneedle.so" ]]; then
    fetch "$sdk/python/cactus_needle-3.3.1-py3-none-manylinux2014_x86_64.whl" "$stage/needle.whl"
    python3 - "$stage/needle.whl" "$stage/libneedle.so" <<'PY'
import shutil
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as wheel, wheel.open("needle/libneedle3.so") as source:
    with open(sys.argv[2], "wb") as target:
        shutil.copyfileobj(source, target)
PY
    mv "$stage/libneedle.so" "$dest/libneedle.so"
fi
fetch "$model" "$weights"
