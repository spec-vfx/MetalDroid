#!/bin/bash
# Makes the files for a release in dist/: MetalDroid.dmg, and the source of everything GPL or LGPL inside it.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${ENGINE_BUILD:-$PWD/engine/build}"
VERSION="$(sed -n 's/^VERSION=//p' scripts/engine.sh)"; SHA256="$(sed -n 's/^SHA256=//p' scripts/engine.sh)"
[ -x "$OUT/qemu/qemu-system-aarch64" ] || ./scripts/engine.sh
APP=dist/MetalDroid.app ./scripts/bundle.sh

STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
mkdir "$STAGE/dmg"
ditto dist/MetalDroid.app "$STAGE/dmg/MetalDroid.app"
ln -s /Applications "$STAGE/dmg/Applications"
rm -f dist/MetalDroid.dmg
# Fails now and then with "Resource busy", mostly on GitHub's Macs.
for try in 1 2 3 4 5; do
  if hdiutil create -ov -volname MetalDroid -srcfolder "$STAGE/dmg" -format ULFO dist/MetalDroid.dmg; then break; fi
  [ "$try" -lt 5 ] || exit 1
  sleep 5
done

S="$STAGE/MetalDroid-third-party-source"; mkdir "$S"
curl -fsSL "https://download.qemu.org/qemu-$VERSION.tar.xz" -o "$S/qemu-$VERSION.tar.xz"
echo "$SHA256  $S/qemu-$VERSION.tar.xz" | shasum -a 256 -c - > /dev/null
cp -R engine/patch.py engine/shim scripts/engine.sh Sources/CFrameRing "$S/"
for f in glib libslirp pixman gettext pcre2; do
  brew fetch --quiet --build-from-source --formula "$f" > /dev/null
  cp -L "$(brew --cache --build-from-source --formula "$f")" "$S/"
  cp "$(brew --prefix "$f")/.brew/$f.rb" "$S/homebrew-$f.rb"
done
echo "Source for the QEMU and library builds inside MetalDroid.app. engine.sh and patch.py turn QEMU $VERSION into MetalDroid's engine. The .rb files are the recipes Homebrew built the libraries with." > "$S/README.txt"
tar -cf dist/MetalDroid-third-party-source.tar -C "$STAGE" MetalDroid-third-party-source
(cd dist && shasum -a 256 MetalDroid.dmg MetalDroid-third-party-source.tar | tee SHA256SUMS.txt)
