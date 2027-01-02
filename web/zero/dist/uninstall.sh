#!/bin/sh
# Removes what ./install.sh put on this Cardputer Zero (the tarball install).
#   ./uninstall.sh           remove WADAMESH; keep its data in /var/lib/wadamesh-zero
#   ./uninstall.sh --purge   also delete the data (contacts, channels, settings, hooks, logs)
# The .deb install is removed with apt instead: sudo apt remove wadamesh
set -e
PURGE=0
for a in "$@"; do
  case "$a" in --purge) PURGE=1 ;; *) echo "usage: ./uninstall.sh [--purge]" >&2; exit 2 ;; esac
done
DATA=/var/lib/wadamesh-zero
DEB=0; dpkg -s wadamesh >/dev/null 2>&1 && DEB=1

pkill -TERM -f /usr/local/bin/wadamesh-desktop 2>/dev/null || true
pkill -TERM -f /usr/local/bin/wadamesh-gtk 2>/dev/null || true
pkill -TERM -f /usr/local/bin/wadamesh-hdmi 2>/dev/null || true
if [ -f /etc/systemd/system/wadamesh-zero.service ]; then
  sudo systemctl disable --now wadamesh-zero 2>/dev/null || true
  sudo rm -f /etc/systemd/system/wadamesh-zero.service
  sudo systemctl daemon-reload
fi
pkill -TERM -f /usr/local/bin/wadamesh-zero 2>/dev/null || true
sleep 1
# the radio's companion runs only while WADAMESH is open: leave the Cap free
[ ! -x /usr/local/bin/wadamesh-radio ] || sudo /usr/local/bin/wadamesh-radio down || true
# the service pauses M5Stack's launcher while it runs; make sure it's running again
sudo pkill -CONT -f M5CardputerZero 2>/dev/null || true

for f in wadamesh-zero wadamesh-zero-run wadamesh-desktop wadamesh-gtk wadamesh-hdmi wadamesh-cli wadamesh-launch wadamesh-zero-setup-radio wadamesh-radio; do
  sudo rm -f "/usr/local/bin/$f"
done
sudo rm -f /etc/polkit-1/rules.d/50-wadamesh-radio.rules
sudo rm -f /usr/share/applications/wadamesh.desktop /etc/sudoers.d/wadamesh \
  /etc/xdg/menus/applications-merged/wadamesh-radio.menu /usr/share/desktop-directories/wadamesh-radio.directory
sudo rm -rf /usr/local/share/wadamesh
# The radio's companion, if it's the one install.sh put there and not a package's.
if ! dpkg -S /usr/lib/raspberrypimc/companion/program >/dev/null 2>&1; then
  sudo rm -f /usr/lib/raspberrypimc/companion/program /usr/local/lib/systemd/system/raspberrypimc-companion.service
  sudo systemctl daemon-reload
fi
rm -f "$HOME/.config/autostart/wadamesh.desktop"
# The launcher icon: the .deb owns the same files, so leave them if it's installed.
if [ "$DEB" = 0 ] && [ -d /usr/share/APPLaunch ]; then
  sudo rm -f /usr/share/APPLaunch/applications/wadamesh.desktop /usr/share/APPLaunch/share/images/wadamesh.png
  sudo systemctl try-restart APPLaunch.service 2>/dev/null || true
fi

if [ "$PURGE" = 1 ]; then
  sudo rm -rf "$DATA"
  [ "$DEB" = 1 ] || sudo rm -rf /var/lib/wadamesh-zero-setup-radio   # the radio setup's stamp
  echo "WADAMESH and its data are removed."
else
  echo "WADAMESH is removed. Its data is still in $DATA (./uninstall.sh --purge deletes it)."
fi
[ "$DEB" = 0 ] || echo "The wadamesh .deb is still installed: sudo apt remove wadamesh"
