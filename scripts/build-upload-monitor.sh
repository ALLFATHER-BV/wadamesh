#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TDECK_ENV="LilyGo_TDeck_companion_radio_touch"
TDECK_PRO_V1_0_ENV="LilyGo_TDeck_Pro_v1_0_companion_radio_touch"
TDECK_PRO_V1_1_ENV="LilyGo_TDeck_Pro_v1_1_companion_radio_touch"
TDECK_MAX_ENV="LilyGo_TDeck_Max_companion_radio_touch"
HELTEC_ENV="heltec_v4_tft_companion_radio_usb_tcp_touch"
HELTEC_R8_ENV="heltec_v4_r8_tft_companion_radio_usb_tcp_touch"
ATTAKY_ENV="attaky_mesh_series_companion_radio_touch"
WIO_ENV="wio_tracker_l2_companion_radio_touch"
CROWPANEL_ENV="crowpanel_35_companion_radio_touch"
CROWPANEL_50_ENV="crowpanel_50_companion_radio_touch"
INDICATOR_ENV="sensecap_indicator_companion_radio_touch"
PAGER_LR1121_ENV="tlora_pager_lr1121_companion_radio_touch"
PAGER_SX1262_ENV="tlora_pager_sx1262_companion_radio_touch"
PAGER_UNIFIED_ENV="tlora_pager_unified"
M9_ENV="ThinkNode_M9_companion_radio_touch"
RAK_ENV="rak_tap_v2_companion_radio_touch"
TWATCH_ENV="t_watch_s3_companion_radio_touch"
# The T-Display P4 is not a PlatformIO env: it is a standalone ESP-IDF app built by
# tdisplay_p4/build.sh (which ends in `exec idf.py ...`). These names are the
# script's own handles for its panel/radio combinations; they never reach `pio`.
P4_ENV="tdisplay_p4"
P4_LR2021_ENV="tdisplay_p4_lr2021"
P4_LCD_ENV="tdisplay_p4_lcd"
P4_LCD_LR2021_ENV="tdisplay_p4_lcd_lr2021"
P4_BUILD="$ROOT/tdisplay_p4/build.sh"
# The Tanmatsu is an ESP-IDF app too (tanmatsu/build.sh). This handle is its STANDALONE
# image, the one the web flasher installs: it replaces the badge.team launcher. The
# app-store (AppFS) install is tanmatsu/tools/tan_flash.sh, not this script.
TANMATSU_ENV="tanmatsu_standalone"
TANMATSU_BUILD="$ROOT/tanmatsu/build.sh"
# The M5Stack Cardputer Zero is a Linux computer, not a firmware target: this handle
# builds its .deb (scripts/build/zero-release.sh: Docker on a Mac, ZERO_NATIVE=1 on arm64
# Linux) and "uploads" it by installing it over SSH on --cz-host (no default), e.g.
# --cz-host pi@zero or a Tailscale name/IP when away from home.
ZERO_ENV="cardputer_zero"
ZERO_RELEASE="$ROOT/scripts/build/zero-release.sh"

PIO="${PIO:-$(command -v pio || true)}"
ENV_NAME=""
ENV_EXPLICIT=false
ERASE_FIRST=false
FULLCLEAN=false
JUST_BUILD=false
CZ_HOST=""   # --cz-host only: never a default, never the environment

has_env() {
  is_p4_env "$1" && return 0
  is_tanmatsu_env "$1" && return 0
  is_zero_env "$1" && return 0
  grep -q "^\[env:$1\]$" platformio.ini
}

is_p4_env() {
  case "$1" in
    "$P4_ENV"|"$P4_LR2021_ENV"|"$P4_LCD_ENV"|"$P4_LCD_LR2021_ENV") return 0 ;;
    *) return 1 ;;
  esac
}

is_tanmatsu_env() { [ "$1" = "$TANMATSU_ENV" ]; }

is_zero_env() { [ "$1" = "$ZERO_ENV" ]; }

# Docker running, or an arm64 Linux host told to build natively.
zero_toolchain_ready() {
  [ -n "${ZERO_NATIVE:-}" ] && return 0
  command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1
}

