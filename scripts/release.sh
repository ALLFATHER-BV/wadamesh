#!/usr/bin/env bash
# wadamesh release — two channels: TEST (beta, default) and STABLE (promote).
#
# Cut a TEST build (builds all PlatformIO boards and publishes the beta channel):
#   WADAMESH_VPS=user@host scripts/release.sh beta_21
#
# Promote an ALREADY-BUILT beta to STABLE (no rebuild — copies the tested bins):
#   WADAMESH_VPS=user@host scripts/release.sh beta_21 --promote
#
# Channels on the VPS firmware root (firmware.wadamesh.com, behind Cloudflare):
#   releases/BETA/<tag>/   immutable beta archives   <- test channel + new-firmware beta check
#   releases/TOUCH/<tag>/  immutable stable archives <- stable feed + legacy on-device check
#   latest-beta/           beta feed   (version.json + manifests + rolling bins)
#   latest/                stable feed (version.json + manifests + rolling bins)
#
# The VPS target comes from the environment — never commit it (Cloudflare fronts
# the origin, so the IP isn't needed in the firmware anyway).
set -euo pipefail

TAG="${1:?usage: release.sh <tag> [--promote]   e.g. beta_21  /  beta_21 --promote}"
MODE="beta"
[ "${2:-}" = "--promote" ] && MODE="stable"

PIO="${PIO:-$HOME/Library/Python/3.9/bin/pio}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/out/firmware"                        # local mirror of the VPS firmware root
DEST="${WADAMESH_VPS:-}"; DEST_PATH="${WADAMESH_VPS_PATH:-/srv/wadamesh/firmware}"

# env:binname pairs — plain string form (works on macOS's bash 3.2; no associative arrays).
# All S3/PIO boards. The ESP32-P4 IDF builds (T-Display P4, CrowPanel P4, Tanmatsu standalone)
# are built by scripts/build/p4-release.sh into out/p4_<tag> and injected in step 2c,
# because this loop is PlatformIO-only.
ENVS="heltec_v4_tft_companion_radio_usb_tcp_touch:wadamesh-heltec-v4-tft LilyGo_TDeck_companion_radio_touch:wadamesh-tdeck ThinkNode_M9_companion_radio_touch:wadamesh-thinknode-m9 rak_tap_v2_companion_radio_touch:wadamesh-rak-tap-v2 heltec_v4_r8_tft_companion_radio_usb_tcp_touch:wadamesh-heltec-v4-r8-tft tlora_pager_lr1121_companion_radio_touch:wadamesh-tlora-pager-lr1121 tlora_pager_sx1262_companion_radio_touch:wadamesh-tlora-pager-sx1262 attaky_mesh_series_companion_radio_touch:wadamesh-attaky attaky_mesh_series_v19_companion_radio_touch:wadamesh-attaky-v19 wio_tracker_l2_companion_radio_touch:wadamesh-wio-tracker-l2 crowpanel_35_companion_radio_touch:wadamesh-crowpanel-35 crowpanel_50_companion_radio_touch:wadamesh-crowpanel-50 LilyGo_TDeck_Pro_v1_0_companion_radio_touch:wadamesh-tdeck-pro-v1-0 LilyGo_TDeck_Pro_v1_1_companion_radio_touch:wadamesh-tdeck-pro-v1-1 LilyGo_TDeck_Max_companion_radio_touch:wadamesh-tdeck-max sensecap_indicator_companion_radio_touch:wadamesh-sensecap-indicator t_watch_s3_companion_radio_touch:wadamesh-twatch-s3 meshpager_x2_companion_radio_touch:wadamesh-meshpager-x2"

# Per-channel destination paths.
if [ "$MODE" = "stable" ]; then
  ARCH="$OUT/releases/TOUCH"; FEED="$OUT/latest"
else
  ARCH="$OUT/releases/BETA";  FEED="$OUT/latest-beta"
