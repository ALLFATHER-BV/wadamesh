#!/bin/sh
# wadamesh for the M5Stack Cardputer Zero.
#   ./install.sh             WADAMESH is an app in M5Stack's launcher; nothing starts at boot
#   ./install.sh --boot      WADAMESH owns the LCD from boot (M5 launcher paused while it runs)
#   add --hdmi-autostart     also open the HDMI desktop version by itself at login
# Both: wadamesh-cli, the HDMI desktop app (wadamesh-gtk), the launcher icon and an example bot hook.
set -e
cd "$(dirname "$0")"
MODE=launcher; AUTO=0
for a in "$@"; do
  case "$a" in --boot) MODE=boot ;; --launcher) MODE=launcher ;; --hdmi-autostart) AUTO=1 ;; esac
done
DATA=/var/lib/wadamesh-zero
for f in wadamesh-zero wadamesh-zero-run wadamesh-gtk wadamesh-hdmi wadamesh-cli wadamesh-launch wadamesh-zero-setup-radio wadamesh-radio; do [ ! -f "$f" ] || sudo install -m 755 "$f" /usr/local/bin/ || true; done
sudo rm -f /usr/local/bin/wadamesh-desktop   # the SDL2 desktop app older versions had
# The desktop app's fonts (it looks in ../share/wadamesh/fonts from its own folder).
sudo mkdir -p /usr/local/share/wadamesh/fonts
sudo install -m 644 fonts/* /usr/local/share/wadamesh/fonts/
# WADAMESH starts the radio's companion when it opens and stops it when it closes; this lets
# the spi group do that without a password (and nothing else).
sudo install -D -m 644 50-wadamesh-radio.rules /etc/polkit-1/rules.d/50-wadamesh-radio.rules
id -nG | grep -qw spi || { sudo usermod -aG spi "$USER"; echo "Added $USER to the spi group (log in again for it to count)."; }
# The radio's companion (MeshCoreRPI), unless a package already put one there.
if ! dpkg -S /usr/lib/raspberrypimc/companion/program >/dev/null 2>&1; then
  sudo install -D -m 755 raspberrypimc-companion /usr/lib/raspberrypimc/companion/program
  sudo install -D -m 644 raspberrypimc-companion.service /usr/local/lib/systemd/system/raspberrypimc-companion.service
  sudo install -D -m 644 MeshCoreRPI-license.txt /usr/local/share/wadamesh/MeshCoreRPI-license.txt
fi
# The service runs as the user who installs it (the image's default is pi).
SVC=$(mktemp); sed "s/^User=pi$/User=$USER/" wadamesh-zero.service > "$SVC"
sudo install -m 644 "$SVC" /etc/systemd/system/wadamesh-zero.service; rm -f "$SVC"
sudo install -D -m 644 wadamesh.png /usr/local/share/wadamesh/wadamesh.png
sudo install -m 644 wadamesh.desktop /usr/share/applications/wadamesh.desktop
# The desktop's menu has no Radio submenu: this one adds it.
sudo install -D -m 644 wadamesh-radio.menu /etc/xdg/menus/applications-merged/wadamesh-radio.menu
sudo install -D -m 644 wadamesh-radio.directory /usr/share/desktop-directories/wadamesh-radio.directory
if [ "$AUTO" = 1 ]; then
  /usr/local/bin/wadamesh-hdmi --autostart on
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
dpkg -s libcurl4t64 >/dev/null 2>&1 || sudo apt-get install -y libcurl4t64 ca-certificates   # http/https
dpkg -s i2c-tools >/dev/null 2>&1 || sudo apt-get install -y i2c-tools   # powers the Cap
sudo systemctl daemon-reload
sudo /usr/local/bin/wadamesh-zero-setup-radio --auto || true   # first setup, or out of date
if [ "$MODE" = boot ]; then sudo systemctl enable wadamesh-zero; else sudo systemctl disable --now wadamesh-zero 2>/dev/null || true; sudo systemctl restart APPLaunch.service 2>/dev/null || true; fi
echo
echo "Installed ($MODE mode)."
[ "$MODE" = launcher ] || echo "  LCD now:       sudo systemctl restart wadamesh-zero"
echo "  From SSH:      wadamesh-cli status | wadamesh-cli tail | wadamesh-cli send '#public' 'hi'"
echo "  Bot hook:      cp $DATA/hooks/on-message.example $DATA/hooks/on-message"
echo "  HDMI desktop:  WADAMESH in the desktop menu, or wadamesh-hdmi --start / --stop / --autostart on|off"
echo "  Launcher mode: ./install.sh      Boot mode (starts at power-on): ./install.sh --boot"
echo "  Remove:        ./uninstall.sh  (--purge also deletes $DATA)"
