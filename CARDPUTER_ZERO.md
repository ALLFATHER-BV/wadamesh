<p align="center">
  <img src="web/zero/docs/img/device-phosphor.png" alt="WADAMESH on the M5Stack Cardputer Zero, Phosphor theme" width="560">
</p>

<h1 align="center">WADAMESH for the M5Stack Cardputer Zero</h1>

<p align="center">
  <b>The whole mesh on a pocket Linux computer.</b><br>
  MeshCore chat, channels, contacts, map, GPS and a city locator on the Cardputer Zero's own<br>
  1.9" screen and 46-key keyboard. Plug in HDMI and it becomes a desktop app.
</p>

<p align="center">
  <img alt="Status" src="https://img.shields.io/badge/status-experimental-orange">
  <img alt="Device" src="https://img.shields.io/badge/device-M5Stack%20Cardputer%20Zero-lightgrey">
  <img alt="Radio" src="https://img.shields.io/badge/radio-Cap%20LoRa--1262%20(SX1262)-blue">
  <img alt="Base" src="https://img.shields.io/badge/WADAMESH-beta__106-39ff6a">
  <img alt="License" src="https://img.shields.io/badge/license-GPL--3.0-informational">
</p>

---

The M5Stack Cardputer Zero is a Raspberry Pi CM0 in a Cardputer body: a quad-core Linux
computer with a keyboard, a battery, Wi-Fi, Bluetooth, Ethernet, HDMI and a hardware bus on
top for **Caps**. Put the **Cap LoRa-1262** (SX1262 + GPS) on it and it's a MeshCore node.
This port makes it a WADAMESH node: the same UI that runs on the T-Deck, the T-Lora Pager
and the Tanmatsu, built from the same source, running as a native Linux program.

It is a new kind of WADAMESH board. Every other board is an ESP32 or ESP32-P4 running the
firmware; here WADAMESH is the **screen, keyboard and brain**, and the radio is a MeshCore
companion running on the same Pi. Because it's Linux underneath, you also get a shell, SSH,
scripting, bots and loggers that a microcontroller can't offer.

> Ported to the Cardputer Zero from California, with a nod to the Sacramento Valley
> MeshCore crew. The valley is listening.

## Status

**Experimental, community port.** Tested on a Cardputer Zero with the Cap LoRa-1262 and
MeshCoreRPI: the LCD and keyboard (all keys and the 2D arrows), sending and receiving on a
live mesh, the battery gauge, the GPS fix, the city locator with the full California file,
the boot log, HUD, themes, the key help and sound through PipeWire. **Waiting for
confirmation on hardware:** the
shell on the LCD, the launcher icon and the new desktop app (GTK). If you
try one of them, please report how it went.

## Contents