fi

# 0. Web build gate (beta only, optional): the browser build compiles the same UI
#    against the web stand-in (web/mesh/WebMesh.*), so a UI change the stand-in lacks
#    breaks it, and its tours have caught memory bugs the boards hide. Runs when emcc
#    is installed and fails the release on a broken web build; skipped, with a note,
#    without emcc. The browser tour needs Playwright (web/node_modules) and is skipped
#    without it. Nothing here is published: web/dist is deployed separately
#    (scripts/deploy-webclient.sh). WADA_SKIP_WEB=1 skips the whole gate.
if [ "$MODE" = "beta" ] && [ -z "${WADA_SKIP_WEB:-}" ]; then
  if command -v emcc >/dev/null && command -v emcmake >/dev/null; then
    echo "web gate: web/build.sh web"
    "$ROOT/web/build.sh" web || { echo "ERROR: the web build is broken (web/build.sh web); WADA_SKIP_WEB=1 skips this gate"; exit 1; }
    # The native headless tour (same UI, host build): it is what caught the #629 double
    # free as a crash, without a browser.
    echo "web gate: web/build.sh smoke"
    "$ROOT/web/build.sh" smoke || { echo "ERROR: the headless UI tour failed (web/build.sh smoke); WADA_SKIP_WEB=1 skips this gate"; exit 1; }
    if [ -d "$ROOT/web/node_modules/playwright" ]; then
      WEB_SHOTS="$(mktemp -d)"   # keep the tracked web/docs shots out of a release run
      echo "web gate: web/build.sh webtest"
      "$ROOT/web/build.sh" webtest --shots "$WEB_SHOTS" || { echo "ERROR: the web acceptance tour failed (web/build.sh webtest); WADA_SKIP_WEB=1 skips this gate"; exit 1; }
      rm -rf "$WEB_SHOTS"
    else
      echo "note: web gate: Playwright not installed (web/node_modules), browser tour skipped"
    fi
  else
    echo "note: web gate skipped: emcc not found (brew install emscripten to check the web build)"
  fi
fi

# 1. Pull the current published tree so listings stay complete across tags.
if [ -n "$DEST" ]; then
  mkdir -p "$OUT"
  # --exclude apps/: the Lua app + language store lives under the same document
  # root but is NOT ours. It is published by scripts/deploy-apps.sh from
  # deploy/apps/, which is the canonical copy. Pulling it into out/ makes a local
  # mirror that the push below then sends back, overwriting a newer store with
  # whatever was current when it was pulled. That happened on 2026-08-23: the
  # beta_69 firmware push reverted the store to sdktest 1.2 and language v15 and
  # deleted two apps, minutes after deploy-apps.sh had published them.
  rsync -a --exclude 'apps/' "$DEST:$DEST_PATH/" "$OUT/" 2>/dev/null || echo "note: first publish (nothing to pull yet)"
fi
mkdir -p "$ARCH/$TAG" "$FEED"

# 1b. Never rebuild a tag whose GitHub release is already public. LauncherHub reads each
#     tag's *-merged.bin once, records its size, and never reads it again; bmorcelli's
#     Launcher then copies exactly that many bytes. beta_106's T-Deck image was rebuilt and
#     re-uploaded 7 minutes after it was published: LauncherHub kept the first size (2,704 B
#     short) and every Launcher install failed with "APP: Flash Read Failed". A fix after
#     publishing goes out as a new tag. WADA_REPLACE_PUBLISHED=1 overrides (then run
#     scripts/build/launcherhub-check.py <tag> and ask bmorcelli for a refresh).
if [ "$MODE" = "beta" ] && [ -z "${WADA_REPLACE_PUBLISHED:-}" ] && command -v gh >/dev/null; then
  if [ "$(gh release view "$TAG" -R ALLFATHER-BV/wadamesh --json isDraft -q .isDraft 2>/dev/null)" = "false" ]; then
    echo "ERROR: $TAG is already published on GitHub. LauncherHub has read its images and will not"
    echo "       read them again, so replacing them breaks Launcher installs. Cut a new tag instead"
    echo "       (WADA_REPLACE_PUBLISHED=1 overrides; then run scripts/build/launcherhub-check.py $TAG)."
    exit 1
  fi