# zero_docker_up: zero_toolchain_ready, starting Docker Desktop on a Mac when it isn't
# open (as camillia-mt's script does). zero_docker_down closes it again, but only if this
# script opened it and no containers are running. The EXIT trap also covers failures and
# removes any build container left behind.
ZERO_STARTED_DOCKER=false
zero_docker_up() {
  trap 'zero_docker_down' EXIT
  zero_toolchain_ready && return 0
  [ "$(uname)" = Darwin ] && command -v docker >/dev/null 2>&1 || return 1
  local running i
  running="$(osascript -e 'application "Docker" is running' 2>/dev/null)" || {
    echo "[ZERO] Could not tell whether Docker is open." >&2; return 1; }
  if [ "$running" = false ]; then
    echo "[ZERO] Starting Docker..."
    open -a Docker || return 1
    ZERO_STARTED_DOCKER=true
  else
    echo "[ZERO] Waiting for Docker..."
  fi
  for i in $(seq 1 60); do
    docker info >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}
# Removes zero-release.sh build containers (labelled) that an interrupted build left.
zero_rm_containers() {
  [ -n "${ZERO_NATIVE:-}" ] && return 0
  docker info >/dev/null 2>&1 || return 0
  local ids
  ids="$(docker ps -aq --filter label=wadamesh.zero-release=1 2>/dev/null)"
  [ -n "$ids" ] || return 0
  echo "[ZERO] Removing build container(s)..."
  # shellcheck disable=SC2086
  docker rm -f $ids >/dev/null 2>&1 || true
}
zero_docker_down() {
  zero_rm_containers
  [ "$ZERO_STARTED_DOCKER" = true ] || return 0
  ZERO_STARTED_DOCKER=false
  local containers
  containers="$(docker ps -q 2>/dev/null)" || { echo "[ZERO] Could not list containers; leaving Docker open." >&2; return 1; }
  if [ -n "$containers" ]; then
    echo "[ZERO] Other containers are running; leaving Docker open."
    return 0
  fi
  echo "[ZERO] Closing Docker..."
  osascript -e 'tell application "Docker" to quit' >/dev/null || { echo "[ZERO] Could not close Docker." >&2; return 1; }
}

# zero_build: builds the .deb for this checkout and sets ZERO_DEB. The tag is
# WADA_FW_TAG, else git describe (beta_N-K-gHASH -> package version N+K.gHASH).
zero_build() {
  local tag="${WADA_FW_TAG:-$(git -C "$ROOT" describe --tags --match 'beta_*' --dirty 2>/dev/null || echo local)}"
  if [ "$FULLCLEAN" = true ]; then
    rm -rf "$ROOT/web/build-zero-arm64" "$ROOT/web/build-gtk-arm64" "$ROOT/web/zero/out"
  fi
  echo "[ZERO] $(env_label "$ZERO_ENV"): building $tag"
  "$ZERO_RELEASE" "$tag" || return 1
  ZERO_DEB="$(ls "$ROOT/out/zero_$tag/"wadamesh_*_arm64.deb 2>/dev/null | head -1)"
  [ -n "$ZERO_DEB" ] || { echo "[ZERO] no .deb in out/zero_$tag" >&2; return 1; }
  echo "[ZERO] $ZERO_DEB"
}

