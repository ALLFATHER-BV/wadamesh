#!/bin/sh
# Builds wadamesh for the M5Stack Cardputer Zero on a 64-bit Linux PC (Debian/Ubuntu):
#   sudo apt install cmake ninja-build g++-aarch64-linux-gnu libsdl2-dev python3 curl pkg-config
#   and gtkmm for arm64, for the HDMI desktop app (wadamesh-gtk, #980): on Debian
#   sudo dpkg --add-architecture arm64 && sudo apt update && sudo apt install libgtkmm-3.0-dev:arm64 libfontconfig-dev:arm64
#   (on an arm64 host, libgtkmm-3.0-dev; scripts/build/zero-release.sh builds it all in Docker)
#   web/zero/build.sh            -> web/zero/out/wadamesh-zero.tar.gz (copy it to the Zero)
#                                   and web/zero/out/wadamesh_<V>_arm64.deb (make-deb.sh; needs dpkg-deb)
# WADA_FW_TAG=beta_N bakes a release tag in (scripts/build/zero-release.sh does this in Docker).
set -e
ZERO="$(cd "$(dirname "$0")" && pwd)"; WEB="$(dirname "$ZERO")"
# Always: it only re-fetches a dep whose pinned ref changed. zero-release.sh keeps third_party
# in a Docker volume, so a Mesh.h-exists check built beta_111 against the old core pin.
"$WEB/fetch-deps.sh"
[ -f "$WEB/desktop/sdl2-include/SDL.h" ] || "$WEB/desktop/vendor-sdl2-headers.sh"
TC="$ZERO/aarch64-toolchain.cmake"
cmake -S "$WEB" -B "$WEB/build-zero-arm64" -G Ninja -DCMAKE_BUILD_TYPE=Release -DWADA_ZERO=ON -DWADA_FW_TAG="${WADA_FW_TAG:-}" -DCMAKE_TOOLCHAIN_FILE="$TC" >/dev/null
cmake --build "$WEB/build-zero-arm64" --target wadamesh-host
cmake -S "$WEB" -B "$WEB/build-desktop-arm64" -G Ninja -DCMAKE_BUILD_TYPE=Release -DWADA_DESKTOP_DLSDL=ON \
      -DWADA_SDL2_INCLUDE="$WEB/desktop/sdl2-include" -DWADA_FW_TAG="${WADA_FW_TAG:-}" -DCMAKE_TOOLCHAIN_FILE="$TC" >/dev/null
cmake --build "$WEB/build-desktop-arm64" --target wadamesh-host
# wadamesh-gtk links gtkmm, a C++ library itself: it takes the system's libstdc++, not a
# static one (CMAKE_EXE_LINKER_FLAGS= drops the toolchain's -static-libstdc++).
"$WEB/gtk/fetch-fonts.sh" >/dev/null
[ "$(uname -m)" = aarch64 ] || export PKG_CONFIG_LIBDIR=/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig
cmake -S "$WEB" -B "$WEB/build-gtk-arm64" -G Ninja -DCMAKE_BUILD_TYPE=Release -DWADA_GTK=ON -DWADA_GTK_ZERO=ON \
      -DWADA_FW_TAG="${WADA_FW_TAG:-}" -DCMAKE_TOOLCHAIN_FILE="$TC" -DCMAKE_EXE_LINKER_FLAGS= >/dev/null
cmake --build "$WEB/build-gtk-arm64" --target wadamesh-host
OUT="$ZERO/out/wadamesh-zero"; rm -rf "$ZERO/out"; mkdir -p "$OUT/fonts"
aarch64-linux-gnu-strip -o "$OUT/wadamesh-zero" "$WEB/build-zero-arm64/wadamesh-host"
aarch64-linux-gnu-strip -o "$OUT/wadamesh-desktop" "$WEB/build-desktop-arm64/wadamesh-host"
aarch64-linux-gnu-strip -o "$OUT/wadamesh-gtk" "$WEB/build-gtk-arm64/wadamesh-gtk"
cp "$WEB/build-gtk-arm64/fonts/"*.ttf "$WEB/build-gtk-arm64/fonts/FONT_LICENSES.txt" "$OUT/fonts/"
cp -r "$ZERO/dist/." "$OUT/"
cp "$WEB/../scripts/build/make_cities.py" "$OUT/"
(cd "$ZERO/out" && tar czf wadamesh-zero.tar.gz wadamesh-zero)
echo "-> $ZERO/out/wadamesh-zero.tar.gz"
"$ZERO/make-deb.sh"
