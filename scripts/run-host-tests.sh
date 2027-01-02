#!/usr/bin/env bash
# Build and run every host test in test/.
#
# These are plain g++ binaries, no framework: each file documents its own build
# line in a comment and is compiled standalone. That is cheap and fast, but it
# also means nothing ever ran them all together -- so test_touch_prefs_schema
# sat broken for two schema versions (v64 appended two fields and its sums were
# not updated) without anyone noticing. A static_assert that does not compile is
# not a guard, and that particular one exists to catch the mid-struct insert
# that poisoned beta_44 and beta_57. One command, run it before a release.
#
# Usage: scripts/run-host-tests.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
CXX="${CXX:-g++}"
STD="-std=c++17"
OUT="${TMPDIR:-/tmp}/wada-host-tests"
mkdir -p "$OUT"

# Tests needing more than `-I src`. Anything not listed builds with the default.
extra_flags() {
  case "$1" in
    # Its subject is a board variant header, not shared src/.
    test_crowpanel_sd_codec) echo "-I variants/crowpanel_35" ;;
    # Compiles the real KeyboardLayouts.cpp against a minimal LVGL stub.
    test_kb_p4_remap) echo "-I test/lvgl_stub -I src/ui-touch" ;;
    test_m9_keyboard) echo "-I test/m9_keyboard_fakes" ;;
    test_m9_board) echo "-DM9_HOST_TEST=1 -DESP32 -DHAS_THINKNODE_M9=1 -DHAS_M9_COMPASS=1 -DHAS_M9_IMU=1 -DHAS_M9_KEYBOARD=1 -DPIN_PERIPH_POWER=18 -DPIN_TFT_BL_EN=17 -DPIN_USB_5V_SENSE=1 -DPIN_CHG_DONE=8 -DPIN_KB_WAKEUP=12 -DTHINKNODE_M9_BUZZER_PIN=9 -DPIN_KEY_LED=46 -DPIN_VBAT_READ=13 -DPIN_TFT_CS=16 -DP_LORA_NSS=39 -DPIN_SD_CS=48 -DP_LORA_SCLK=40 -DP_LORA_MISO=38 -DP_LORA_MOSI=47 -DPIN_GPS_STANDBY=10 -DPIN_GPS_EN=11 -DPIN_GPS_RESET=5 -DPIN_GPS_RX=3 -DPIN_GPS_TX=2 -I test/m9_hw_fakes -I variants/thinknode_m9 variants/thinknode_m9/M9Board.cpp variants/thinknode_m9/M9Compass.cpp variants/thinknode_m9/M9Imu.cpp" ;;
    test_time_zones) echo "-I test/clock_floor_fakes" ;;
    # Its subject lives in the T-Display P4 IDF component, not in src/.
    test_c6_link_health) echo "-I tdisplay_p4/components/c6_at" ;;
    # The T-LoRa Pager chip drivers, compiled from variants/ against fake chips.
    test_pager_power|test_pager_haptics|test_pager_imu) echo "-I test/pager_hw_fakes" ;;
    test_pager_radio_probe) echo "-I variants/lilygo_tlora_pager" ;;   # #884 unified Pager radio detection
    test_pager_radio_spi_probe) echo "-I test/pager_radio_fakes -I variants/lilygo_tlora_pager" ;;
    test_indicator_expander|test_indicator_dio1) echo "-I variants/sensecap_indicator" ;;
    # The reader is a .cpp of its own; tinfl comes from the web build's miniz.
    test_pmtiles) echo "-I src/ui-touch -I web/third_party/miniz src/ui-touch/PmTiles.cpp web/third_party/miniz/miniz_tinfl.c" ;;
    # The firmware's own FatFs (exFAT on) under the archive reader, compiled as C.
    test_pmtiles_card) echo "-I test/fatfs_fakes -I arch/esp32/fatfs_exfat/src -I src/ui-touch -DCAP_MAP_PMTILES=1 src/ui-touch/PmTilesCard.cpp" ;;   # FatFs objects from prep
    test_emoji_deflated) echo "-I test/emoji_fakes -I $OUT/gen -I src/ui-touch" ;;
    test_lua_json) echo "-I lib/lua/src" ;;   # wada.json runs against the real Lua (objects from prep)
    test_tdeck_keyboard_detect) echo "-I test/tdeck_keyboard_fakes" ;;
    test_keyboard_layouts_hw) echo "-I test/kb_layouts_fakes" ;;   # LVGL names only
    test_clock_floor) echo "-I test/clock_hw_fakes" ;;   # a settable hardware clock
    test_p4_haptic) echo "-I test/p4_haptic_fakes" ;;       # an AW86224 register model
    # The real WadaNmeaLocationProvider.h over a fake UART / MicroNMEA; the prefs
    # header it includes only declares its functions under ESP32.
    test_gps_baud_probe) echo "-DESP32 -I test/gps_probe_fakes" ;;
    # Same provider; a receiver that reports the true UTC time (its own MicroNMEA/RTClib/UART).
    test_gps_time_sync) echo "-DESP32 -I test/gps_time_fakes -I test/gps_probe_fakes" ;;
    test_spell) echo "src/ui-touch/spell.cpp" ;;
    # The real DataStore.cpp over a fake filesystem that can cut power mid-save (#1034).
    test_datastore_lists) echo "-DESP32 -I test/datastore_fakes src/DataStore.cpp" ;;
    *) echo "" ;;
  esac
}

