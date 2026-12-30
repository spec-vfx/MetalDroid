#!/bin/bash
# Builds MetalDroid's GPU engine: QEMU with its virtio-gpu device connected to the gfxstream library that
# ships with Google's Android Emulator. Takes about two minutes. Output: engine/build/qemu/qemu-system-aarch64
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=11.2.0
SHA256=baae6eac4a6dbeffaff194e23f0fe7f72514480071bb2d0f0e9b70c3b4aaded5
OUT="${ENGINE_BUILD:-$PWD/engine/build}"
JOBS="${JOBS:-$(($(sysctl -n hw.ncpu) - 2))}"

missing=()
for f in glib libslirp meson ninja pixman pkgconf; do [ -d "$(brew --prefix)/opt/$f" ] || missing+=("$f"); done
if [ ${#missing[@]} -gt 0 ]; then echo "Install these first: brew install ${missing[*]}"; exit 1; fi

mkdir -p "$OUT/shim/include/rutabaga_gfx" "$OUT/shim/lib/pkgconfig" "$OUT/qemu"
if [ ! -f "$OUT/qemu-$VERSION/.metaldroid" ]; then
  curl -fL --progress-bar "https://download.qemu.org/qemu-$VERSION.tar.xz" -o "$OUT/qemu.tar.xz"
  echo "$SHA256  $OUT/qemu.tar.xz" | shasum -a 256 -c - || { echo "The QEMU download is damaged or was changed."; exit 1; }
  rm -rf "$OUT/qemu-$VERSION"
  tar -xf "$OUT/qemu.tar.xz" -C "$OUT" && rm "$OUT/qemu.tar.xz"
  python3 -I engine/patch.py "$OUT/qemu-$VERSION"
  touch "$OUT/qemu-$VERSION/.metaldroid"
fi

cp engine/shim/rutabaga_gfx_ffi.h Sources/CFrameRing/include/frame_ring.h "$OUT/shim/include/rutabaga_gfx/"
clang -O2 -Wall -Wno-unused-parameter -c engine/shim/shim.c -o "$OUT/shim/shim.o"
rm -f "$OUT/shim/lib/librutabaga_gfx_ffi.a"
ar rcs "$OUT/shim/lib/librutabaga_gfx_ffi.a" "$OUT/shim/shim.o"
cat > "$OUT/shim/lib/pkgconfig/rutabaga_gfx_ffi.pc" <<P
Name: rutabaga_gfx_ffi
Description: MetalDroid's bridge to gfxstream
Version: 0.1.6
Cflags: -I"$OUT/shim/include"
Libs: -L"$OUT/shim/lib" -lrutabaga_gfx_ffi
P

cd "$OUT/qemu"
if [ ! -f build.ninja ]; then
  PKG_CONFIG_PATH="$OUT/shim/lib/pkgconfig" "../qemu-$VERSION/configure" --target-list=aarch64-softmmu \
    --without-default-features --enable-system --enable-hvf --enable-slirp --enable-vnc --enable-pixman \
    --enable-rutabaga-gfx --enable-virtfs --enable-coreaudio --enable-fdt=internal --enable-tools --disable-docs > configure.log 2>&1 \
    || { tail -20 configure.log; exit 1; }
fi
# The bridge is a static library that ninja doesn't track.
rm -f qemu-system-aarch64 qemu-system-aarch64-unsigned
ninja -j "$JOBS" qemu-system-aarch64 qemu-img > build.log 2>&1 || { grep -m 20 -E 'error|FAILED' build.log; exit 1; }
echo "Built $OUT/qemu/qemu-system-aarch64"