# zero_install: copies ZERO_DEB to CZ_HOST and installs it with apt, step by step with
# scp's transfer meter and apt's progress bar. --erase purges the package and the data
# folder first (chats, settings, identity: a clean device).
zero_install() {
  local host="$CZ_HOST" deb_name want got bytes t0 t1 tty=() steps=4 n=0
  if [ -z "$host" ]; then
    echo "[ZERO] Give the Cardputer Zero's SSH host: --cz-host pi@<zero-ip>." >&2
    return 1
  fi
  [ -t 1 ] && tty=(-t)   # a terminal on the far side: apt draws its bar, sudo can ask
  [ "$ERASE_FIRST" = true ] && steps=5
  deb_name="$(basename "$ZERO_DEB")"
  want="${deb_name#wadamesh_}"; want="${want%_arm64.deb}"
  bytes="$(wc -c < "$ZERO_DEB" | tr -d ' ')"

  n=$((n + 1)); echo "[ZERO] $n/$steps Connecting to $host"
  if ! got="$(ssh -o ConnectTimeout=15 "$host" 'echo "$(hostname) $(uname -m), wadamesh $(dpkg-query -W -f "\${Version}" wadamesh 2>/dev/null || echo "not installed")"')"; then
    echo "[ZERO] can't reach $host over SSH" >&2; return 1
  fi
  echo "[ZERO]     $got"
  if ssh "$host" test -f /etc/systemd/system/wadamesh-zero.service; then
    echo "[ZERO]     warning: the tarball install is there too (wadamesh-zero.service);" >&2
    echo "[ZERO]     run ./uninstall.sh from its folder so the two don't fight over the LCD." >&2
  fi
  if [ "$ERASE_FIRST" = true ]; then
    n=$((n + 1)); echo "[ZERO] $n/$steps Erasing: purging wadamesh and /var/lib/wadamesh-zero"
    ssh ${tty+"${tty[@]}"} "$host" 'sudo apt-get purge -y wadamesh 2>/dev/null; sudo rm -rf /var/lib/wadamesh-zero' || return 1
  fi

  n=$((n + 1)); echo "[ZERO] $n/$steps Uploading $deb_name ($((bytes / 1024)) KB)"
  t0="$(date +%s)"
  scp "$ZERO_DEB" "$host:/tmp/$deb_name" || return 1
  t1="$(date +%s)"
  echo "[ZERO]     uploaded in $(format_duration "$((t1 - t0))") ($(( bytes / 1024 / ( t1 > t0 ? t1 - t0 : 1 ) )) KB/s)"

  n=$((n + 1)); echo "[ZERO] $n/$steps Installing with apt"
  t0="$(date +%s)"
  ssh ${tty+"${tty[@]}"} "$host" "sudo apt-get -o Dpkg::Progress-Fancy=1 install -y --allow-downgrades /tmp/$deb_name; rc=\$?; rm -f /tmp/$deb_name; exit \$rc" || return 1
  t1="$(date +%s)"
  echo "[ZERO]     installed in $(format_duration "$((t1 - t0))")"

  n=$((n + 1)); echo "[ZERO] $n/$steps Checking"
  got="$(ssh "$host" 'dpkg-query -W -f "\${Version}" wadamesh' 2>/dev/null || true)"
  if [ "$got" != "$want" ]; then
    echo "[ZERO]     expected wadamesh $want on $host, found ${got:-nothing}" >&2; return 1
  fi
  echo "[ZERO]     wadamesh $got is installed on $host"
}

# zero_monitor: the boot service's log when boot mode is on; in launcher mode nothing
# runs until WADAMESH is opened from the launcher, so there is nothing to follow.
zero_monitor() {
  local host="$CZ_HOST"
  if ssh "$host" 'systemctl is-enabled --quiet "wadamesh-zero@$(id -un)"'; then
    echo "[ZERO] Restarting boot mode and following its log (Ctrl+C stops following)"
    ssh -t "$host" 'u=$(id -un); sudo systemctl restart "wadamesh-zero@$u" && journalctl -f -u "wadamesh-zero@$u"'
  else
    echo "[ZERO] Installed in launcher mode: open WADAMESH from the launcher."
    echo "       Boot mode: ssh $host 'sudo systemctl enable --now wadamesh-zero@\$(id -un)'"
  fi
}

# Any board built by an ESP-IDF wrapper rather than PlatformIO.
is_idf_env() { is_p4_env "$1" || is_tanmatsu_env "$1"; }

# The P4 reuses the Tanmatsu's project-local ESP-IDF (see tdisplay_p4/build.sh).
p4_toolchain_ready() {
  [ -f "$ROOT/tanmatsu/esp-idf/export.sh" ]
}

# run_p4 <env> <idf.py actions...>
# Runs tdisplay_p4/build.sh for the chosen panel/radio combination. `reconfigure`
# refreshes the selectors in that variant's isolated CMake build directory.
# PORT=/dev/cu.usbmodemXXXX pins the serial port; otherwise idf.py auto-detects.
run_p4() {
  local env_name="$1"; shift
  local port_args=()
  local variant_env=()
  [ -n "${PORT:-}" ] && port_args=(-p "$PORT")
  case "$env_name" in
    "$P4_ENV")            variant_env=(env -u WADA_P4_LCD -u WADA_P4_LR2021) ;;
    "$P4_LR2021_ENV")     variant_env=(env -u WADA_P4_LCD WADA_P4_LR2021=1) ;;
    "$P4_LCD_ENV")        variant_env=(env -u WADA_P4_LR2021 WADA_P4_LCD=1) ;;
    "$P4_LCD_LR2021_ENV") variant_env=(env WADA_P4_LCD=1 WADA_P4_LR2021=1) ;;
  esac
  # build.sh handles a lone `fullclean` itself (removes only the generated tree): idf.py's
  # stock fullclean rejects the intentionally patched managed components and aborts.
  if [ "${1:-}" = "fullclean" ]; then
    "${variant_env[@]}" "$P4_BUILD" fullclean || return 1
    shift
    [ $# -eq 0 ] && return 0
  fi
  echo "[IDF] $(env_label "$env_name"): $*"
  "${variant_env[@]}" "$P4_BUILD" ${port_args+"${port_args[@]}"} reconfigure "$@"
}

