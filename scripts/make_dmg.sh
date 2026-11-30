#!/bin/sh
# Build a distributable disk image from the already-assembled bundle.
#
# The app is ad-hoc signed, so the image gets the same treatment: macOS will
# still ask for the audio permission on first launch, but the copy inside the
# image is intact and verifiable. No network, no installer.
set -eu

bundle=${1:-bin/Ascolto.app}
out_dir=${2:-dist}

[ -d "$bundle" ] || { echo "make_dmg: missing $bundle" >&2; exit 1; }

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")
name=$(basename "$bundle" .app)
mkdir -p "$out_dir"
dmg="$out_dir/$name-$version.dmg"

stage=$(mktemp -d "${TMPDIR:-/tmp}/ascolto-dmg.XXXXXX")
trap 'rm -rf "$stage"' EXIT INT TERM

# The image is the installed layout: the app next to the folder it belongs in.
cp -R "$bundle" "$stage/"
ln -s /Applications "$stage/Applications"

# Re-create rather than update: a stale image keeps files that are gone.
rm -f "$dmg"
hdiutil create -quiet -volname "$name" -srcfolder "$stage" -fs HFS+ \
    -format UDZO -imagekey zlib-level=9 -ov "$dmg"
codesign --force --sign - "$dmg" >/dev/null 2>&1 || true
hdiutil verify -quiet "$dmg"

echo "$dmg"