# Libraries a test links, placed after its source so GNU ld resolves them too.
link_flags() {
  case "$1" in
    test_emoji_deflated) echo "-lz" ;;
    test_lua_json) echo "$OUT/lua/"'*.o' ;;
    test_pmtiles_card) echo "$OUT/fatfs/"'*.o' ;;
    *) echo "" ;;
  esac
}

# Generated inputs a test compiles against (written under $OUT, never into the tree).
prep() {
  case "$1" in
    test_emoji_deflated)
      mkdir -p "$OUT/gen" &&
        python3 scripts/build/gen-emoji-deflated.py src/ui-touch/emoji_data.c "$OUT/gen/emoji_deflated.h" ;;
    test_pmtiles_card)
      # The vendored exFAT FatFs as C objects: Apple clang refuses -std=c++17 next to
      # "-x c" on one command line, so the C sources are compiled here, on their own.
      rm -rf "$OUT/fatfs" && mkdir -p "$OUT/fatfs" &&
        for c in arch/esp32/fatfs_exfat/src/ff.c arch/esp32/fatfs_exfat/src/ffunicode.c; do
          ${CC:-cc} -c -O1 -w -I test/fatfs_fakes -I arch/esp32/fatfs_exfat/src "$c" -o "$OUT/fatfs/$(basename "$c" .c).o" || return 1
        done ;;
    test_lua_json)
      # The Lua core as C objects, once per run; lua.c and luac.c carry their own main().
      rm -rf "$OUT/lua" && mkdir -p "$OUT/lua" &&
        for c in lib/lua/src/*.c; do
          case "$(basename "$c")" in lua.c|luac.c) continue ;; esac
          ${CC:-cc} -c -O1 -w -I lib/lua/src "$c" -o "$OUT/lua/$(basename "$c" .c).o" || return 1
        done ;;
    *) true ;;
  esac
}

# Not unit tests, with the reason. Kept visible rather than deleted: a silent
# skip list is how a suite quietly stops covering things.
skip_reason() {
  case "$1" in
    test_minimp3_decoder)
      echo "takes an .mp3 path on argv; it is a decoder harness, not a unit test" ;;
    test_pmtiles)
      # Only a fresh checkout lacks it; web/build.sh (or web/fetch-deps.sh) fetches it.
      [ -f web/third_party/miniz/miniz_tinfl.c ] || echo "needs web/third_party/miniz: run web/fetch-deps.sh" ;;
    test_reader_content)
      # Fixing this means lifting ReaderContent out of UITask.cpp, which is a
      # refactor of a 60k-line file, not a test change. Left failing-by-design
      # and named, so it is a known gap rather than a mystery.
      echo "subject (ReaderContent::htmlToText) is defined inside UITask.cpp, which cannot build on the host" ;;
    *) echo "" ;;
  esac
}

pass=0; fail=0; skip=0; failed=""
for t in test/test_*.cpp; do
  n="$(basename "$t" .cpp)"
  reason="$(skip_reason "$n")"
  if [ -n "$reason" ]; then
    printf 'SKIP  %-34s %s\n' "$n" "$reason"; skip=$((skip+1)); continue
  fi
  # shellcheck disable=SC2046
  if ! { prep "$n" && $CXX $STD -I src $(extra_flags "$n") -o "$OUT/$n" "$t" $(link_flags "$n"); } \
       > "$OUT/$n.build" 2>&1; then
    printf 'BUILD %-34s %s\n' "$n" "see $OUT/$n.build"
    grep -m2 -E 'error:|Undefined' "$OUT/$n.build" | sed 's/^/        /'
    failed="$failed $n"; fail=$((fail+1)); continue
  fi
  if ! "$OUT/$n" > "$OUT/$n.run" 2>&1; then
    printf 'FAIL  %-34s %s\n' "$n" "see $OUT/$n.run"
    tail -3 "$OUT/$n.run" | sed 's/^/        /'
    failed="$failed $n"; fail=$((fail+1)); continue
  fi
  printf 'ok    %s\n' "$n"
  pass=$((pass+1))
done

echo
echo "pass=$pass fail=$fail skip=$skip"
[ "$fail" -eq 0 ] || { echo "failing:$failed"; exit 1; }