# run_tanmatsu <actions...>: fullclean | build | flash | monitor, in that order.
# The Tanmatsu has two USB serial ports (P4 and C6) whose names swap between replugs,
# and other ESP32-P4 boards pass the same chip check, so flashing needs PORT (the P4).
run_tanmatsu() {
  local action erase=() port_args=()
  [ "$ERASE_FIRST" = true ] && erase=(--erase)
  [ -n "${PORT:-}" ] && port_args=(-p "$PORT")
  for action in "$@"; do
    echo "[IDF] $(env_label "$TANMATSU_ENV"): $action"
    case "$action" in
      # Not idf.py fullclean: it rejects the intentionally patched managed components.
      fullclean) rm -rf "$ROOT/tanmatsu/build/tanmatsu-standalone" || return 1 ;;
      build)     "$TANMATSU_BUILD" standalone || return 1 ;;
      flash)
        "$TANMATSU_BUILD" standalone-flash ${port_args+"${port_args[@]}"} ${erase+"${erase[@]}"} || return 1
        [ -n "${PORT:-}" ] || PORT="$(cat "$ROOT/tanmatsu/build/tanmatsu-standalone/standalone/port" 2>/dev/null)" ;;
      monitor)   WADA_STANDALONE=1 "$TANMATSU_BUILD" ${PORT:+-p "$PORT"} monitor || return 1 ;;
    esac
  done
}

all_envs() {
  sed -n 's/^\[env:\(.*\)\]$/\1/p' platformio.ini |
    grep -v '^LilyGo_TDeck_Pro_companion_radio_touch$'
}

env_label() {
  case "$1" in
    "$TDECK_ENV")        echo "LilyGo T-Deck" ;;
    "$TDECK_PRO_V1_0_ENV") echo "LilyGo T-Deck Pro V1.0" ;;
    "$TDECK_PRO_V1_1_ENV") echo "LilyGo T-Deck Pro V1.1" ;;
    "$TDECK_MAX_ENV")    echo "LilyGo T-Deck Max" ;;
    "$HELTEC_ENV")       echo "Heltec V4" ;;
    "$HELTEC_R8_ENV")    echo "Heltec V4-R8" ;;
    "$ATTAKY_ENV")       echo "Attaky Mesh Series" ;;
    "$WIO_ENV")          echo "Seeed Wio Tracker L2" ;;
    "$CROWPANEL_ENV")    echo "Elecrow CrowPanel Advance 3.5" ;;
    "$CROWPANEL_50_ENV") echo "Elecrow CrowPanel Advance 5.0" ;;
    "$INDICATOR_ENV")    echo "Seeed SenseCAP Indicator D1L" ;;
    "$PAGER_LR1121_ENV") echo "LilyGo T-LoRa Pager LR1121" ;;
    "$PAGER_SX1262_ENV") echo "LilyGo T-LoRa Pager SX1262" ;;
    "$PAGER_UNIFIED_ENV") echo "LilyGo T-LoRa Pager (unified, experimental)" ;;
    "$M9_ENV")           echo "ThinkNode M9" ;;
    "$RAK_ENV")          echo "RAK TAP V2" ;;
    "$TWATCH_ENV")       echo "LilyGo T-Watch S3" ;;
    "$P4_ENV")              echo "LilyGo T-Display P4 (AMOLED, SX1262)" ;;
    "$P4_LR2021_ENV")       echo "LilyGo T-Display P4 (AMOLED, LR2021)" ;;
    "$P4_LCD_ENV")          echo "LilyGo T-Display P4 (LCD, SX1262)" ;;
    "$P4_LCD_LR2021_ENV")   echo "LilyGo T-Display P4 (LCD, LR2021)" ;;
    "$TANMATSU_ENV")        echo "Nicolai Electronics Tanmatsu (standalone, replaces launcher)" ;;
    "$ZERO_ENV")            echo "M5Stack Cardputer Zero (.deb, Linux)" ;;
    *)                     echo "$1" ;;
  esac
}