fi

# The core must come from its pushed GitHub tag: a local dev archive (file://) would
# build bins nobody else can reproduce, and the tag may not even exist yet.
CORE_ARCHIVE="$(sed -nE 's/^core_archive[[:space:]]*=[[:space:]]*(.*)$/\1/p' platformio.ini | head -1)"
case "$CORE_ARCHIVE" in
  https://github.com/ALLFATHER-BV/meshcomod/archive/refs/tags/*) ;;
  *) echo "ERROR: platformio.ini core_archive is not the GitHub tag URL ($CORE_ARCHIVE)."
     echo "       Push the core tag (scripts/cut-core-tag.sh) and restore the URL first."; exit 1 ;;
esac
# Nor any other package from this machine (the light-sleep framework while it is local).
if grep -nE '^[^;]*(file|symlink):///' platformio.ini; then
  echo "ERROR: platformio.ini uses a local package (above). Publish it and use its URL first."; exit 1
fi

if [ "$MODE" = "beta" ]; then
  # 2b. TEST build: compile all PlatformIO boards (tag + version embedded) into the beta archive + feed.
  # Firmware data (About screen + the app's device info) is derived here, never
  # hand-maintained: the tag, the core version actually pinned in platformio.ini,
  # and today's build date. Every staged binary is verified to carry them below —
  # beta_60 shipped with a stale in-tree default and About read "v1.16.0-touch".
  CORE_VER="$(sed -nE 's/^core_tag[[:space:]]*=[[:space:]]*core-(v[0-9.]+)[[:space:]]*$/\1/p' platformio.ini)"
  [ -n "$CORE_VER" ] || { echo "ERROR: no core-v* pin found in platformio.ini"; exit 1; }
  # The meshcomod release that core IS (core-v1.19.0 = meshcomod v1.19.0): its own
  # companion version string, from the pinned core the last build pulled. About shows
  # "on meshcomod <this>". Falls back to the pin when the core is not fetched yet.
  MC_HDR=".pio/libdeps/LilyGo_TDeck_companion_radio_touch/MeshCore/examples/companion_radio/MyMesh.h"
  MESHCOMOD_VER="$(grep -oE '^#define FIRMWARE_VERSION "v[0-9.]+"' "$MC_HDR" 2>/dev/null | grep -oE 'v[0-9.]+' | head -1)"
  [ -n "$MESHCOMOD_VER" ] || MESHCOMOD_VER="$CORE_VER"
  sed -i '' -E "s/^#define FIRMWARE_CORE_VERSION \"v[0-9.]+\"/#define FIRMWARE_CORE_VERSION \"${MESHCOMOD_VER}\"/" src/MyMesh.h
  # Hyphens, NOT spaces: PLATFORMIO_BUILD_FLAGS is whitespace-split, so a date
  # like "10 Aug 2026" tears the flag string apart and every -D after it is lost
  # — including the release tag, which is how a build silently ships untagged.
  BUILD_DATE="$(date '+%d-%b-%Y')"
  echo "firmware data: tag=$TAG core=$CORE_VER meshcomod=$MESHCOMOD_VER date=$BUILD_DATE"
  export PLATFORMIO_BUILD_FLAGS="-DFIRMWARE_RELEASE_TAG='\"${TAG}\"' -DFIRMWARE_VERSION='\"wadamesh ${TAG}\"' -DFIRMWARE_BUILD_DATE='\"${BUILD_DATE}\"' -DFIRMWARE_CORE_VERSION='\"${MESHCOMOD_VER}\"'"
  # Keep the in-tree default (what DEV flashes show) in step with the pinned core,
  # so a bench build never reports a version the firmware no longer is.
  sed -i '' -E "s/^#define FIRMWARE_VERSION \"v[0-9.]+-touch\"/#define FIRMWARE_VERSION \"${MESHCOMOD_VER}-touch\"/" src/MyMesh.h
  git diff --quiet src/MyMesh.h || echo "note: refreshed the dev FIRMWARE_VERSION default in src/MyMesh.h -> ${CORE_VER}-touch (commit it)"
  for pair in $ENVS; do
    env="${pair%%:*}"; name="${pair##*:}"
    "$PIO" run -t mergebin -e "$env"
    cp ".pio/build/$env/firmware.bin"        "$ARCH/$TAG/$name.bin"
    cp ".pio/build/$env/firmware-merged.bin" "$ARCH/$TAG/$name-merged.bin"
    cp ".pio/build/$env/firmware-merged.bin" "$FEED/$name-merged.bin"   # rolling -> flasher (standalone)
    cp ".pio/build/$env/firmware.bin"        "$FEED/$name.bin"          # rolling app image -> Launcher path
    if [ "$name" = "wadamesh-tdeck-pro-v1-1" ]; then
      # beta_85 and earlier identify V1.1 as "tdeck-pro". Keep only the app
      # alias in the archive so OTA works without creating a third matrix board.
      cp ".pio/build/$env/firmware.bin"        "$ARCH/$TAG/wadamesh-tdeck-pro.bin"
      cp ".pio/build/$env/firmware.bin"        "$FEED/wadamesh-tdeck-pro.bin"
      cp ".pio/build/$env/firmware-merged.bin" "$FEED/wadamesh-tdeck-pro-merged.bin"
    fi
  done
  # 2c. Out-of-band ESP-IDF images (T-Display P4, CrowPanel P4, Tanmatsu standalone),
  #     built and verified by scripts/build/p4-release.sh into out/p4_$TAG. Injected
  #     when present; the tag gate below still fails any image built without $TAG.
  P4_OUT="$ROOT/out/p4_$TAG"
  if ls "$P4_OUT/"*.bin >/dev/null 2>&1; then
    for f in "$P4_OUT/"*.bin; do
      cp "$f" "$ARCH/$TAG/"
      cp "$f" "$FEED/"
    done
    echo "injected $(ls "$P4_OUT/"*-merged.bin | wc -l | tr -d ' ') ESP-IDF image(s) from ${P4_OUT#$ROOT/}"
  else
    echo "note: no ${P4_OUT#$ROOT/} - the ESP-IDF boards (P4, Tanmatsu) are not in this beta"
    echo "      (run scripts/build/p4-release.sh $TAG first, or inject them by hand)"
  fi
  # 2d. The M5Stack Cardputer Zero (a Linux program, not a firmware image): the
  #     wadamesh-zero.tar.gz archive scripts/build/zero-release.sh built and checked
  #     for $TAG into out/zero_$TAG. Not web-flashable, so no manifest; the site links
  #     the archive in the feed. The GitHub release attaches it with the bins.
  #     The .deb (wadamesh_<N>_arm64.deb, also what goes to the CardputerZero app
  #     store) keeps its versioned name in the archive and is wadamesh_arm64.deb in
  #     the feed, so the site's link does not change from one beta to the next.
  ZERO_OUT="$ROOT/out/zero_$TAG"
  if [ -f "$ZERO_OUT/wadamesh-zero.tar.gz" ]; then
    for f in wadamesh-zero.tar.gz wadamesh-zero.tar.gz.sha256; do
      cp "$ZERO_OUT/$f" "$ARCH/$TAG/"
      cp "$ZERO_OUT/$f" "$FEED/"
    done
    ZDEB="wadamesh_${TAG#beta_}_arm64.deb"
    if [ -f "$ZERO_OUT/$ZDEB" ]; then
      cp "$ZERO_OUT/$ZDEB" "$ZERO_OUT/$ZDEB.sha256" "$ARCH/$TAG/"
      cp "$ZERO_OUT/$ZDEB" "$FEED/wadamesh_arm64.deb"
      (cd "$FEED" && shasum -a 256 wadamesh_arm64.deb > wadamesh_arm64.deb.sha256)
    else
      echo "note: no $ZDEB in ${ZERO_OUT#$ROOT/} - the Cardputer Zero ships without its .deb"
    fi
    echo "injected the Cardputer Zero archive from ${ZERO_OUT#$ROOT/}"
  else
    echo "note: no ${ZERO_OUT#$ROOT/} - the Cardputer Zero is not in this beta"
    echo "      (run scripts/build/zero-release.sh $TAG first)"
  fi
