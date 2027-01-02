#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# The fonts the GTK desktop app (web/gtk) draws with, at the SAME pinned versions the
# LVGL UI's baked fonts come from (scripts/build/gen-touch-fonts.sh): Montserrat for
# the text, Lucide for the app icons, on Lucide's own codepoints (src/ui-touch/ui_icons.h).
# Into web/third_party/fonts/ (gitignored); the build copies them next to the program
# and the Zero .deb installs them in /usr/share/wadamesh/fonts.
#
#   web/gtk/fetch-fonts.sh          fetch what is missing
#   web/gtk/fetch-fonts.sh --force  fetch them all again
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(pwd)/third_party/fonts"
FORCE=0; [ "${1:-}" = "--force" ] && FORCE=1
mkdir -p "$OUT"

sha256() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else sha256sum "$1" | awk '{print $1}'; fi
}
verify() {   # verify <file> <sha256>
  local got; got="$(sha256 "$1")"
  [ "$got" = "$2" ] || { echo "!! $(basename "$1"): sha256 $got, expected $2" >&2; rm -f "$1"; exit 1; }
}
have() { [ "$FORCE" = 0 ] && [ -f "$OUT/$1" ] && [ "$(sha256 "$OUT/$1")" = "$2" ]; }
fetch() {   # fetch <name> <url> <sha256>
  if have "$1" "$3"; then echo "  ok  $1"; return; fi
  echo "  get $1"
  curl -fsSL --retry 3 "$2" -o "$OUT/$1.part"
  verify "$OUT/$1.part" "$3"
  mv "$OUT/$1.part" "$OUT/$1"
}

# Montserrat: the UI font. Medium is LVGL's own copy (its built-in fonts are made from it);
# SemiBold and Bold from the upstream release the touch fonts use.
fetch Montserrat-Medium.ttf \
  https://raw.githubusercontent.com/lvgl/lvgl/v8.4.0/scripts/built_in_font/Montserrat-Medium.ttf \
  421f26b23e2be6b98373d32acd3cb2897b154d4bf0a77d26534ce476e4cbed53
fetch Montserrat-SemiBold.ttf \
  https://raw.githubusercontent.com/JulietaUla/Montserrat/v7.222/fonts/ttf/Montserrat-SemiBold.ttf \
  49fbfce003ad1692d7c9a6502791577088c12c50088d4caa27dbbfe540ad9d13
fetch Montserrat-Bold.ttf \
  https://raw.githubusercontent.com/JulietaUla/Montserrat/v7.222/fonts/ttf/Montserrat-Bold.ttf \
  4e6d93bc38122c371acb8dc0dbefbf2649c235191e1be136bb5720546d719808

# Lucide 1.52.0: the icon font out of the lucide-static package.
LUCIDE_SHA=124ecc64b91a158fc519eefdaaead89a2d9e2c39b6f9c8429c5584c93a0be451
if have lucide.ttf "$LUCIDE_SHA"; then echo "  ok  lucide.ttf"
else
  echo "  get lucide.ttf"
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  curl -fsSL --retry 3 https://registry.npmjs.org/lucide-static/-/lucide-static-1.52.0.tgz -o "$tmp/l.tgz"
  verify "$tmp/l.tgz" 4d2aa079171e4eba4c704844b8b0c9edb6e4cfb2fb8bd86f7b14353994f04a87
  tar -xzf "$tmp/l.tgz" -C "$tmp" package/font/lucide.ttf
  verify "$tmp/package/font/lucide.ttf" "$LUCIDE_SHA"
  mv "$tmp/package/font/lucide.ttf" "$OUT/lucide.ttf"
fi
echo "fonts -> $OUT"