show_usage() {
  cat <<EOF
Usage: $0 [device] [options]

Devices:
  --tdeck                 LilyGo T-Deck
  --tdeck-pro-v1-0        LilyGo T-Deck Pro V1.0
  --tdeck-pro-v1-1        LilyGo T-Deck Pro V1.1
  --tdeck-max             LilyGo T-Deck Max
  --heltec                Heltec V4
  --heltec-r8             Heltec V4-R8
  --attaky                Attaky Mesh Series
  --wio                   Seeed Wio Tracker L2
  --crowpanel-35          Elecrow CrowPanel Advance 3.5
  --crowpanel-50          Elecrow CrowPanel Advance 5.0
  --sensecap-indicator    Seeed SenseCAP Indicator D1L
  --pager-lr1121          LilyGo T-LoRa Pager LR1121
  --pager-sx1262          LilyGo T-LoRa Pager SX1262
  --pager-unified         LilyGo T-LoRa Pager, either radio (experimental)
  --m9                    ThinkNode M9
  --rak                   RAK TAP V2
  --twatch-s3             LilyGo T-Watch S3
  --tdisplay-p4              LilyGo T-Display P4, AMOLED + SX1262 (ESP-IDF)
  --tdisplay-p4-lr2021       LilyGo T-Display P4, AMOLED + LR2021 (ESP-IDF)
  --tdisplay-p4-lcd          LilyGo T-Display P4, HI8561 LCD + SX1262 (ESP-IDF)
  --tdisplay-p4-lcd-lr2021   LilyGo T-Display P4, HI8561 LCD + LR2021 (ESP-IDF)
  --tanmatsu                 Tanmatsu standalone image (ESP-IDF). REPLACES the
                             badge.team launcher; needs PORT= (its ESP32-P4)
  --cardputer-zero           M5Stack Cardputer Zero: builds the .deb (Docker, or
                             ZERO_NATIVE=1 on arm64 Linux) and installs it over SSH
                             on --cz-host; --erase purges it and its data first

Options:
  --erase, -E             Erase flash before upload
  --fullclean, -F         Run PlatformIO fullclean first
  --just-build, -B        Build only; do not upload or monitor
                          With no device, build every PlatformIO environment
                          plus all four T-Display P4 variants and the Tanmatsu
                          standalone image (skipped if ESP-IDF is not installed)
  --cz-host USER@HOST     Cardputer Zero only: the SSH host to install on (any name
                          or IP ssh accepts, e.g. a Tailscale one); no default
  --help, -h              Show this help

With no device flag, an interactive shell prompts for a target. A non-interactive
upload defaults to --tdeck. Set PIO=/path/to/pio to override the CLI executable.
For the T-Display P4, set PORT=/dev/cu.usbmodemXXXX to pick the serial port
(idf.py auto-detects otherwise). The Tanmatsu needs PORT: it shows two USB serial
ports (ESP32-P4 and ESP32-C6), and flashing another P4 board by mistake replaces it.
The Cardputer Zero needs --cz-host user@host (SSH, with sudo there). Its .deb is
versioned from git describe (WADA_FW_TAG=beta_N overrides).
EOF
}

select_env() {
  local env_name="$1"
  if [ "$ENV_EXPLICIT" = true ]; then
    echo "Choose only one device flag." >&2
    exit 2
  fi
  if ! has_env "$env_name"; then
    echo "PlatformIO environment not found: $env_name" >&2
    exit 1
  fi
  ENV_NAME="$env_name"
  ENV_EXPLICIT=true
}

