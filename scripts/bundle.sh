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
ENGINE=engine/build/qemu/qemu-system-aarch64
if [ -x "$ENGINE" ]; then
  mkdir -p "$APP/Contents/Helpers"
  cp "$ENGINE" "$APP/Contents/Helpers/metaldroid-qemu"
  # QEMU's build attaches an icon as a resource fork, which codesign refuses.
  xattr -c "$APP/Contents/Helpers/metaldroid-qemu"
  codesign --force --sign "$IDENTITY" --entitlements Support/Engine.entitlements "$APP/Contents/Helpers/metaldroid-qemu"
else
  echo "No GPU engine, so Android will draw on the CPU. Build it with scripts/engine.sh, then run this again."
fi
codesign --force --sign "$IDENTITY" --entitlements Support/MetalDroid.entitlements "$APP"
echo "Built $APP"
