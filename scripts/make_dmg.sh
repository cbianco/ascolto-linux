#!/bin/sh
# Package the release runtime separately from the developer's virtual environment.
set -eu

bundle=${1:-bin/Ascolto.app}
out_dir=${2:-dist}
identity=${3:--}
here=$(cd "$(dirname "$0")" && pwd)
cache=${ASCOLTO_DMG_CACHE:-build/dmg-runtime}

[ -d "$bundle" ] || { echo "make_dmg: missing $bundle" >&2; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")
name=$(basename "$bundle" .app)
mkdir -p "$out_dir" "$cache"
cache=$(cd "$cache" && pwd -P)
dmg="$out_dir/$name-$version.dmg"

# Keep the previous image until its replacement has passed verification.
stage=$(mktemp -d "$out_dir/.ascolto-dmg.XXXXXX")
download=
trap 'rm -rf "$stage"; if [ -n "$download" ]; then rm -f "$download"; fi' EXIT
trap 'exit 1' INT TERM
stage=$(cd "$stage" && pwd -P)
app="$stage/image/$name.app"
resources="$app/Contents/Resources"
mkdir -p "$app" "$stage/wheels"
rsync -a --exclude '/Contents/Resources/python' "$bundle/" "$app/"
ln -s /Applications "$stage/image/Applications"

while read -r digest url; do
    case "$digest" in ''|'#'*) continue ;; esac
    file="$cache/${url##*/}"
    if [ ! -f "$file" ]; then
        download=$(mktemp "$cache/.download.XXXXXX")
        curl --fail --location --silent --show-error --retry 3 "$url" -o "$download"
        echo "$digest  $download" | shasum -a 256 -c - >/dev/null
        mv "$download" "$file"
        download=
    else
        echo "$digest  $file" | shasum -a 256 -c - >/dev/null || {
            echo "make_dmg: remove the damaged cache entry $file and retry" >&2
            exit 1
        }
    fi
    case "$file" in
        *.tar.gz) tar -xzf "$file" -C "$resources" ;;
        *.whl) ln -s "$file" "$stage/wheels/" ;;
    esac
done < "$here/dmg-runtime.sha256"

runtime="$resources/python"
python="$runtime/bin/python3"
"$python" -IBm pip --isolated --disable-pip-version-check install --no-index --no-cache-dir \
    --no-compile --only-binary=:all: --find-links "$stage/wheels" -r "$here/requirements-recap.txt"
# pip's generated command-line tools embed staging paths in their shebangs.
find "$runtime/bin" ! -type d ! -name python ! -name python3 ! -name python3.13 -delete
"$python" -IB "$here/verify_dmg_runtime.py" "$runtime"

codesign --force --deep --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
hdiutil create -quiet -volname "$name" -srcfolder "$stage/image" -fs HFS+ \
    -format UDZO -imagekey zlib-level=9 "$stage/release.dmg"
codesign --force --sign "$identity" "$stage/release.dmg"
hdiutil verify -quiet "$stage/release.dmg"
mv -f "$stage/release.dmg" "$dmg"
echo "$dmg"