prompt_for_device() {
  local options=(
    "$TDECK_ENV"
    "$TDECK_PRO_V1_0_ENV"
    "$TDECK_PRO_V1_1_ENV"
    "$TDECK_MAX_ENV"
    "$M9_ENV"
    "$HELTEC_ENV"
    "$HELTEC_R8_ENV"
    "$ATTAKY_ENV"
    "$WIO_ENV"
    "$CROWPANEL_ENV"
    "$CROWPANEL_50_ENV"
    "$INDICATOR_ENV"
    "$PAGER_LR1121_ENV"
    "$PAGER_SX1262_ENV"
    "$PAGER_UNIFIED_ENV"
    "$RAK_ENV"
    "$TWATCH_ENV"
    "$P4_ENV"
    "$P4_LR2021_ENV"
    "$P4_LCD_ENV"
    "$P4_LCD_LR2021_ENV"
    "$TANMATSU_ENV"
    "$ZERO_ENV"
  )
  local available=()
  local env_name
  for env_name in "${options[@]}"; do
    has_env "$env_name" && available+=("$env_name")
  done

  if [ "${#available[@]}" -eq 0 ]; then
    echo "No supported PlatformIO environments found." >&2
    exit 1
  fi
  if [ ! -t 0 ]; then
    ENV_NAME="$TDECK_ENV"
    has_env "$ENV_NAME" || ENV_NAME="${available[0]}"
    echo "[PIO] Non-interactive shell; using $(env_label "$ENV_NAME") ($ENV_NAME)."
    return
  fi

  echo "Select a device:"
  local i choice
  for i in "${!available[@]}"; do
    printf '  %d) %s (%s)\n' "$((i + 1))" "$(env_label "${available[$i]}")" "${available[$i]}"
  done
  while true; do
    read -r -p "Enter choice [1-${#available[@]}]: " choice
    if [[ "$choice" =~ ^[0-9]+$ ]] &&
       [ "$choice" -ge 1 ] && [ "$choice" -le "${#available[@]}" ]; then
      ENV_NAME="${available[$((choice - 1))]}"
      return
    fi
    echo "Invalid selection."
  done
}

format_duration() {
  local total="$1"
  local hours=$((total / 3600))
  local minutes=$(((total % 3600) / 60))
  local seconds=$((total % 60))
  if [ "$hours" -gt 0 ]; then
    printf '%dh %02dm %02ds' "$hours" "$minutes" "$seconds"
  else
    printf '%dm %02ds' "$minutes" "$seconds"
  fi
}

run_target() {
  local target="$1"
  local label="$2"
  echo "[PIO] $label: $(env_label "$ENV_NAME") ($ENV_NAME)"
  "$PIO" run -e "$ENV_NAME" -t "$target"
}

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --tdeck)        select_env "$TDECK_ENV" ;;
    --tdeck-pro-v1-0) select_env "$TDECK_PRO_V1_0_ENV" ;;
    --tdeck-pro-v1-1) select_env "$TDECK_PRO_V1_1_ENV" ;;
    --tdeck-max)    select_env "$TDECK_MAX_ENV" ;;
    --heltec)       select_env "$HELTEC_ENV" ;;
    --heltec-r8)    select_env "$HELTEC_R8_ENV" ;;
    --attaky)       select_env "$ATTAKY_ENV" ;;
    --wio)          select_env "$WIO_ENV" ;;
    --crowpanel-35) select_env "$CROWPANEL_ENV" ;;
    --crowpanel-50) select_env "$CROWPANEL_50_ENV" ;;
    --sensecap-indicator) select_env "$INDICATOR_ENV" ;;
    --pager-lr1121) select_env "$PAGER_LR1121_ENV" ;;
    --pager-sx1262) select_env "$PAGER_SX1262_ENV" ;;
    --pager-unified) select_env "$PAGER_UNIFIED_ENV" ;;
    --m9)           select_env "$M9_ENV" ;;
    --rak)          select_env "$RAK_ENV" ;;
    --twatch-s3)    select_env "$TWATCH_ENV" ;;
    --tdisplay-p4)  select_env "$P4_ENV" ;;
    --tdisplay-p4-lr2021) select_env "$P4_LR2021_ENV" ;;
    --tdisplay-p4-lcd) select_env "$P4_LCD_ENV" ;;
    --tdisplay-p4-lcd-lr2021) select_env "$P4_LCD_LR2021_ENV" ;;
    --tanmatsu)     select_env "$TANMATSU_ENV" ;;
    --cardputer-zero) select_env "$ZERO_ENV" ;;
    --erase|-E)     ERASE_FIRST=true ;;
    --fullclean|-F) FULLCLEAN=true ;;
    --just-build|-B) JUST_BUILD=true ;;
    --cz-host)
      [ $# -ge 2 ] || { echo "--cz-host needs USER@HOST" >&2; exit 2; }
      CZ_HOST="$2"; shift ;;
    --cz-host=*)    CZ_HOST="${1#--cz-host=}" ;;
    --help|-h)      show_usage; exit 0 ;;
    *)
      echo "Unknown argument: $1" >&2
      show_usage >&2
      exit 2
      ;;
  esac
  shift
done

