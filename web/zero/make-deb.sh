#!/bin/sh
# Packs web/zero/out/wadamesh-zero (from build.sh) into web/zero/out/wadamesh_<V>_arm64.deb,
# laid out for the CardputerZero app store (CardputerZero/packages):
#   /usr/bin/wadamesh-*                         the programs (wadamesh-zero-setup-radio: the Cap radio;
#                                               wadamesh-radio: its companion runs only while WADAMESH is open)
#   /usr/share/polkit-1/rules.d/50-wadamesh-radio.rules   lets the spi group start/stop that companion
#   /usr/share/APPLaunch/...                    the launcher icon (launcher mode, the default)
#   /usr/lib/systemd/system/wadamesh-zero@.service   boot mode, opt-in per user:
#                                               sudo systemctl enable --now wadamesh-zero@$USER
#   /usr/share/wadamesh/                        desktop menu entry and icon, the desktop app's fonts,
#                                               example hook, make_cities.py
#   /var/lib/wadamesh-zero                      data (made by postinst, kept on removal); its
#                                               card/ is the SD card (maps in card/maps)
# Version: WADA_FW_TAG=beta_N -> N; a dev build's git describe (beta_N-K-gHASH[-dirty])
# -> N+K.gHASH[.dirty], after N and before N+1; anything else -> 0~<tag>, none -> 0~local.
set -e
ZERO="$(cd "$(dirname "$0")" && pwd)"
SRC="$ZERO/out/wadamesh-zero"
[ -x "$SRC/wadamesh-zero" ] || { echo "make-deb: run build.sh first" >&2; exit 1; }
T="${WADA_FW_TAG:-}"; N="${T#beta_}"; N="${N%%-*}"
case "$T" in
  "") VER="0~local" ;;
  beta_*) case "$N" in
            ""|*[!0-9]*) VER="0~$(echo "$T" | tr -c 'A-Za-z0-9.+~\n' '.')" ;;
            *) R="${T#beta_$N}"; VER="$N${R:++$(echo "${R#-}" | tr -c 'A-Za-z0-9.\n' '.')}" ;;
          esac ;;
  *) VER="0~$(echo "$T" | tr -c 'A-Za-z0-9.+~\n' '.')" ;;
esac
PKG="$ZERO/out/deb"; rm -rf "$PKG"
B="$PKG/usr/bin"; S="$PKG/usr/share/wadamesh"; A="$PKG/usr/share/APPLaunch"
mkdir -p "$B" "$S/hooks" "$S/fonts" "$A/applications" "$A/share/images" "$PKG/usr/lib/systemd/system" \
         "$PKG/usr/share/polkit-1/rules.d" \
         "$PKG/usr/share/doc/wadamesh" "$PKG/DEBIAN"

for f in wadamesh-zero wadamesh-gtk; do install -m 755 "$SRC/$f" "$B/$f"; done
for f in wadamesh-zero-run wadamesh-hdmi wadamesh-cli wadamesh-launch wadamesh-zero-setup-radio wadamesh-radio; do
  sed 's#/usr/local/bin/#/usr/bin/#g' "$SRC/$f" > "$B/$f"; chmod 755 "$B/$f"
done
# The radio's companion, where MeshCoreRPI's own package has it (the two conflict).
install -D -m 755 "$SRC/raspberrypimc-companion" "$PKG/usr/lib/raspberrypimc/companion/program"
install -m 644 "$SRC/raspberrypimc-companion.service" "$PKG/usr/lib/systemd/system/raspberrypimc-companion.service"
install -m 644 "$SRC/MeshCoreRPI-license.txt" "$PKG/usr/share/doc/wadamesh/MeshCoreRPI-license.txt"
# One unit per user (the image's default user differs: pi, or whoever set the Zero up).
sed -e 's#/usr/local/bin/#/usr/bin/#g' -e 's/^User=pi$/User=%i/' \
    -e 's/^Description=\(.*\)$/Description=\1 (as %i)/' \
    -e '/^\[Service\]$/a StateDirectory=wadamesh-zero' \
    "$SRC/wadamesh-zero.service" > "$PKG/usr/lib/systemd/system/wadamesh-zero@.service"
sed 's#/usr/local/bin/#/usr/bin/#g' "$SRC/wadamesh-applaunch.desktop" > "$A/applications/wadamesh.desktop"
install -m 644 "$SRC/wadamesh-icon.png" "$A/share/images/wadamesh.png"
install -m 644 "$SRC/50-wadamesh-radio.rules" "$PKG/usr/share/polkit-1/rules.d/50-wadamesh-radio.rules"
# A package may not write /usr/share/applications: wadamesh-hdmi --menu copies this per user.
sed -e 's#/usr/local/bin/#/usr/bin/#g' -e 's#/usr/local/share/#/usr/share/#g' \
    -e '/^Exec=/i TryExec=/usr/bin/wadamesh-hdmi' "$SRC/wadamesh.desktop" > "$S/wadamesh.desktop"
install -m 644 "$SRC/wadamesh-radio.menu" "$SRC/wadamesh-radio.directory" "$S/"
install -m 644 "$SRC/wadamesh.png" "$S/wadamesh.png"
install -m 755 "$SRC/hooks/on-message.example" "$S/hooks/on-message.example"
install -m 644 "$SRC/fonts/"*.ttf "$SRC/fonts/FONT_LICENSES.txt" "$S/fonts/"
install -m 644 "$SRC/make_cities.py" "$S/make_cities.py"
cat > "$PKG/usr/share/doc/wadamesh/copyright" <<'EOF'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: wadamesh
Source: https://github.com/ALLFATHER-BV/wadamesh

