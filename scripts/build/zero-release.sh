#!/usr/bin/env bash
# Build the M5Stack Cardputer Zero release archive (wadamesh-zero.tar.gz) and Debian
# package (wadamesh_<N>_arm64.deb, for apt and the CardputerZero app store) for a tag.
#
#   scripts/build/zero-release.sh beta_107      -> out/zero_beta_107/wadamesh-zero.tar.gz
#                                                  out/zero_beta_107/wadamesh_107_arm64.deb (+ .sha256 each)
#
# The Cardputer Zero is not an ESP32: WADAMESH runs there as an aarch64 Linux program
# built from web/ (CARDPUTER_ZERO.md, web/zero/). release.sh cannot build it, so this
# script does, and release.sh injects the archive afterwards (step 2d), the same way
# the ESP-IDF boards come in from p4-release.sh.
#
# On a Mac (Apple Silicon or Intel with arm64 emulation) it builds in a Debian trixie
# arm64 container: the Zero's image is Debian 13, and the UI needs glibc >= 2.38
# (strlcpy), so a bookworm build does not compile. On an arm64 Linux host with the
# packages below installed it builds natively (ZERO_NATIVE=1). Docker that isn't running is
# started for the build and stopped again afterwards (scripts/build/ensure-docker.sh).
# The toolchain comes from a local image made once from web/zero/builder.Dockerfile, and the
# CMake build folders are kept in the wadamesh-zero-build volume, so a rebuild only compiles
# what changed. ZERO_CLEAN=1 empties that volume first (a from-scratch build).
#
# The binary is verified to carry the tag before the archive is accepted.
set -euo pipefail
TAG="${1:?usage: zero-release.sh <tag>   e.g. beta_107}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/out/zero_$TAG"
STOP_DOCKER=""; CHK=""; CONTAINER=""
cleanup() {
  [ -z "$CHK" ] || rm -rf "$CHK"
  [ -z "$CONTAINER" ] || docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  [ -z "$STOP_DOCKER" ] || "$ROOT/scripts/build/ensure-docker.sh" --stop || true
}
trap cleanup EXIT
rm -rf "$OUT"; mkdir -p "$OUT"

if [ -n "${ZERO_NATIVE:-}" ]; then
  WADA_FW_TAG="$TAG" "$ROOT/web/zero/build.sh"
  cp "$ROOT/web/zero/out/wadamesh-zero.tar.gz" "$ROOT"/web/zero/out/wadamesh_*_arm64.deb "$OUT/"
else
  # Starts Docker if it isn't running, and stops it again when the build is done.
  DOCKER_STATE="$("$ROOT/scripts/build/ensure-docker.sh")" ||
    { echo "zero-release: Docker isn't available (or run on arm64 Linux with ZERO_NATIVE=1)" >&2; exit 1; }
  [ "$DOCKER_STATE" != started ] || STOP_DOCKER=1
  # The toolchain image, named after its Dockerfile's hash: made once, again when that changes.
  DOCKERFILE="$ROOT/web/zero/builder.Dockerfile"
  IMG="wadamesh-zero-builder:$( (shasum -a 256 "$DOCKERFILE" 2>/dev/null || sha256sum "$DOCKERFILE") | cut -c1-12)"
  if ! docker image inspect "$IMG" >/dev/null 2>&1; then
    echo "zero-release: making the toolchain image $IMG (once; later builds reuse it)" >&2
    docker build --platform linux/arm64 -t "$IMG" - < "$DOCKERFILE"
    docker images wadamesh-zero-builder --format '{{.Repository}}:{{.Tag}}' | while read -r old; do
      [ "$old" = "$IMG" ] || docker rmi "$old" >/dev/null 2>&1 || true
    done
  fi
  if [ -n "${ZERO_CLEAN:-}" ]; then
    docker volume rm wadamesh-zero-build >/dev/null 2>&1 || true
  fi
  # The tree is copied into the container (read-only mount), so the host's web/build-*
  # dirs and fetched deps never mix with a Linux build. third_party and the build folders
  # are kept in volumes; tar keeps the files' times, so ninja rebuilds only what changed.
  # The container is named and labelled so an interrupted build's is removed too (cleanup):
  # Ctrl-C reaches only the docker client, as sh (PID 1) ignores it.
  CONTAINER="wadamesh-zero-release-$$"
  trap 'exit 130' INT
  trap 'exit 143' TERM
  docker run --rm --name "$CONTAINER" --label wadamesh.zero-release=1 --platform linux/arm64 -e WADA_FW_TAG="$TAG" \
    -v "$ROOT":/src:ro -v "$OUT":/out -v wadamesh-zero-deps:/deps -v wadamesh-zero-build:/build "$IMG" sh -c '
      set -e
      mkdir -p /w && cd /src
      tar cf - --exclude=./.pio --exclude="./web/build*" --exclude=./web/third_party --exclude=./web/node_modules \
               --exclude=./.git --exclude=./out --exclude=./web/zero/out . | (cd /w && tar xf -)
      cd /w && git init -q . && git config --global --add safe.directory "*"
      ln -s /deps web/third_party
      mkdir -p /build/zero /build/gtk /build/companion
      ln -s /build/zero web/build-zero-arm64 && ln -s /build/gtk web/build-gtk-arm64
      ln -s /build/companion web/build-companion-arm64
      web/zero/build.sh
      cp web/zero/out/wadamesh-zero.tar.gz web/zero/out/wadamesh_*_arm64.deb /out/
    '
fi

# Firmware data gate: the programs inside must name this tag (About, test reports).
CHK="$(mktemp -d)"
tar xzf "$OUT/wadamesh-zero.tar.gz" -C "$CHK"
for p in wadamesh-zero wadamesh-gtk; do
  n="$(strings "$CHK/wadamesh-zero/$p" | grep -c "$TAG" || true)"
  [ "${n:-0}" -gt 0 ] || { echo "ERROR: $p does not embed $TAG" >&2; exit 1; }
done
ls "$CHK/wadamesh-zero/fonts/"*.ttf >/dev/null 2>&1 || { echo "ERROR: the desktop app's fonts are missing" >&2; exit 1; }
# The radio's companion must be able to power the Cap's 3.0 V TCXO.
grep -qa RPI_TCXO_MV "$CHK/wadamesh-zero/raspberrypimc-companion" ||
  { echo "ERROR: the radio's companion is missing, or can't set the TCXO voltage" >&2; exit 1; }
DEB="$(cd "$OUT" && ls wadamesh_*_arm64.deb 2>/dev/null | head -1)"
[ -n "$DEB" ] || { echo "ERROR: the .deb was not built" >&2; exit 1; }
(cd "$OUT" && shasum -a 256 wadamesh-zero.tar.gz > wadamesh-zero.tar.gz.sha256 &&
              shasum -a 256 "$DEB" > "$DEB.sha256")
echo "-> ${OUT#$ROOT/}/wadamesh-zero.tar.gz ($(wc -c < "$OUT/wadamesh-zero.tar.gz" | tr -d ' ') B, embeds $TAG)"
echo "-> ${OUT#$ROOT/}/$DEB ($(wc -c < "$OUT/$DEB" | tr -d ' ') B)"