need_pio() {
  if [ -z "$PIO" ]; then
    echo "PlatformIO CLI not found. Install it or set PIO=/path/to/pio." >&2
    exit 1
  fi
}
need_p4_toolchain() {
  if ! p4_toolchain_ready; then
    echo "ESP-IDF for the T-Display P4 is not installed: run make -C tanmatsu sdk," >&2
    echo "then tanmatsu/fetch-deps.sh and tdisplay_p4/fetch-deps.sh." >&2
    exit 1
  fi
}

if [ "$JUST_BUILD" = true ]; then
  if [ "$ERASE_FIRST" = true ]; then
    echo "--erase cannot be combined with --just-build." >&2
    exit 2
  fi

  build_envs=()
  if [ "$ENV_EXPLICIT" = true ]; then
    build_envs+=("$ENV_NAME")
  else
    while IFS= read -r env_name; do
      [ -n "$env_name" ] && build_envs+=("$env_name")
    done < <(all_envs)
    build_envs+=("$P4_ENV" "$P4_LR2021_ENV" "$P4_LCD_ENV" "$P4_LCD_LR2021_ENV" "$TANMATSU_ENV" "$ZERO_ENV")
  fi
  for env_name in "${build_envs[@]}"; do
    is_idf_env "$env_name" || is_zero_env "$env_name" || { need_pio; break; }
  done
  if [ "$ENV_EXPLICIT" = true ] && is_idf_env "$ENV_NAME"; then
    need_p4_toolchain
  fi
  if [ "${#build_envs[@]}" -eq 0 ]; then
    echo "No PlatformIO environments found." >&2
    exit 1
  fi

  echo "[PIO] Build-only sweep over ${#build_envs[@]} environment(s)."
  sweep_start="$(date +%s)"
  results=()
  failed=0
  for ENV_NAME in "${build_envs[@]}"; do
    echo
    echo "===================================================================="
    echo "[PIO] Building $(env_label "$ENV_NAME") ($ENV_NAME)"
    echo "===================================================================="
    env_start="$(date +%s)"
    if is_zero_env "$ENV_NAME"; then
      if ! zero_docker_up; then
        results+=("skip  $ENV_NAME  (Docker not available; or ZERO_NATIVE=1 on arm64 Linux)")
        continue
      fi
      if zero_build; then
        zero_docker_down
        env_end="$(date +%s)"
        results+=("ok    $ENV_NAME  $(format_duration "$((env_end - env_start))")  $(( $(wc -c < "$ZERO_DEB") / 1024 )) KB .deb")
      else
        env_end="$(date +%s)"
        results+=("FAIL  $ENV_NAME  $(format_duration "$((env_end - env_start))")")
        failed=$((failed + 1))
        zero_docker_down
      fi
      continue
    fi
    if is_tanmatsu_env "$ENV_NAME"; then
      if ! p4_toolchain_ready; then
        results+=("skip  $ENV_NAME  (ESP-IDF not installed)")
        continue
      fi
      t_actions=(build)
      [ "$FULLCLEAN" = true ] && t_actions=(fullclean build)
      if run_tanmatsu "${t_actions[@]}"; then
        env_end="$(date +%s)"
        size_note=""
        bin_path="tanmatsu/build/tanmatsu-standalone/application.bin"
        [ -f "$bin_path" ] && size_note="  $(( $(wc -c < "$bin_path") / 1024 )) KB"
        results+=("ok    $ENV_NAME  $(format_duration "$((env_end - env_start))")$size_note")
      else
        env_end="$(date +%s)"
        results+=("FAIL  $ENV_NAME  $(format_duration "$((env_end - env_start))")")
        failed=$((failed + 1))
      fi
      continue
    fi
    if is_p4_env "$ENV_NAME"; then
      if ! p4_toolchain_ready; then
        results+=("skip  $ENV_NAME  (ESP-IDF not installed)")
        continue
      fi
      p4_actions=(build)
      [ "$FULLCLEAN" = true ] && p4_actions=(fullclean build)
      if run_p4 "$ENV_NAME" "${p4_actions[@]}"; then
        env_end="$(date +%s)"
        size_note=""
        bin_path="tdisplay_p4/build/$ENV_NAME/application.bin"
        [ -f "$bin_path" ] && size_note="  $(( $(wc -c < "$bin_path") / 1024 )) KB"
        results+=("ok    $ENV_NAME  $(format_duration "$((env_end - env_start))")$size_note")
      else
        env_end="$(date +%s)"
        results+=("FAIL  $ENV_NAME  $(format_duration "$((env_end - env_start))")")
        failed=$((failed + 1))
      fi
      continue
    fi
    if [ "$FULLCLEAN" = true ] && ! "$PIO" run -e "$ENV_NAME" -t fullclean; then
      env_end="$(date +%s)"
      results+=("FAIL  $ENV_NAME  (fullclean)  $(format_duration "$((env_end - env_start))")")
      failed=$((failed + 1))
      continue
    fi
    if "$PIO" run -e "$ENV_NAME"; then
      env_end="$(date +%s)"
      size_note=""
      bin_path=".pio/build/$ENV_NAME/firmware.bin"
      if [ -f "$bin_path" ]; then
        size_note="  $(( $(wc -c < "$bin_path") / 1024 )) KB"
      fi
      results+=("ok    $ENV_NAME  $(format_duration "$((env_end - env_start))")$size_note")
    else
      env_end="$(date +%s)"
      results+=("FAIL  $ENV_NAME  $(format_duration "$((env_end - env_start))")")
      failed=$((failed + 1))
    fi
  done

  echo
  echo "===================================================================="
  echo "[PIO] Build summary"
  echo "===================================================================="
  printf '  %s\n' "${results[@]}"
  sweep_end="$(date +%s)"
  echo "[PIO] ${#build_envs[@]} environment(s), $failed failed, total $(format_duration "$((sweep_end - sweep_start))")."
  if [ "$failed" -gt 0 ]; then
    exit 1
  fi
  exit 0