else
  # 2s. STABLE promotion: NO rebuild — copy the already-tested beta bins so what
  #     ships to stable is byte-for-byte what the community tested.
  #
  # What the testers actually said, before promoting on their behalf. This never
  # blocks: a board nobody owns can never go green, and some promotes are made on
  # other evidence. It exists so the promote is a decision rather than a habit.
  "$(dirname "$0")/build/matrix-check.sh" "$TAG" || true
  SRC="$OUT/releases/BETA/$TAG"
  if [ ! -d "$SRC" ] || ! ls "$SRC/"*.bin >/dev/null 2>&1; then
    # beta_20 + any pre-channel build already lives under releases/TOUCH/<tag>/.
    if ls "$ARCH/$TAG/"*.bin >/dev/null 2>&1; then
      SRC="$ARCH/$TAG"; echo "note: $TAG not in releases/BETA — promoting from existing $ARCH/$TAG"
    else
      echo "ERROR: no built bins for $TAG (expected $OUT/releases/BETA/$TAG). Cut the beta first."; exit 1
    fi
  fi
  for pair in $ENVS; do
    name="${pair##*:}"
    # A board added after this tag was cut has no bins to promote. Skip it
    # instead of aborting the whole promotion (set -e), and say so.
    if [ ! -f "$SRC/$name-merged.bin" ]; then
      echo "note: $name has no $TAG build (board added later) — not in this stable set"
      continue
    fi
    cp "$SRC/$name.bin"        "$ARCH/$TAG/$name.bin"
    cp "$SRC/$name-merged.bin" "$ARCH/$TAG/$name-merged.bin"
    cp "$SRC/$name-merged.bin" "$FEED/$name-merged.bin"
    cp "$SRC/$name.bin"        "$FEED/$name.bin"
    if [ "$name" = "wadamesh-tdeck-pro-v1-1" ]; then
      cp "$SRC/$name.bin"        "$ARCH/$TAG/wadamesh-tdeck-pro.bin"
      cp "$SRC/$name.bin"        "$FEED/wadamesh-tdeck-pro.bin"
      cp "$SRC/$name-merged.bin" "$FEED/wadamesh-tdeck-pro-merged.bin"
    fi
  done
  echo "promoted $TAG bins  $SRC -> $ARCH/$TAG (+ $FEED)"