Files: *
Copyright: ALLFATHER BV
License: GPL-3.0-or-later
 On Debian systems the full text is in /usr/share/common-licenses/GPL-3.

Files: usr/lib/raspberrypimc/companion/program
Copyright: 2025 Scott Powell / rippleradios.com (MeshCoreRPI: https://github.com/engperini/MeshCoreRPI)
License: MIT
 The full text is in /usr/share/doc/wadamesh/MeshCoreRPI-license.txt.
 Built with a change to set the TCXO voltage (scripts/build/patch_meshcorerpi_tcxo.py).

Files: usr/share/wadamesh/fonts/Montserrat-*.ttf
Copyright: 2011 The Montserrat Project Authors (https://github.com/JulietaUla/Montserrat)
License: OFL-1.1
 The full text is in /usr/share/wadamesh/fonts/FONT_LICENSES.txt.

Files: usr/share/wadamesh/fonts/lucide.ttf
Copyright: Lucide Icons and Contributors; Cole Bemis (the icons from Feather)
License: ISC and MIT
 The full texts are in /usr/share/wadamesh/fonts/FONT_LICENSES.txt.
EOF
chmod -R u+rwX,go+rX,go-w "$PKG"

SIZE=$(du -sk "$PKG/usr" | cut -f1)
cat > "$PKG/DEBIAN/control" <<EOF
Package: wadamesh
Version: $VER
Architecture: arm64
Maintainer: ALLFATHER-BV <hey@allfather.io>
Installed-Size: $SIZE
Depends: libc6, libstdc++6, python3, libgtkmm-3.0-1t64, libfontconfig1, libcurl4t64, ca-certificates, i2c-tools, polkitd
Recommends: gpiod
Provides: raspberrypimc-native-companion
Conflicts: raspberrypimc-native-companion
Replaces: raspberrypimc-native-companion
Section: hamradio
Priority: optional
Homepage: https://github.com/ALLFATHER-BV/wadamesh
Description: WADAMESH MeshCore client for the M5Stack Cardputer Zero
 MeshCore chat, channels, contacts and map on the Cardputer Zero's own screen
 and keyboard, using its LoRa companion radio. Starts from the launcher; boot
 mode (owns the LCD from power-on) is one command:
   sudo systemctl enable --now wadamesh-zero@\$USER
 The radio is MeshCoreRPI's companion, which is included (it replaces the
 raspberrypimc-native-companion package). It's set up for the Cap LoRa-1262
 automatically; wadamesh-zero-setup-radio does it again by hand.
 The companion runs only while WADAMESH is open, so other apps can use the
 Cap the rest of the time.
 Also included: wadamesh-cli for SSH and bots, and WADAMESH as a desktop app
 on the HDMI screen (wadamesh-gtk).
EOF
# Maintainer scripts: the store rejects rm of system paths and sudoers edits; keep them plain.
cat > "$PKG/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
  U="${SUDO_USER:-}"
  if [ -z "$U" ] || [ "$U" = root ]; then U=$(getent passwd 1000 | cut -d: -f1); fi
  [ -n "$U" ] && id "$U" >/dev/null 2>&1 || U=pi
  if id "$U" >/dev/null 2>&1; then
    G=$(id -gn "$U"); D=/var/lib/wadamesh-zero
    install -d -o "$U" -g "$G" "$D" "$D/hooks" "$D/logs" "$D/card" "$D/card/maps"
    [ -e "$D/hooks/on-message.example" ] ||
      install -m 755 -o "$U" -g "$G" /usr/share/wadamesh/hooks/on-message.example "$D/hooks/"
    # The desktop menu's Radio entry, in this user's home and as them (a package may not
    # write /usr/share/applications). Other users get it when they first open WADAMESH.
    H=$(getent passwd "$U" | cut -d: -f6)
    [ ! -d "$H" ] || runuser -u "$U" -- env -u XDG_DATA_HOME -u XDG_CONFIG_HOME HOME="$H" \
      /usr/bin/wadamesh-hdmi --menu || true
  fi
  if [ -d /run/systemd/system ]; then
    systemctl daemon-reload || true
    /usr/bin/wadamesh-zero-setup-radio --auto || true   # first setup, or out of date
    systemctl try-restart 'wadamesh-zero@*.service' || true
  fi
fi
exit 0
EOF
cat > "$PKG/DEBIAN/prerm" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = remove ] && [ -d /run/systemd/system ]; then
  systemctl stop 'wadamesh-zero@*.service' || true
  /usr/bin/wadamesh-radio down || true   # leave the Cap free for other apps
fi
exit 0
EOF
cat > "$PKG/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
if [ -d /run/systemd/system ]; then systemctl daemon-reload || true; fi
exit 0
EOF
chmod 755 "$PKG/DEBIAN/postinst" "$PKG/DEBIAN/prerm" "$PKG/DEBIAN/postrm"

DEB="$ZERO/out/wadamesh_${VER}_arm64.deb"
dpkg-deb --root-owner-group -Zxz -b "$PKG" "$DEB" >/dev/null
rm -rf "$PKG"
echo "-> $DEB"