fi

if [ "$ENV_EXPLICIT" = false ]; then
  prompt_for_device
fi

if is_zero_env "$ENV_NAME"; then
  [ -n "$CZ_HOST" ] || { echo "Give the Cardputer Zero's SSH host: --cz-host pi@<zero-ip>." >&2; exit 1; }
  if ! zero_docker_up; then
    echo "The Cardputer Zero builds in Docker: Docker could not be started (or ZERO_NATIVE=1 on arm64 Linux)." >&2
    exit 1
  fi
  start="$(date +%s)"
  zero_build || exit 1
  zero_docker_down
  zero_install || exit 1
  zero_rm_containers
  end="$(date +%s)"
  echo "[ZERO] Build/install completed in $(format_duration "$((end - start))")."
  zero_monitor
  exit $?
fi

if is_tanmatsu_env "$ENV_NAME"; then
  need_p4_toolchain
  t_actions=()
  [ "$FULLCLEAN" = true ] && t_actions+=(fullclean)
  t_actions+=(flash)  # standalone-flash builds first
  start="$(date +%s)"
  run_tanmatsu "${t_actions[@]}" || exit 1
  end="$(date +%s)"
  echo "[IDF] Build/flash completed in $(format_duration "$((end - start))")."
  run_tanmatsu monitor
  exit $?
fi

if is_p4_env "$ENV_NAME"; then
  need_p4_toolchain
  p4_actions=()
  [ "$FULLCLEAN" = true ]   && p4_actions+=(fullclean)
  [ "$ERASE_FIRST" = true ] && p4_actions+=(erase-flash)
  p4_actions+=(build flash)
  start="$(date +%s)"
  run_p4 "$ENV_NAME" "${p4_actions[@]}"
  end="$(date +%s)"
  echo "[IDF] Build/flash completed in $(format_duration "$((end - start))")."
  run_p4 "$ENV_NAME" monitor
  exit $?
fi

need_pio

if [ "$ERASE_FIRST" = true ]; then
  run_target erase "Erase flash"
fi

start="$(date +%s)"
if [ "$FULLCLEAN" = true ]; then
  run_target fullclean "Full clean"
fi
run_target upload "Build and upload"
end="$(date +%s)"
echo "[PIO] Build/upload completed in $(format_duration "$((end - start))")."

elf_path=".pio/build/$ENV_NAME/firmware.elf"
bin_path=".pio/build/$ENV_NAME/firmware.bin"
if [ -f "$elf_path" ]; then
  elf_sha="$(sha256_file "$elf_path")"
  echo "[PIO] ELF SHA256: $elf_sha"
  echo "[PIO] Runtime monitor should show: ELF file SHA256: ${elf_sha:0:16}"
fi
if [ -f "$bin_path" ]; then
  echo "[PIO] BIN SHA256: $(sha256_file "$bin_path")"
fi

run_target monitor "Monitor"