fi

# 3. Regenerate this channel's update-check listing (firmware scans the body for
#    the highest beta_<N>). JSON array of dir names — GitHub-contents shape.
python3 - "$ARCH" > "$ARCH/index.json" <<'PY'
import os, sys, json
rel = sys.argv[1]
betas = sorted(d for d in os.listdir(rel)
               if d.startswith("beta_") and os.path.isdir(os.path.join(rel, d)))
print(json.dumps([{"name": b, "type": "dir"} for b in betas], indent=2))
PY
echo "listing ($MODE): $(python3 -c 'import json,sys;print(", ".join(x["name"] for x in json.load(open(sys.argv[1]))))' "$ARCH/index.json")"

# 3a2. FIRMWARE DATA GATE — every staged app image must carry this tag, or the
#      release ships binaries whose About screen / update check disagree with the
#      release they are published under. Covers the out-of-band IDF boards
#      (T-Display P4, CrowPanel P4, Tanmatsu) too: they are injected into $ARCH/$TAG before this runs, so
#      forgetting to rebuild them with WADA_FW_TAG fails here instead of shipping.
missing=""
for f in "$ARCH/$TAG"/*.bin; do
  case "$f" in *-merged.bin) continue;; esac      # merged images embed the same app
  # grep -c, not grep -q: this script runs under `set -o pipefail`, and grep -q
  # exits at the first match, which SIGPIPEs `strings` and makes the whole
  # pipeline "fail" — reporting every image as untagged even when it is fine.
  n="$(strings "$f" | grep -c "$TAG" || true)"
  [ "${n:-0}" -gt 0 ] || missing="$missing $(basename "$f")"
  # ... and the meshcomod release About names as the core (test builds set it above).
  if [ -n "${MESHCOMOD_VER:-}" ]; then
    n="$(strings "$f" | grep -c "$MESHCOMOD_VER" || true)"
    [ "${n:-0}" -gt 0 ] || missing="$missing $(basename "$f")(no meshcomod $MESHCOMOD_VER)"
  fi
done
if [ -n "$missing" ]; then
  echo "ERROR: these staged images do not embed $TAG:$missing"
  echo "       rebuild them with the tag (S3: release.sh does it; P4: WADA_FW_TAG=$TAG ./build.sh build)"
  exit 1
fi
echo "firmware data verified: every staged image embeds $TAG"

# 3b. Web-flasher metadata for THIS channel (version.json + manifests -> the channel feed).
python3 "$ROOT/scripts/build/gen-flasher-meta.py" "$TAG" "$FEED" "$ROOT/release-notes/$TAG.txt" "$MODE"

# 3c. Mesh America Configurator provider catalog — STABLE only (it is a public
#     flasher catalog served live from raw.githubusercontent main; test builds
#     must not bump it). Points at the immutable releases/TOUCH/$TAG bins.
if [ "$MODE" = "stable" ]; then
  CATALOG="$ROOT/deploy/meshamerica-catalog.json"
  python3 "$ROOT/deploy/gen-meshamerica-catalog.py" "$TAG" > "$CATALOG.tmp" && mv "$CATALOG.tmp" "$CATALOG"
  mkdir -p "$OUT/meshamerica" && cp "$CATALOG" "$OUT/meshamerica/catalog.json"
  if git -C "$ROOT" diff --quiet -- "$CATALOG"; then
    echo "Mesh America catalog already current for $TAG"
  elif [ "$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null)" = "main" ]; then
    if git -C "$ROOT" commit -q -m "chore: refresh Mesh America catalog for $TAG" -- "$CATALOG" \
         && git -C "$ROOT" push origin HEAD:main; then
      echo "Mesh America catalog refreshed + pushed to main ($TAG)"
    else
      echo "WARN: Mesh America catalog commit/push failed — push deploy/meshamerica-catalog.json to main by hand"
    fi
  else
    echo "NOTE: regenerated $CATALOG for $TAG but not on 'main' — commit + push it to main."
  fi
fi

# 4. Publish to the VPS (Cloudflare caches at the edge).
if [ -n "$DEST" ]; then
  # Same exclusion on the way out, so a stale apps/ left in out/ by an older
  # checkout cannot clobber the store either. The firmware release never
  # publishes the store; deploy-apps.sh does, and only that.
  rsync -av --exclude 'apps/' "$OUT/" "$DEST:$DEST_PATH/"
  echo "published $TAG ($MODE) -> $DEST:$DEST_PATH"
else
  echo "WADAMESH_VPS not set — built + staged in $ARCH/$TAG + $FEED only (no publish)."
fi
