#!/bin/sh
# wadamesh for the M5Stack Cardputer Zero.
#   ./install.sh             WADAMESH owns the LCD from boot (M5 launcher paused while it runs)
#   ./install.sh --launcher  WADAMESH is an app in M5Stack's launcher; nothing starts at boot
#   add --hdmi-autostart     also open the HDMI desktop version by itself at login (experimental)
# Both: wadamesh-cli, the HDMI desktop app (wadamesh-gtk), the launcher icon and an example bot hook.
set -e
cd "$(dirname "$0")"
MODE=boot; AUTO=0
for a in "$@"; do
  case "$a" in --launcher) MODE=launcher ;; --hdmi-autostart) AUTO=1 ;; esac
done
DATA=/var/lib/wadamesh-zero
for f in wadamesh-zero wadamesh-zero-run wadamesh-gtk wadamesh-hdmi wadamesh-cli wadamesh-launch; do [ ! -f "$f" ] || sudo install -m 755 "$f" /usr/local/bin/ || true; done
sudo rm -f /usr/local/bin/wadamesh-desktop   # the SDL2 desktop app older versions had
# The desktop app's fonts (it looks in ../share/wadamesh/fonts from its own folder).
sudo mkdir -p /usr/local/share/wadamesh/fonts
sudo install -m 644 fonts/* /usr/local/share/wadamesh/fonts/
sudo install -m 644 wadamesh.png /usr/local/share/wadamesh/wadamesh.png   # the menu entry's icon
# The service runs as the user who installs it (the image's default is pi).
SVC=$(mktemp); sed "s/^User=pi$/User=$USER/" wadamesh-zero.service > "$SVC"
sudo install -m 644 "$SVC" /etc/systemd/system/wadamesh-zero.service; rm -f "$SVC"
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
dpkg -s libgtkmm-3.0-1t64 >/dev/null 2>&1 || sudo apt-get install -y libgtkmm-3.0-1t64
sudo systemctl daemon-reload
if [ "$MODE" = boot ]; then sudo systemctl enable wadamesh-zero; else sudo systemctl disable --now wadamesh-zero 2>/dev/null || true; sudo systemctl restart APPLaunch.service 2>/dev/null || true; fi
echo
echo "Installed ($MODE mode)."
echo "  LCD now:       sudo systemctl restart wadamesh-zero"
echo "  From SSH:      wadamesh-cli status | wadamesh-cli tail | wadamesh-cli send '#public' 'hi'"
echo "  Bot hook:      cp $DATA/hooks/on-message.example $DATA/hooks/on-message"
echo "  HDMI desktop:  WADAMESH in the desktop menu, or wadamesh-hdmi --start / --stop (experimental)"
echo "  Launcher mode: ./install.sh --launcher      Boot mode: ./install.sh"
echo "  Remove:        ./uninstall.sh  (--purge also deletes $DATA)"
