#!/bin/sh
# wadamesh for the M5Stack Cardputer Zero.
#   ./install.sh             WADAMESH is an app in M5Stack's launcher; nothing starts at boot
#   ./install.sh --boot      WADAMESH owns the LCD from boot (M5 launcher paused while it runs)
#   add --hdmi-autostart     also open the HDMI desktop version by itself at login (experimental)
# Both: wadamesh-cli, the HDMI desktop mode, the launcher icon and an example bot hook.
set -e
cd "$(dirname "$0")"
MODE=launcher; AUTO=0
for a in "$@"; do
  case "$a" in --boot) MODE=boot ;; --launcher) MODE=launcher ;; --hdmi-autostart) AUTO=1 ;; esac
done
DATA=/var/lib/wadamesh-zero
for f in wadamesh-zero wadamesh-zero-run wadamesh-desktop wadamesh-hdmi wadamesh-cli wadamesh-launch wadamesh-zero-setup-radio wadamesh-radio; do [ ! -f "$f" ] || sudo install -m 755 "$f" /usr/local/bin/ || true; done
# WADAMESH starts the radio's companion when it opens and stops it when it closes; this lets
# the spi group do that without a password (and nothing else).
sudo install -D -m 644 50-wadamesh-radio.rules /etc/polkit-1/rules.d/50-wadamesh-radio.rules
id -nG | grep -qw spi || { sudo usermod -aG spi "$USER"; echo "Added $USER to the spi group (log in again for it to count)."; }
# The service runs as the user who installs it (the image's default is pi).
SVC=$(mktemp); sed "s/^User=pi$/User=$USER/" wadamesh-zero.service > "$SVC"
sudo install -m 644 "$SVC" /etc/systemd/system/wadamesh-zero.service; rm -f "$SVC"
sudo install -D -m 644 wadamesh-desktop.png /usr/local/share/wadamesh/wadamesh.png
sudo install -m 644 wadamesh.desktop /usr/share/applications/wadamesh.desktop
if [ "$AUTO" = 1 ]; then
  mkdir -p "$HOME/.config/autostart"
  install -m 644 wadamesh-autostart.desktop "$HOME/.config/autostart/wadamesh.desktop"
else
  rm -f "$HOME/.config/autostart/wadamesh.desktop"   # opened from the desktop menu instead
fi
# HDMI desktop mode and the launcher icon pause the LCD version through a file in
# /run/wadamesh-zero, as your user; the sudo rule older versions added is not needed.
sudo rm -f /etc/sudoers.d/wadamesh
sudo mkdir -p "$DATA/hooks" "$DATA/logs"
sudo install -m 755 hooks/on-message.example "$DATA/hooks/on-message.example"
sudo chown -R "$USER:$(id -gn)" "$DATA"
if [ -d /usr/share/APPLaunch ]; then
  sudo mkdir -p /usr/share/APPLaunch/applications /usr/share/APPLaunch/share/images
  sudo install -m 644 wadamesh-applaunch.desktop /usr/share/APPLaunch/applications/wadamesh.desktop
  sudo install -m 644 wadamesh-icon.png /usr/share/APPLaunch/share/images/wadamesh.png
fi
dpkg -s libsdl2-2.0-0 >/dev/null 2>&1 || sudo apt-get install -y libsdl2-2.0-0
sudo systemctl daemon-reload
sudo /usr/local/bin/wadamesh-zero-setup-radio --auto || true   # MeshCoreRPI not set up yet, or out of date
if [ "$MODE" = boot ]; then sudo systemctl enable wadamesh-zero; else sudo systemctl disable --now wadamesh-zero 2>/dev/null || true; sudo systemctl restart APPLaunch.service 2>/dev/null || true; fi
echo
echo "Installed ($MODE mode)."
[ "$MODE" = launcher ] || echo "  LCD now:       sudo systemctl restart wadamesh-zero"
systemctl cat raspberrypimc-companion.service >/dev/null 2>&1 ||
  echo "  Radio:         install MeshCoreRPI's companion, then: wadamesh-zero-setup-radio"
echo "  From SSH:      wadamesh-cli status | wadamesh-cli tail | wadamesh-cli send '#public' 'hi'"
echo "  Bot hook:      cp $DATA/hooks/on-message.example $DATA/hooks/on-message"
echo "  HDMI desktop:  WADAMESH in the desktop menu, or wadamesh-hdmi --start / --stop (experimental)"
echo "  Launcher mode: ./install.sh      Boot mode (starts at power-on): ./install.sh --boot"
echo "  Remove:        ./uninstall.sh  (--purge also deletes $DATA)"
