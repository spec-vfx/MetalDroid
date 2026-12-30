#!/bin/bash
# Builds dist/MetalDroid.app. Virtualization.framework refuses to run without
# the entitlement, so the app must be signed; ad-hoc ("-") is enough locally.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
IDENTITY="${CODESIGN_IDENTITY:--}"
swift build -c "$CONFIG" --product MetalDroid
BIN="$(swift build -c "$CONFIG" --show-bin-path)"
APP="${APP:-dist/MetalDroid.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/MetalDroid" "$APP/Contents/MacOS/MetalDroid"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp -R "$BIN/MetalDroid_MetalDroidCore.bundle" "$BIN/MetalDroid_MetalDroidApp.bundle" "$APP/Contents/Resources/"
OUT="${ENGINE_BUILD:-engine/build}"
ENGINE="$OUT/qemu/qemu-system-aarch64"
if [ -x "$ENGINE" ]; then
  HELPERS="$APP/Contents/Helpers"; LIBS="$APP/Contents/Frameworks"; NOTICES="$APP/Contents/Resources/Licenses"
  mkdir -p "$HELPERS" "$LIBS" "$NOTICES" "$APP/Contents/Resources/qemu"
  cp "$ENGINE" "$HELPERS/metaldroid-qemu"
  if [ -x "$OUT/qemu/qemu-img" ]; then cp "$OUT/qemu/qemu-img" "$HELPERS/"; fi
  for src in "$OUT"/qemu-*/; do
    cp "$src/COPYING" "$NOTICES/QEMU-GPL-2.0.txt"
    cp "$src/COPYING.LIB" "$NOTICES/GLib-and-gettext-LGPL-2.1.txt"
    bunzip2 -kc "$src/pc-bios/edk2-aarch64-code.fd.bz2" > "$APP/Contents/Resources/qemu/edk2-aarch64-code.fd"
    cp "$src/pc-bios/edk2-licenses.txt" "$NOTICES/"
  done
  # Homebrew's libraries go inside the app, so it runs on Macs without Homebrew.
  BREW="$(brew --prefix)"
  localize() {
    local dep name keg
    { otool -L "$1" | awk -v b="$BREW/" 'NR > 1 && index($1, b) == 1 { print $1 }'; } | while read -r dep; do
      name="$(basename "$dep")"
      if [ ! -f "$LIBS/$name" ]; then
        cp -L "$dep" "$LIBS/$name"; chmod u+w "$LIBS/$name"
        install_name_tool -id "@executable_path/../Frameworks/$name" "$LIBS/$name" 2> /dev/null
        keg="$(cd "$(dirname "$(realpath "$dep")")/.." && pwd)"
        find -L "$keg" -maxdepth 1 -type f \( -iname 'COPYING*' -o -iname 'LICEN*' -o -iname 'COPYRIGHT*' \) | while read -r l; do
          cp "$l" "$NOTICES/$(basename "$(dirname "$keg")")-$(basename "$l" .txt).txt"
        done
        localize "$LIBS/$name"
      fi
      install_name_tool -change "$dep" "@executable_path/../Frameworks/$name" "$1" 2> /dev/null
    done
  }
  for f in "$HELPERS"/*; do localize "$f"; done
  for f in "$LIBS"/* "$HELPERS"/*; do
    # QEMU's build attaches an icon as a resource fork, which codesign refuses.
    xattr -c "$f"
    case "$f" in
      */metaldroid-qemu) codesign --force --sign "$IDENTITY" --entitlements Support/Engine.entitlements "$f" ;;
      *) codesign --force --sign "$IDENTITY" "$f" ;;
    esac
  done
  if otool -L "$HELPERS"/* "$LIBS"/* | grep "$BREW/"; then echo "These still need Homebrew."; exit 1; fi
else
  echo "No GPU engine, so Android will draw on the CPU. Build it with scripts/engine.sh, then run this again."
fi
codesign --force --sign "$IDENTITY" --entitlements Support/MetalDroid.entitlements "$APP"
echo "Built $APP"