- [Status](#status)
- [What it looks like](#what-it-looks-like)
- [Features](#features)
- [What you need](#what-you-need)
- [Install](#install)
- [Using it: keys](#using-it-keys)
- [The system HUD](#the-system-hud)
- [A shell on the LCD](#a-shell-on-the-lcd)
- [HDMI desktop mode](#hdmi-desktop-mode)
- [wadamesh-cli: the mesh from SSH](#wadamesh-cli-the-mesh-from-ssh)
- [Bots: the on-message hook](#bots-the-on-message-hook)
- [GPS, the city locator and the loggers](#gps-the-city-locator-and-the-loggers)
- [Themes](#themes)
- [Sound, battery and the rest of the hardware](#sound-battery-and-the-rest-of-the-hardware)
- [The card folder](#the-card-folder)
- [Boot mode or launcher mode](#boot-mode-or-launcher-mode)
- [The phone app link](#the-phone-app-link)
- [Files and settings](#files-and-settings)
- [Troubleshooting](#troubleshooting)
- [How it works](#how-it-works)
- [Building from source](#building-from-source)
- [What's not here yet](#whats-not-here-yet)
- [Credits](#credits)

---

## What it looks like

| | |
|:---:|:---:|
| <img src="web/zero/docs/img/boot-log.png" width="320"><br>**Boot log**: real probes, then the UI | <img src="web/zero/docs/img/home-regular.png" width="320"><br>**Home**: clock, battery, unread, radio, GPS, signal |
| <img src="web/zero/docs/img/chats-phosphor.png" width="320"><br>**Chats** (Phosphor theme) | <img src="web/zero/docs/img/chat-regular.png" width="320"><br>**A conversation**: hops, delivery, repeats heard |
| <img src="web/zero/docs/img/hud.png" width="320"><br>**System HUD** (key `1`) | <img src="web/zero/docs/img/key-help.png" width="320"><br>**Key help** (`fn` + `H`) |
| <img src="web/zero/docs/img/gps-settings.png" width="320"><br>**GPS** from the Cap, and City on Home | <img src="web/zero/docs/img/home-city.png" width="320"><br>**City locator**: the city you're in, on Home |

All screenshots are the real 320x170 LCD output, shown at 2x.

## Features

**On the device**

- The full WADAMESH UI: chats and channels with delivery receipts and hop counts, contacts
  and repeaters, the map, the Store with Lua apps, settings, 15 languages.
- The **Web** app, the T-Deck's text browser, over http and https, and Lua apps that use
  https. Certificates are checked against the system's CA store (`ca-certificates`).
- **Update check**: at start and every 6 hours WADAMESH asks the CardputerZero app store for
  its newest `wadamesh` and compares it with the installed package (Debian version order).
  When the store has a newer one, Settings and the drawer's Settings tile get the update
  badge and Settings > Device says which version to get; you update it in the store.
  WADAMESH never installs anything itself.
- The Cardputer Zero's own keyboard, mapped the way M5Stack's
  [key guide](https://cardputer.cc/#/documents/cp0-keys) asks: `F` `X` `Z` `C` are the arrows
  outside a text field, and the **4 5 6 7 8** keys under the screen pick the tabs above them.
- **USB and Bluetooth keyboards** too, alongside the built-in one: plug one into the USB-A
  port or pair it in Linux, even while WADAMESH runs. They type as on a PC: the arrow keys
  move, `Esc` goes back, `Enter` selects, `Home` goes Home, `Ctrl` + `Q` quits.
- 2D navigation: the arrows move to whatever is really above, below, left or right, like
  the T-Deck's trackball (the Pager's knob only goes forwards and backwards).
- A terminal **boot log** with real probe results: LCD, keyboard, battery, network, city
  file, GPS, Wi-Fi and Bluetooth, USB devices, the mesh link, your radio settings.
- A **system HUD**: IP, SSID, mesh link, radio, battery, GPS fix and satellites, Wi-Fi and
  Bluetooth, sensors and USB devices, CPU temperature, load, uptime, memory, disk, logger state.
  Refreshes every second.
- A **Linux shell** on the LCD, one key away. The mesh keeps running behind it.
- **Four looks**: Regular, Neon, Pastel and **Phosphor**, a green-on-black terminal theme with
  CRT scanlines. Phosphor is only on the Cardputer Zero.
- **Screenshots** (`fn` + `J`) as PNGs, ready for a bug report or a post.
- **Sound**: message, channel and advert tones on the speaker.
- **System settings**: the brightness, screen timeout and volume set in the launcher's Settings
  app. WADAMESH shows them and follows them; it doesn't keep its own.
- **Real battery** from the BQ27220 fuel gauge: percentage, current, charging.
- **GPS** from gpsd or the Cap LoRa-1262: position, speed, satellites, feeding the map and
  the city locator.
- **The system's hardware as it is**: the Wi-Fi and Bluetooth pages, the Control Center and
  Settings > Device > Hardware show what Linux is doing (network, signal, connected Bluetooth
  devices, USB attachments, sensors), live.
- **City locator**: "Now in Sacramento" and the city name on Home, offline, from US Census
  boundaries.
- **GPX track logging** and **Wi-Fi logging** in WiGLE's CSV format, both off until you turn
  them on.
- **A folder is the SD card**: `/var/lib/wadamesh-zero/card`. The Files app, **offline maps**
  (PMTiles and tile folders) and Lua apps' `sd.list` / `sd.read` use it as they use the card
  on the ESP32 boards. See [The card folder](#the-card-folder).
- The device calls itself **M5Stack Cardputer Zero** everywhere (Settings > Device, reports).
  There may also be something hidden in it.

**Off the device**

- **HDMI desktop mode** (experimental): plug in a monitor or TV, use a mouse and any USB or Bluetooth
  keyboard, and WADAMESH opens from the desktop menu as a desktop app, with your theme and
  settings, and the Zero's battery, GPS, sounds and city locator. It works in a remote
  desktop (VNC) too.
- **wadamesh-cli** over SSH: status, contacts, channels, send to a channel or a person,
  advert, screenshot, and `tail` to watch the mesh live.
- **Bots**: a script runs for every incoming message, and what it prints as `reply ...` goes
  back to the same chat. Rate limited so a bot can't flood the mesh.
- An icon in **M5Stack's launcher**, if you'd rather start it from there.

## What you need

| | |
|---|---|
| **M5Stack Cardputer Zero** | Raspberry Pi OS (Debian 13 "trixie") as shipped, 64-bit |
| **Cap LoRa-1262** | SX1262 radio + GPS on the top EXT bus |
| **MeshCoreRPI** | [engperini/MeshCoreRPI](https://github.com/engperini/MeshCoreRPI), the MeshCore companion that drives the Cap's radio, set up with its TCP server on port 5000 |
| A computer | To copy files over (`scp`) or to build from source |

WADAMESH talks to the radio through MeshCoreRPI's companion protocol, exactly like the
MeshCore phone app does. The `.deb` recommends MeshCoreRPI's package
(`raspberrypimc-native-companion`), but it isn't in any apt repository yet, so build it
once on a Linux arm64 machine (or an arm64 container) and copy it over:

```sh
git clone https://github.com/engperini/MeshCoreRPI && cd MeshCoreRPI
bash RaspberryPiMC/build_deb.sh companion     # -> RaspberryPiMC/dist/raspberrypimc-native-companion_*_arm64.deb
```

On the Zero, install it; WADAMESH sets it up for the Cap by itself:

```sh
sudo apt install ./raspberrypimc-native-companion_*_arm64.deb
```

That happens through `wadamesh-zero-setup-radio --auto`, which installing or upgrading
WADAMESH runs, the .deb runs again whenever the companion or i2c-tools is installed or
upgraded (a dpkg trigger), and boot mode runs before each start. It does the setup when
the companion isn't set up yet (no `companion.env`, or the untouched example the companion
package puts there), and redoes it when the setup is out of date: a newer WADAMESH changed
it, the companion build changed, or i2c-tools arrived. Otherwise it returns at once. It
never overwrites a `companion.env` that isn't its own or that you've edited since; it says
so instead. Run `wadamesh-zero-setup-radio` (no option) to set it up by hand at any time.

`wadamesh-zero-setup-radio` writes
`/etc/raspberrypimc/companion.env` with the Cap's pins (an existing one is kept as
`companion.env.bak.*`), adds a drop-in that powers the Cap before the companion starts,
starts the companion to check the radio, and stops it again if WADAMESH isn't open. Run
it again any time; it's safe. Frequency, bandwidth and the rest are set in WADAMESH
(Settings > Radio) and saved by the companion. The env file deliberately leaves them out,
because values there would override the saved ones at every start.

**The radio is shared with other apps.** The companion holds the Cap while it runs, so it
isn't started at boot: every WADAMESH (the launcher icon, boot mode, the HDMI desktop app)
starts it when it opens and stops it when the last one closes, leaving the Cap free for
other apps such as camillia-mt. `wadamesh-radio up | down | status` does the same by
hand (and `wadamesh-radio phone on [PORT] | off | status`, [the phone app
link](#the-phone-app-link)). A polkit rule (`50-wadamesh-radio.rules`) lets users in the `spi` group start and
stop the companion without a password; the tarball installer adds you to that group.
While WADAMESH is closed, no mesh messages are received.

The companion drives the radio's RESET, BUSY and IRQ lines through `/sys/class/gpio` and
never releases them. The setup's drop-in does it when the companion stops
(`wadamesh-radio release-pins`), so another app can claim them; lines some other program
still has open are left alone. It also keeps the companion from starting while another app
holds those lines (`wadamesh-radio pins-free`), so opening WADAMESH then doesn't reset the
radio under that app; WADAMESH has no radio until the other app closes.

> **Cap power and pins, the short version.** The Cap's SX1262 uses SPI0 CE1 for chip select,
> RESET on GPIO26, BUSY on GPIO22, IRQ on GPIO23 and DIO2 for the RF switch, with no
> TXEN/RXEN. The Cap is powered by a PI4IOE5V6408 at I²C1 0x43 (P0 high) and needs the 5 V
> EXT rail on (`/sys/class/leds/ext_5v_out/brightness`). The Cap's TCXO runs at 3.0 V;
> MeshCoreRPI builds without the `RPI_TCXO_MV` setting use 1.8 V and the radio stays
> deaf (the setup script warns about this).
> The preinstalled `meshzero.service` (its own meshtasticd) grabs GPIO 22/23/26 too, and
> the radio then receives but never transmits. It stops while the companion runs and, if
> it's enabled, starts again when WADAMESH closes. Older WADAMESH versions disabled it; to
> have it back: `sudo systemctl enable meshzero`.

## Install

There are two ways, with the same programs: the **`.deb` package** (recommended, from the
CardputerZero app store or a release) or the **`wadamesh-zero.tar.gz`** archive with its
installer. Both come from a release or from your own build (`web/zero/build.sh`, see
[Building from source](#building-from-source)). Use one or the other, not both.

### The .deb package

From the **CardputerZero app store** on the device, or a release's
`wadamesh_<N>_arm64.deb` copied to the Zero:

```sh
sudo apt install ./wadamesh_109_arm64.deb
```

It installs in **launcher mode**: a **WADAMESH** icon in M5Stack's launcher, nothing at
boot. For boot mode, one command (your user name goes after the `@`):

```sh
sudo systemctl enable --now wadamesh-zero@$USER    # boot mode on
sudo systemctl disable --now wadamesh-zero@$USER   # and off again
```

The programs go in `/usr/bin`, the boot service is `wadamesh-zero@.service`, and your
data folder `/var/lib/wadamesh-zero` is made for you. The HDMI desktop menu entry appears
the first time WADAMESH starts; `wadamesh-hdmi --autostart on` opens it at every login.
Updating is installing the newer package (or updating it in the store; WADAMESH tells you
when the store has one). `sudo apt remove
wadamesh` removes it and keeps your data.

Coming from the tarball? Remove that install first, from its folder: `./uninstall.sh`
(your data stays), then install the package.

### The tarball

On your computer:

```sh
scp wadamesh-zero.tar.gz pi@<zero-ip>:~
```

On the Cardputer Zero (over SSH):

```sh
tar xzf wadamesh-zero.tar.gz
cd wadamesh-zero
./install.sh                      # launcher mode: a WADAMESH icon in M5Stack's launcher
# or: ./install.sh --boot         # boot mode: WADAMESH owns the LCD from power-on
```

Nothing starts at boot unless you choose `--boot`.

The installer puts the programs in `/usr/local/bin`, the service in systemd, the desktop
menu entry for HDMI (and, with `--hdmi-autostart`, opening it at login), the launcher icon, and an example bot in
`/var/lib/wadamesh-zero/hooks`. If the desktop app's libraries (GTK) are missing, it
installs them.
No sudo rule is needed: HDMI desktop mode and the launcher icon hand the radio link over
by leaving a pause file in `/run/wadamesh-zero`, which the service watches (the rule older
versions added in `/etc/sudoers.d/wadamesh` is removed). The file names the process that left
it, so if that process is killed outright the LCD version still comes back.

Updating is the same steps with the new tarball. Your chats, settings and logs live in
`/var/lib/wadamesh-zero` and are kept. `./uninstall.sh` removes it again (`--purge` also
deletes the data).

## Using it: keys

<p align="center"><img src="web/zero/docs/img/key-help.png" width="480" alt="Key help"></p>

Press **`fn` + `H`** on the device for this card. Any key closes it.

| Keys | What they do |
|---|---|
| `F` `X` | up / down |
| `Z` `C` | left / right |
| `OK` (Enter) | select; in a message field, send |
| `ESC` | back. **Hold** it to go Home; keep holding for 3 s to quit (a countdown shows, let go to cancel) |
| `4` `5` `6` `7` `8` | the tabs under the screen: Messages, Contacts, Home, Map, Settings |
| `1` | system HUD |
| `2` | Linux shell |
| `fn` + `F` `X` `Z` `C` | the arrows while typing (left/right move the cursor) |
| `fn` + `L` / `M` | page up / page down |
| `fn` + `K` | Home |
| `fn` + `U` / `I` | show the screen brightness (set it in the launcher's Settings) |
| `fn` + `J` | screenshot (PNG in `/var/lib/wadamesh-zero`) |
| `fn` + `H` | key help |
| `Ctrl` + `Q` | quit (the M5 launcher comes back), the same as holding `ESC` for 3 s |

In a text field, on the PIN screen and in Lua apps that read the keyboard, every key types
what's printed on it: `F` is an F, `1` is a 1. Outside them, the shortcuts above apply.
`sym` gives the blue symbols and `shift` capitals; a single tap on a modifier holds it for
one key, a double tap locks it, as on the stock firmware.

## The system HUD

<p align="center"><img src="web/zero/docs/img/hud.png" width="480" alt="System HUD"></p>

Press **`1`**. The HUD covers the UI with everything you'd otherwise SSH in to check:

| Row | Shows |
|---|---|
| `net` | interface, IP address and Wi-Fi network |
| `mesh` | the companion link and your node |
| `radio` | frequency, spreading factor, bandwidth, TX power |
| `batt` | charge, voltage, current, charging |
| `gps` | position and satellites, "searching sky", or where it reads from (gpsd, the port) |
| `rf` | Wi-Fi (signal when connected) and Bluetooth: on, off or connected devices |
| `hw` | sensor readings and the number of USB devices |
| `cpu` | temperature, load, uptime |
| `mem` | memory in use and free disk |
| `logs` | the GPX and Wi-Fi loggers, recording or off |

Inside the HUD: **`G`** starts or stops the GPX track log, **`W`** the Wi-Fi log, **`S`**
opens the shell. Any other key closes it.

## A shell on the LCD

Press **`2`**. WADAMESH hands the screen and keyboard to a login shell on a free virtual
terminal. The mesh keeps running: messages still arrive, bots still answer. Type `exit`
to come back, or hold `ESC` for two seconds.

The shell runs as `pi`, without the extra permissions the WADAMESH service has. It needs
the kernel's text console on the LCD; if that's switched off, the HUD tells you so instead
of leaving you at a blank screen. At 320x170 the console is about 40 columns by 10 rows:
fine for `htop`, `ping`, `nmcli` and `journalctl -f`, less so for a text editor.

## HDMI desktop mode

<p align="center"><img src="web/zero/docs/img/themes.png" width="640" alt="The four looks"></p>

> **Experimental.** The desktop app is new
> ([#980](https://github.com/ALLFATHER-BV/wadamesh/issues/980)) and waiting for reports
> from hardware. It replaces the first, SDL2 version, which is gone. Reports and fixes are
> welcome.

Plug a monitor or TV into the HDMI port and log in to the desktop. Open **WADAMESH** from
the desktop menu (the Raspberry icon, top left, under **Internet**). It opens as a desktop
app with WADAMESH's own look (your theme, its fonts and icons), in a window you can resize,
maximize or make full screen (`F11`). It starts at 1024x640, or 1280x800 on a screen 1000
pixels or more tall, where everything is a quarter bigger. It has:

- **Chats, Contacts, Home, Map and Settings** along the bottom: `Ctrl` + `1` to `5`
  (`Ctrl` + `,` is Settings), `Esc` goes back, `Ctrl` + `Q` closes it,
- the mouse and any USB keyboard, or a Bluetooth keyboard and mouse through a dongle on the
  USB-A port,
- the app drawer: click **Home** again while on Home (as on the device). It has Signal,
  Discover and the Store as desktop pages, and **Web** and your installed Lua apps, which
  run in the window as on the device (mouse, wheel and keyboard). `Esc` or the back arrow goes back to
  the drawer. Right-click a tile to hide it or remove the app,
- the same radio, chats and settings as the LCD version (same data folder). A theme or a
  display setting changed here applies at once, and the LCD version has it the next time it
  opens,
- a desktop notification for a new message while the window is in the background,
- the Zero's own hardware, as the LCD version has it: the battery (on the status bar and on
  Home), the GPS (gpsd or the Cap's receiver, Settings > GPS), the message sounds on the
  Zero's speaker at the system's volume, and **City on Home** with `cities.bin` in the data
  folder. The screen lock is the desktop's own.
- **Settings > Wi-Fi** and **Settings > Bluetooth**, which change the system's own settings
  (NetworkManager and BlueZ, through `nmcli` and `bluetoothctl`; they show only when those
  are installed). Wi-Fi: turn it on or off, what it's connected to (signal, address), the
  saved networks (connect, disconnect, Auto-Join, forget) and the others in range (join, with
  a password for a locked one), a hidden network, and scan again. Bluetooth: turn it on or
  off, the paired devices (connect, disconnect, forget), and **Scan** to find others and pair
  them. Pairing shows the code to type on a keyboard, or asks you to confirm or enter one. A
  keyboard paired here works in the LCD version too. What NetworkManager or BlueZ says when
  something fails is shown as it is: changing the network needs the desktop's logged-in user
  (an SSH session may not be allowed).

It's an ordinary desktop program, so it also works in a remote desktop (VNC) on the Zero:
open it from that desktop's menu. WADAMESH also has its own web link for running it in a
browser.

### One WADAMESH at a time

The LCD version and the desktop app share one radio link and one settings folder, so one of
them runs at a time:

- The **boot service's** copy on the LCD steps aside while the desktop app is open, and
  comes back when it closes.
- If WADAMESH is open on the LCD **from the launcher icon** (or was started by hand), the
  desktop app says "WADAMESH is open on the Cardputer's screen" and doesn't open: close it
  there first (`Ctrl` + `Q`). The other way round, the launcher icon says "WADAMESH is open
  on the desktop" for a few seconds and goes back to the launcher.
- Opening it again on the **same desktop** brings the open window to the front.
- If it's open on **another desktop** (on the HDMI screen while you're in a remote desktop,
  or the other way round), it offers to close it there and open it here (**Open Here**).
  The other copy saves before it closes.

`wadamesh-hdmi --status` says which one is open, and where.

### Commands

| What | Command |
| --- | --- |
| Open it (from the TV desktop) | the **WADAMESH** entry in the desktop menu |
| Open it over SSH, stays open after you log out | `wadamesh-hdmi --start` |
| Open it in the foreground (closes with the terminal) | `wadamesh-hdmi` |
| Close it, LCD version comes back | `wadamesh-hdmi --stop` (or close the window) |
| Is it open, and where | `wadamesh-hdmi --status` |
| Its log (`.old` beside it: the one before) | `cat /run/user/$(id -u)/wadamesh-hdmi.log` |
| Open it maximized | `WADA_FULLSCREEN=1 wadamesh-hdmi --start` |
| Everything bigger or smaller | `WADA_GTK_ZOOM=1.5 wadamesh-hdmi --start` |
| Open by itself at login (experimental) | `wadamesh-hdmi --autostart on` (tarball: `./install.sh --hdmi-autostart`) |
| Stop opening at login | `wadamesh-hdmi --autostart off` |

### How it works, and the rough edges

- **It draws on the CPU.** The screens are drawn with Cairo and the app never uses the GPU
  (`GDK_GL=disable`): the Pi's Mesa crashed (`dri2_query_image`) when the earlier SDL2 app
  showed frames through it under Wayland. On the HDMI desktop it's a Wayland app; on an X
  desktop, as over VNC, an X11 one.
- **A big window needs graphics memory.** The Zero sets aside 64 MB of memory for graphics
  (`dtoverlay=vc4-kms-v3d,cma-64` in `/boot/firmware/config.txt`), and a 1080p desktop
  already uses most of it. The desktop needs some of it to show any window, more the bigger
  the window; one that can't get its share runs but never shows (`sudo dmesg` says
  `Failed to allocate from GEM DMA helper`). The earlier SDL2 app ran into this above 800x480.
  How big the GTK window can get on `cma-64` hasn't been measured yet: if it doesn't show,
  open it smaller (`WADA_GTK_ZOOM=0.75 wadamesh-hdmi --start` is 768x480, everything a
  quarter smaller), or change `cma-64` to `cma-128` and reboot. That leaves the 512 MB Zero
  short of everyday memory, so change it back when you're done. A remote desktop doesn't
  use this memory.
- **Opening at login is unreliable.** With `--hdmi-autostart` it waits for the desktop to
  finish starting, but on our Zero the earlier SDL2 app still sometimes ran without showing up
  when opened that early. Opening it from the menu, or with `--start`, is the reliable way.
- **Memory is tight with the desktop running.** The Zero has about 350 MB for programs, and
  the desktop takes a good share; the app itself about 45 MB. If the Pi warns about memory,
  the background updater `packagekitd` is often the biggest user:
  `sudo systemctl mask --now packagekit` stops it (`sudo systemctl unmask packagekit` undoes
  it; `apt` keeps working). Turning off the wallpaper and desktop icons (right-click the
  desktop, **Desktop Preferences**) helps a little.
- **The first version is gone.** The SDL2 app (`wadamesh-desktop`) is no longer built or
  shipped: installing this version removes it (the `.deb` by itself, the tarball's
  `install.sh` deletes the old copy).

### If it doesn't show up

1. `wadamesh-hdmi --status`. If it says "open on the desktop", it's running but not on
   screen; it also names the display it's on.
2. `tail /run/user/$(id -u)/wadamesh-hdmi.log`. `[gtk] link up: ...` means it's running and
   talking to the radio; `[gtk] not opening: ...` says why it didn't open.
3. `sudo dmesg | grep "Failed to allocate"`. Any lines mean graphics memory ran out: make
   the window smaller or raise `cma` as above.
4. `wadamesh-hdmi --stop`, wait a few seconds, then `wadamesh-hdmi --start`.
5. Still nothing: open an issue with the log and the `dmesg` lines.

## wadamesh-cli: the mesh from SSH

```sh
$ wadamesh-cli status
node     BLUFFS CARDPUTER ZERO PI
link     up: BLUFFS CARDPUTER ZERO PI via Wi-Fi
radio    909.875 MHz  BW 62.5  SF9  CR5  22 dBm
contacts 29
battery  100%  4.18 V  +120 mA  charging
gps      38.58160, -121.4944  11 sats
net      wlan0 10.0.0.69 home-wifi
system   CardputerZero  up 3h02m11s  load 0.31  48 C  mem 214/352 MB
gps src  /dev/serial0
wi-fi    home-wifi (-45 dBm)
bluetooth On
usb      USB 10/100 LAN
motion   bmi270, bmm150
sensors  none found

$ wadamesh-cli send "#public" "hello from the Cardputer Zero"
sent

$ wadamesh-cli send @alice "on my way"
sent to Alice

$ wadamesh-cli tail
# tailing incoming messages (Ctrl+C to stop)
ch  Public  Lars: anyone hearing the ridge repeater today?
dm  Alice: see you at 8
```

| Command | |
|---|---|
| `status` | node, link, radio, battery, GPS, network, system, and the hardware (Wi-Fi, Bluetooth, USB, sensors) |
| `contacts` | every contact with its type (chat, repeater, room, sensor) |
| `channels` | channel slots and names |
| `send #channel text` | post to a channel (`#public` matches `Public`) |
| `send @name text` | a direct message (a unique name prefix is enough) |
| `advert` | send a flood advert |
| `tail` | stream incoming DMs, channel and room posts |
| `shot` | take a screenshot, prints its path |
| `hud` | open the HUD on the device |

Messages you send from the CLI show up in the chat on the device, exactly as if you'd typed
them there. `echo status | wadamesh-cli -` reads commands from stdin. The socket is
`/var/lib/wadamesh-zero/wadamesh.sock`, a plain line protocol, so any language can use it:
`socat - UNIX-CONNECT:/var/lib/wadamesh-zero/wadamesh.sock` works too.

## Bots: the on-message hook

If `/var/lib/wadamesh-zero/hooks/on-message` exists and is executable, WADAMESH runs it for
every incoming direct message, channel post and room post, with:

| Variable | |
|---|---|
| `WADA_KIND` | `dm`, `channel` or `room` |
| `WADA_FROM` | who sent it |
| `WADA_CHANNEL` | the channel or room name |
| `WADA_TEXT` | the message |
| `WADA_HOPS`, `WADA_SNR`, `WADA_RSSI` | how it got here |
| `WADA_NODE` | your node's name |
| `WADA_DATA_DIR` | `/var/lib/wadamesh-zero` |

Every line it prints as **`reply <text>`** is sent back to the same chat. The example that
comes with it:

```sh
cp /var/lib/wadamesh-zero/hooks/on-message.example /var/lib/wadamesh-zero/hooks/on-message
```

logs every message to `messages.log` and answers direct messages:

| You send | It answers |
|---|---|
| `!ping` | `pong (2 hops, snr 7.25)` |
| `!uptime` | `up 3 hours, 2 minutes` |
| `!batt` | `battery 87%` |
| `!temp` | `cpu 48C` |
| `!help` | the list |

It's a shell script; a Python or Node bot works the same way. **Be a good neighbour on the
mesh**: replies are capped at 140 characters, one per chat every 10 seconds and six a minute,
and rooms never get automatic replies. A hook gets 10 seconds to finish. Hooks run as `pi`
without the service's extra permissions.

## GPS, the city locator and the loggers

<p align="center">
  <img src="web/zero/docs/img/gps-settings.png" width="400" alt="GPS settings">
  <img src="web/zero/docs/img/home-city.png" width="400" alt="City on Home">
</p>

**GPS.** WADAMESH uses the system's GPS. When **gpsd** is running and has a receiver (a USB
GPS it picked up, or a port you listed in its `DEVICES`), WADAMESH reads the fix from gpsd,
so other programs can share it. Otherwise it reads the Cap LoRa-1262's GPS straight from the
EXT UART (`/dev/serial0`), working out the speed (115200, 9600 or 38400) by itself. The
Zero's stock gpsd has no receiver (`DEVICES=""`), so out of the box that's the Cap's port.

**Settings > GPS** is the switch: off closes the port and the gpsd connection, so another
program can have them. The first fix outdoors takes a few minutes from cold; after that it's
quick. If another program already reads the port (a MeshCore build using the GPS), WADAMESH
leaves it alone and says so in the HUD and the log. Settings > Device > Hardware shows where
the GPS comes from.

**City locator.** "Now in Sacramento", and the city's name in Home's corner instead of your
node name, from US Census place boundaries, entirely offline. Nothing is sent. To set it up:

1. Download your state's file from the
   [city files release](https://github.com/Languskhan/wadamesh/releases/tag/city-locator-v1)
   (`cities-california.bin`, `cities-texas.bin`, ...) or build one with
   `make_cities.py` (in the tarball; see [CITY_LOCATOR.md](CITY_LOCATOR.md)).
2. Put it on the Zero as `/var/lib/wadamesh-zero/cities.bin`:
   ```sh
   wget -O /tmp/cities.bin https://github.com/Languskhan/wadamesh/releases/download/city-locator-v1/cities-california.bin
   sudo install -o pi -g pi -m 644 /tmp/cities.bin /var/lib/wadamesh-zero/cities.bin
   ```
3. Turn on **GPS** and **City on Home** in Settings > GPS.

On the ESP32 boards the file lives on the SD card; the Cardputer Zero has room for a whole
state (2 MB) in memory and reads it from the data folder.

**GPX track.** In the HUD, `G`. A point every 10 metres moved, with time and altitude, into
`/var/lib/wadamesh-zero/logs/track-<date>.gpx`. Open it in any map app.

**Wi-Fi log.** In the HUD, `W`. Every 30 seconds with a fix, NetworkManager's scan list is
written with your position to `logs/wifi-<date>.wiglecsv`, in WiGLE's format and ready to
upload to [wigle.net](https://wigle.net). It's a normal scan: no monitor mode, nothing is
sent. Mind your local laws and the people around you.

## Themes

<p align="center"><img src="web/zero/docs/img/themes.png" width="720" alt="Regular, Neon, Pastel and Phosphor"></p>

**Settings > Theme**, turn on **MORE COLORS!**, then pick a style:

| Style | |
|---|---|
| **Regular** | WADAMESH's own colours, a colour per section |
| **Neon** | the accent at full brightness, magenta beside it |
| **Pastel** | soft and light |
| **Phosphor** | *Cardputer Zero only.* A green CRT terminal: green text on black, amber for the radio, and real scanlines drawn over the LCD |

A new look asks to **respawn**: WADAMESH restarts in place (a second or two) to load it. For
the full terminal feel, also set **Background** to none.

## Sound, battery and the rest of the hardware

The brightness, the screen timeout and the volume belong to the system, like Wi-Fi and
Bluetooth. Set them in the launcher's Settings app (it keeps them in
`~/.config/cardputerzero/config.json`, `brightness`, `dark_time` and `volume`); WADAMESH reads
them when it starts. Its own Brightness, Screen timeout and Volume controls only show them.

| Part | Used for |
|---|---|
| ST7789V3 1.9" LCD (`/dev/fb0`) | the UI, scaled from WADAMESH's 480x222 Pager layout with an area-averaging filter so text stays crisp. Lit at the system's brightness, dark after the system's screen timeout, and back at the system's level when WADAMESH quits |
| TCA8418 keyboard | every key, read from evdev; M5Stack's `fn` and `sym` layers come from the kernel driver. USB and Bluetooth keyboards work as well, with PC keys |
| ES8389 codec + AW8737A amp + speaker | notification tones, at the system's volume (muted when the system is). With the desktop's PipeWire running (it holds the card) they go through PipeWire to the ES8389 output by name, so HDMI being the default sink doesn't matter |
| BQ27220 fuel gauge | the battery percentage, voltage, current and charging state |
| Cap LoRa-1262: SX1262 | the mesh, through MeshCoreRPI |
| Cap LoRa-1262: GPS | position, map, city locator, GPX and Wi-Fi logs |
| Wi-Fi / Ethernet | SSH, the Store, map tiles. Linux owns them: WADAMESH's Wi-Fi page and the Control Center show the network and signal, and say where to change it |
| Bluetooth | Linux owns it: the Bluetooth page shows on/off and the connected devices |
| USB devices, sensors | listed in Settings > Device > Hardware, the HUD and `wadamesh-cli status`: USB devices (no hubs), the IIO and hwmon temperature, humidity, pressure and light sensors, and the motion sensors present |
| HDMI + USB-A | desktop mode with a mouse and keyboard |

The WADAMESH settings that belong to the Pager's hardware (its charger, its motion sensor)
are hidden on this build.

## The card folder

The Zero has no SD slot, so a folder stands in for the card: `/var/lib/wadamesh-zero/card`
(made by the `.deb`, and by WADAMESH if it's missing), or the folder in `WADA_CARD_DIR`.
Everything that uses the card on the ESP32 boards uses it: the Files app shows it as
**SD card**, the map reads its offline maps from it, and Lua apps get it through `sd.list`
and `sd.read`. The size shown is the disk it's on.

**Offline maps.** Copy a raster PMTiles file (PNG tiles, PMTiles v3) as
`card/maps/<name>/<name>.pmtiles`, e.g. `card/maps/osm/osm.pmtiles`, or plain tiles as
`card/maps/osm/<z>/<x>/<y>.png` or `card/tiles/<z>/<x>/<y>.png`:

```sh
scp norcal.pmtiles pi@<zero-ip>:/var/lib/wadamesh-zero/card/maps/norcal/norcal.pmtiles
```

Then in the map's options turn on **Tiles from SD card** and pick it under **Map file**
(the desktop app's map has the same two options). With it on, tiles downloaded over Wi-Fi
are kept in `card/tiles` too. Use `maps` in lowercase: Linux tells `MAPS` and `maps` apart,
and a `MAPS` folder is looked in first.

Card-only things don't apply to a folder: there's no format, eject or "store data on the
SD card" here.

## Boot mode or launcher mode

**Launcher mode** (`./install.sh`, the default): nothing starts at boot. You get M5Stack's
launcher as usual, with a **WADAMESH** icon among the other apps. Open it to run WADAMESH;
`Ctrl`+`Q`, or holding `ESC` for 3 s, takes you back.

**Boot mode** (`./install.sh --boot`, opt-in): the `wadamesh-zero` service starts at power-on
and owns the LCD. M5Stack's launcher (APPLaunch) is paused while WADAMESH runs and resumed
when it stops. `Ctrl`+`Q`, or holding `ESC` for 3 s, quits WADAMESH and gives you the launcher back; in the launcher,
the **WADAMESH** icon starts it again.

Switch any time by running the installer again with or without `--boot`; running it
without `--boot` turns boot mode off, so an update keeps WADAMESH out of the boot unless
you ask again. Turn boot mode off by hand with `sudo systemctl disable --now wadamesh-zero`.
The `.deb` is the same: launcher mode, and boot mode is
`sudo systemctl enable --now wadamesh-zero@$USER` (`disable --now` to turn it off).

## The phone app link

**Remote > Phone app link** (on the LCD and in the HDMI desktop app) lets the MeshCore
phone app use the Cap's radio over Wi-Fi, through the companion's TCP server. Switched on,
the companion's port opens to your network and WADAMESH steps aside: it drops its own
connection and shows "Phone app has the radio". The page shows what to type in the phone
app: this device's IP address and the TCP port. Switched off, the port closes again, the
companion restarts (so a phone still connected can't keep it) and WADAMESH reconnects.
It always starts off.

- **Otherwise the port is for this device only.** The setup's drop-in limits the companion
  to localhost (`IPAddressDeny=any`, `IPAddressAllow=localhost`); the switch runs
  `wadamesh-radio phone on`, which allows any address for the running companion (`systemctl
  set-property --runtime`, allowed for the `spi` group by the polkit rule). A reboot,
  `wadamesh-radio up` or `down`, or closing WADAMESH closes it again.
- **One owner at a time.** The companion answers only the first client connected to it;
  the others get its replies but their commands are ignored. That's why WADAMESH lets go
  while the phone app has the radio.
- **No pairing code over TCP.** While it's on, anyone on your network can connect and use
  the radio as you. Switch it off when you're done.
- **The port** is 5000 unless you set another (1024 to 65535, saved) on the same page,
  while the link is off. Another port restarts the companion there
  (`/var/lib/wadamesh-radio/companion-port.env`) for as long as the link is on;
  WADAMESH itself always uses 5000. A `RPI_COMPANION_TCP_PORT` line in `companion.env`
  overrides both, so the setup leaves it out.

A proxy in WADAMESH, so it and the phone app can use the radio at once, is planned.

## Files and settings

| Path | |
|---|---|
| `/usr/local/bin/wadamesh-zero` (`.deb`: `/usr/bin`) | the LCD program |
| `/usr/local/bin/wadamesh-zero-run` | what the boot service runs: the LCD program, paused while HDMI mode or the launcher icon has the radio link |
| `/usr/local/bin/wadamesh-gtk`, `wadamesh-hdmi` | HDMI desktop mode: the desktop app and its launcher |
| `/usr/local/share/wadamesh/fonts/` (`.deb`: `/usr/share/wadamesh/fonts/`) | the desktop app's fonts (Montserrat, Lucide icons) and their licenses |
| `/usr/local/bin/wadamesh-cli` | the command line client |
| `/usr/local/bin/wadamesh-zero-setup-radio` | sets up MeshCoreRPI's companion for the Cap |
| `/usr/local/bin/wadamesh-radio` | starts the companion when a WADAMESH opens and stops it when the last one closes |
| `/etc/polkit-1/rules.d/50-wadamesh-radio.rules` (`.deb`: `/usr/share/polkit-1/rules.d/`) | lets the `spi` group start and stop the companion, and open its port for the phone app link, without a password |
| `/etc/raspberrypimc/companion.env`, `/etc/systemd/system/raspberrypimc-companion.service.d/cardputer-zero-cap.conf` | the companion's Cap settings and power-up, written by `wadamesh-zero-setup-radio` |
| `/var/lib/wadamesh-radio/companion-port.env` | the phone app link's port while it's on and isn't 5000 (`wadamesh-radio phone on PORT`) |
| `/var/lib/wadamesh-zero-setup-radio/stamp` | what that setup wrote and for which companion build, so `--auto` knows when to redo it |
| `/etc/systemd/system/wadamesh-zero.service` (`.deb`: `/usr/lib/systemd/system/wadamesh-zero@.service`) | boot mode |
| `/var/lib/wadamesh-zero/` | settings (`phone-link-port`: the phone app link's port), chat history, `cities.bin`, screenshots, `wadamesh.sock`, `instance.lock` (which copy has WADAMESH) |
| `/var/lib/wadamesh-zero/hooks/` | `on-message` and the example |
| `/var/lib/wadamesh-zero/logs/` | GPX tracks, WiGLE CSVs |
| `/var/lib/wadamesh-zero/card/` | the SD card: `maps/` for offline maps, and anything you want in the Files app |

Environment variables (add them as `Environment=` lines in the service):

| Variable | |
|---|---|
| `WADA_ZERO_GPS` | another port than `/dev/serial0`, `gpsd` for gpsd only, or `off` |
| `WADA_ZERO_GPS_BAUD` | a fixed baud rate instead of auto |
| `WADA_ZERO_GPS_FORCE=1` | read the port even if another program has it open |
| `WADA_ZERO_GPSD` | gpsd's `host:port` (default `127.0.0.1:2947`), or `off` to skip gpsd |
| `WADA_ZERO_AUDIO=off` | silence |
| `WADA_ZERO_APLAY` | another player for tones (raw S16_LE mono on stdin) |
| `WADA_ZERO_BOOTLOG=0` | skip the boot log |
| `WADA_ZERO_KEYDEBUG=1` | log every keycode (for new keyboards or keymaps) |
| `WADA_CARD_DIR` | another folder as the SD card (default `<data folder>/card`; made if missing) |

Command-line options of `wadamesh-zero`: `--tcp HOST:PORT` (default in the service
`127.0.0.1:5000`), `--serial /dev/ttyX` for a USB companion, `--read-only`, `--fb`,
`--kbd /dev/input/eventN` (read only that keyboard; without it every keyboard is read,
including ones plugged in or paired later), `--rotate 180`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Black screen, but the log shows the UI running | The backlight was left at 0 by another program; WADAMESH sets it to the system's brightness at start. Check `cat /sys/class/backlight/*/brightness` |
| Screen flickers between WADAMESH and the launcher | Something else draws on `/dev/fb0`. The service pauses `M5CardputerZero`; check `sudo fuser -v /dev/fb0` |
| Radio receives but never transmits | Something else holds the Cap's GPIOs, such as `meshzero.service` (stock meshtasticd) or another radio app. Close it, or `sudo systemctl disable --now meshzero` |
| Another app can't use the Cap (camillia-mt: "TX failed") | MeshCoreRPI's companion still has it, or left its pins exported. `wadamesh-radio status` shows who holds GPIO22, 23 and 26; close WADAMESH, or `wadamesh-radio down` if it's closed. Older setups started the companion at boot and didn't free the pins: `wadamesh-zero-setup-radio` fixes both |
| WADAMESH has no radio while another radio app is open | That app has the Cap; WADAMESH leaves it alone (`wadamesh-radio up` names it). Close the other app, then reopen WADAMESH |
| "couldn't start raspberrypimc-companion" | Your user isn't in the `spi` group, or the polkit rule is missing: `sudo usermod -aG spi $USER` and log in again |
| "companion not answering" in the boot log | MeshCoreRPI isn't up yet, or not on port 5000. `systemctl status raspberrypimc-companion`; `wadamesh-zero-setup-radio` sets it up and checks it |
| Radio neither receives nor transmits | The TCXO voltage: the Cap needs 3.0 V (`"tcxo_voltage":6` in `journalctl -u raspberrypimc-companion \| grep radio-diag`). Run `wadamesh-zero-setup-radio`; it warns if your MeshCoreRPI build can't set it |
| No sound | `journalctl -u wadamesh-zero \| grep audio` should name a PipeWire sink or the ES8389 card. Check Settings > Sound is on, and the system volume (launcher Settings, or `wpctl status`) isn't 0 or muted |
| No GPS fix | Outdoors, a few minutes from cold. `journalctl -u wadamesh-zero \| grep gps` should say "NMEA at ... baud" or "gpsd has ..." |
| `/dev/serial0 is in use` | Another program reads the GPS. Stop it, or set `WADA_ZERO_GPS=off` |
| City name never shows | `cities.bin` in the data folder, GPS on, City on Home on, and a fix |
| A key does the wrong thing | Run with `WADA_ZERO_KEYDEBUG=1` and open an issue with the keycodes |
| HDMI: WADAMESH runs but isn't on the TV | See [If it doesn't show up](#if-it-doesnt-show-up); usually graphics memory (a big or maximized window) or it was opened at login before the desktop was ready |
| The desktop app says "WADAMESH is open on the Cardputer's screen" | It was opened from the launcher icon or by hand: close it there (`Ctrl` + `Q` goes back to the launcher), then open the desktop app again |
| The launcher icon says "WADAMESH is open on the desktop" | Close the desktop app (or `wadamesh-hdmi --stop`), then open it from the launcher again |
| HDMI or the launcher icon leaves the LCD version running | The service is from an older install without `/run/wadamesh-zero`: run `./install.sh` again (or reinstall the `.deb`) |
| Two copies fight over the LCD after switching to the `.deb` | The tarball's service is still enabled: `sudo systemctl disable --now wadamesh-zero`, then `./uninstall.sh` from the tarball folder |
| `wadamesh-cli: can't reach ...` | WADAMESH isn't running, or set `WADA_DATA_DIR` |
| An offline map doesn't show | It must be `card/maps/<name>/<name>.pmtiles` (PNG raster, PMTiles v3), lowercase `maps` with no `MAPS` beside it, and readable by the user WADAMESH runs as. In the map's options, **Tiles from SD card** on, Topographic off, then pick it under **Map file** |

Logs: `journalctl -u wadamesh-zero -f`.

## How it works

```
 ┌──────────────── M5Stack Cardputer Zero (Raspberry Pi CM0, Linux) ────────────────┐
 │                                                                                   │
 │  wadamesh-zero ─────────────── the WADAMESH UI (src/ui-touch, LVGL), Pager layout │
 │   │  fbdev ──► /dev/fb0 1.9" LCD (480x222 → 320x170, area-averaged)               │
 │   │  evdev ◄── TCA8418 keyboard                                                   │
 │   │  NMEA  ◄── /dev/serial0 (Cap GPS)        BQ27220 ◄── /sys/class/power_supply  │
 │   │  tones ──► PipeWire / ALSA ──► ES8389 ──► speaker                             │
 │   │  wadamesh.sock ◄── wadamesh-cli, hooks/on-message                             │
 │   │                                                                               │
 │   └── MeshCore companion protocol, TCP 127.0.0.1:5000                             │
 │                    │                                                              │
 │               MeshCoreRPI ──── SPI0 ────► Cap LoRa-1262 (SX1262) ~~~ the mesh     │
 │                                                                                   │
 │  HDMI: wadamesh-gtk (same WADAMESH, GTK 3 screens) instead of wadamesh-zero       │
 └───────────────────────────────────────────────────────────────────────────────────┘
```

The port is built on WADAMESH's own **web/host build** (see [WEB_BUILD.md](WEB_BUILD.md)):
the real UI compiled for a computer, driving a real MeshCore companion over its protocol.
The Cardputer Zero is a new board in that build:

- `-DWADA_ZERO=ON` lays the UI out as the T-Lora Pager (480x222, keyboard-first, the
  closest shipping form factor) and replaces the SDL window with `web/zero/zero_main.cpp`:
  framebuffer output, evdev input, the overlays (boot log, HUD, key help), the shell, and
  the board's hardware (`zero_battery.cpp`, `zero_gps.cpp`, `zero_hw.cpp`, `zero_audio.cpp`).
- `wadamesh-gtk` (`-DWADA_GTK=ON -DWADA_GTK_ZERO=ON`) is the desktop app: the same host app
  with its LVGL screens kept off the display, under native GTK 3 screens (`web/gtk`) drawn
  with Cairo in WADAMESH's look, from `src/ui-touch/DesktopBridge.h`. It links gtkmm, so
  unlike the LCD program it uses the system's `libstdc++`. `web/zero/instance_lock.cpp` keeps
  it and the LCD program to one at a time.
- Changes to shared source are `#if defined(WADA_ZERO)` blocks: the board's name and ID,
  2D arrow navigation, the Phosphor style, the city locator reading from the data folder,
  and the Pager settings that don't apply. Every other board builds exactly as before.

## Building from source

On a 64-bit Linux PC (Debian or Ubuntu), cross-compiling for the Zero's arm64:

```sh
sudo apt install cmake ninja-build g++-aarch64-linux-gnu python3 curl pkg-config
sudo dpkg --add-architecture arm64 && sudo apt update
sudo apt install libgtkmm-3.0-dev:arm64 libfontconfig-dev:arm64   # for the desktop app
git clone https://github.com/ALLFATHER-BV/wadamesh.git
cd wadamesh
web/zero/build.sh          # -> web/zero/out/wadamesh-zero.tar.gz and wadamesh_0~local_arm64.deb
```

On Ubuntu the arm64 packages come from `ports.ubuntu.com`, so add that to apt's sources
for `arm64` first. On an arm64 Linux machine they're the plain `libgtkmm-3.0-dev` and
`libfontconfig-dev`. Or let Docker do all of it: `scripts/build/zero-release.sh <tag>`
(below).

`build.sh` fetches the pinned third-party sources (`web/fetch-deps.sh`) and the desktop
app's fonts (`web/gtk/fetch-fonts.sh`), builds the two programs, and packs them with the
installer. The programs need glibc 2.38 or newer. `wadamesh-zero` links `libstdc++`
statically; `wadamesh-gtk` uses the system's, as gtkmm does. Building on
the Zero itself works too, but the 80,000-line `UITask.cpp` needs close to 500 MB of
memory to compile, so add swap first.

To try it without a Zero: build natively with `-DWADA_ZERO=ON` and run with
`WADA_ZERO_FAKEFB=320x170 wadamesh-host --fb /tmp/screen.raw` (the demo mesh), which renders
into a raw RGB565 file. The desktop app builds on any Linux or macOS machine with gtkmm-3.0:
run `web/gtk/fetch-fonts.sh`, build with `-DWADA_GTK=ON`, and `wadamesh-gtk` with no
arguments opens the demo mesh.

`web/zero/zero_help.h` (the key help) and `web/zero/zero_font.h` (the terminal font) are
generated by `gen_help.py` and `gen_font.py` in the same folder.

A release is built with `scripts/build/zero-release.sh beta_N` (Docker, Debian trixie
arm64), which gives `wadamesh-zero.tar.gz` and `wadamesh_N_arm64.deb`; `make-deb.sh` packs
the `.deb` (`WADA_FW_TAG=beta_N` sets its version to `N`). The CardputerZero app store
listing (`app-builder.json`, icon, screenshots) is in `web/zero/packaging/`: publish a
release's `.deb` from there with `czdev publish --deb <path to wadamesh_N_arm64.deb>`.

While developing, `scripts/build-upload-monitor.sh --cardputer-zero --cz-host pi@<zero-ip>`
(any host ssh can reach, e.g. a Tailscale name; there's no default) builds the `.deb` of
your checkout (versioned from `git describe`, e.g. `109+5.gabc1234`), installs it on the
Zero over SSH, and follows the boot service's log if boot mode is on. `--erase` purges the
package and `/var/lib/wadamesh-zero` first; `--just-build` only builds. If Docker isn't
running, the build starts it (`scripts/build/ensure-docker.sh`) and stops it again once the
build is done, before the install (or when the build fails), unless other containers are
running; Docker you had running is left alone. The build container is removed either way.
The toolchain comes from a local `wadamesh-zero-builder` image, made on the first build from
`web/zero/builder.Dockerfile`, and the build folders are kept in the `wadamesh-zero-build`
volume, so later builds only compile what changed (`--fullclean`, or `ZERO_CLEAN=1` for
`scripts/build/zero-release.sh`, starts from scratch).

### wadamesh-node (experimental)

`web/node/` builds `wadamesh-node`, WADAMESH's own companion node (`src/MyMesh.cpp` and
`src/DataStore.cpp` on the pinned MeshCore core) as a Linux or macOS program. It serves the
companion protocol over TCP like MeshCoreRPI does, so `wadamesh-zero --tcp 127.0.0.1:5000`
and `wadamesh-gtk` drive it unchanged. It is not packaged yet: the `.deb`, `wadamesh-radio`
and the services still use MeshCoreRPI.

```sh
web/fetch-deps.sh
cmake -S web/node -B web/build-node -G Ninja && cmake --build web/build-node
web/build-node/wadamesh-node --radio sim   # 127.0.0.1:5000, data in ./wadamesh-node-data
python3 web/node/test/test_node.py web/build-node/wadamesh-node
```

- `--data DIR` holds the identity, prefs, contacts and channels; `--listen [HOST:]PORT`
  (default `127.0.0.1:5000`); `--freq/--bw/--sf/--cr/--tx` change the saved radio settings.
  `-h` lists the rest.
- `--radio sim` (the default) is a simulated radio: every node started with the same
  `--sim-port` (default 47100, up to 16 nodes on UDP ports from there, localhost only)
  hears the others on the same frequency, bandwidth and SF, with LoRa airtimes.
- `--radio sx1262` (Linux only) drives the SX1262 over spidev, with the Cap LoRa-1262's
  pins as defaults (SPI0 CE1, RESET 26, BUSY 22, IRQ 23, DIO2 RF switch, TCXO 3.0 V);
  MeshCoreRPI's `RPI_*` environment settings are read too. The pins are claimed on
  `/dev/gpiochip0` (`--gpio-chip`) as `wadamesh-node`, so it won't start while another
  program has the radio, `wadamesh-radio pins-free` sees it, and they free when it exits.
  The Cap must be powered and its RF switch armed first, as the companion's drop-in does.
  Tested on a Cardputer Zero: a flood advert went out and came back from a nearby
  repeater. MeshCoreRPI stays the default; the node is not packaged yet.
- `test_node.py` starts two sim nodes and checks the handshake, contacts, settings, a
  channel post and an advert from one node reaching the other, reconnecting, and that the
  identity survives a restart.

## What's not here yet

- **WADAMESH and the phone app at once**: with [the phone app link](#the-phone-app-link) on,
  the phone app has the radio and WADAMESH waits; a proxy that shares it is planned.
- **Compass** on the map from the BMI270/BMM150: needs a calibration step first.
- **Spectrum, buffered receive, RX boosted gain and the retry train** (#207): these need the
  SX1262's driver, which MeshCoreRPI owns. Signal, Discover, RF Monitor, Airtime and
  Wardrive go through the companion link instead (#984).
- **Camera, IR, the Grove port and other Caps**: available to Lua apps and Linux programs,
  not used by WADAMESH itself. Sensors Linux knows about are shown, not used.
- **Sensor telemetry over the mesh**: MeshCoreRPI answers telemetry requests itself, so the
  sensors WADAMESH shows aren't sent; that needs MeshCoreRPI to read them.

Issues and pull requests welcome.

## Credits

- **[WADAMESH](https://github.com/ALLFATHER-BV/wadamesh)** by Meshcomod / ALLFATHER-BV: the
  firmware, the UI and the host build this port stands on. GPL-3.0.
- **City locator** by [Languskhan](https://github.com/Languskhan).
- **Cardputer Zero port** by [Languskhan](https://github.com/Languskhan), from California.
- **MeshCore** and **[MeshCoreRPI](https://github.com/engperini/MeshCoreRPI)**: the mesh and
  the radio underneath.
- **[M5Stack](https://docs.m5stack.com/en/CardputerZero)**: the Cardputer Zero, its key
  guide and its kernel drivers.
- And the **Sacramento Valley MeshCore** community, for the repeaters on the ridge.

---

<sub>A note for the curious. Some old codes still work: the kind you entered on a
controller in 1986 to start with thirty lives. On this keyboard the arrows wear different
letters (you'll find them in the key help) and the last two buttons are where they always
were. Try it on any screen where you're not typing. The valley is listening.</sub>
