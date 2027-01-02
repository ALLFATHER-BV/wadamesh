# SPDX-License-Identifier: GPL-3.0-or-later
# wadamesh in the browser: the real touch UI (src/ui-touch) built for a host OS.
#
#   web/build.sh host   -> build-host/wadamesh-host  (native, SDL2 window)
#   web/build.sh web    -> build-web/wadamesh.{js,wasm} + dist/ (Emscripten, same CMake via emcmake)
#
# Layout (see WEB_BUILD.md at the repo root):
#   third_party/  pinned sources fetched by fetch-deps.sh (gitignored)
#   compat/       Arduino / ESP-IDF / FreeRTOS surface on a host OS
#   mesh/         MyMesh stand-in (the UI's compile-time contract) + backends
#   platform/     SDL2 display/input, the "web" board globals, main()
cmake_minimum_required(VERSION 3.20)
project(wadamesh_web C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE RelWithDebInfo)
endif()

set(WEB  ${CMAKE_CURRENT_SOURCE_DIR})
get_filename_component(REPO "${WEB}/.." ABSOLUTE)
set(TP   ${WEB}/third_party)
set(SRC  ${REPO}/src)
set(UI   ${SRC}/ui-touch)
set(CORE ${TP}/meshcore/src)

if(NOT EXISTS ${CORE}/Mesh.h OR NOT EXISTS ${TP}/lvgl/lvgl.h)
  message(FATAL_ERROR "third-party sources missing: run web/fetch-deps.sh")
endif()

# ---- defines every translation unit sees -------------------------------------
set(WADA_COMMON_DEFS
  WADA_WEB=1                 # the board macro (src/ui-touch/device_caps.h)
  ARDUINO=10819              # "an Arduino API is present" (libraries test it)
  LV_CONF_INCLUDE_SIMPLE=1
  LV_CONF_PATH=lv_conf.h
  LV_MEMCPY_MEMSET_STD=1     # as every touch env in platformio.ini
)
set(WADA_COMPAT_INC ${WEB}/compat ${WEB}/compat/arduino)

# ---- the browser build (Emscripten) -------------------------------------------------
# Every object is compiled with -pthread (shared wasm memory: the UI's background
# FreeRTOS tasks are pthreads, compat/src/freertos_host.cpp); LVGL + the UI loop stay on
# the browser main thread (platform/web_main.cpp). See WEB_BUILD.md, "Phase 2".
if(EMSCRIPTEN)
  # Release = the deploy: WADA_WEB_OPT (-O2 by default; -Os trades ~speed for size),
  # no debug info. RelWithDebInfo = the debug variant (-O2 -g, runtime assertions).
  set(WADA_WEB_OPT "-O2" CACHE STRING "optimisation level of the release web build")
  foreach(_lang C CXX)
    set(CMAKE_${_lang}_FLAGS_RELEASE "${WADA_WEB_OPT} -DNDEBUG")
    set(CMAKE_${_lang}_FLAGS_RELWITHDEBINFO "-O2 -g -DNDEBUG")
  endforeach()
  set(CMAKE_EXE_LINKER_FLAGS_RELEASE "${WADA_WEB_OPT}")
  set(CMAKE_EXE_LINKER_FLAGS_RELWITHDEBINFO "-O2 -g")
  # WADA_NO_THREADS: the variant for a page that is not cross-origin isolated (the
  # http copy: no SharedArrayBuffer, so no pthreads). The FreeRTOS tasks become
  # cooperative fibers (compat/src/freertos_coop.cpp, Asyncify); web/build.sh web-nothreads.
  option(WADA_NO_THREADS "browser build without pthreads (cooperative tasks)" OFF)
  if(WADA_NO_THREADS)
    list(APPEND WADA_COMMON_DEFS WADA_NO_THREADS=1)
  else()
    add_compile_options(-pthread)
  endif()
  list(APPEND WADA_COMMON_DEFS WADA_DEFAULT_DATA_DIR="/data")   # the IDBFS mount (shell/wadamesh.js)
endif()

# ---- LVGL 8.4 (same lv_conf.h as the firmware: include/lv_conf.h) ----------------
file(GLOB_RECURSE LVGL_SRCS CONFIGURE_DEPENDS ${TP}/lvgl/src/*.c)
add_library(wada_lvgl STATIC ${LVGL_SRCS})
target_include_directories(wada_lvgl PUBLIC ${REPO}/include ${TP}/lvgl ${TP} PRIVATE ${WADA_COMPAT_INC})
target_compile_definitions(wada_lvgl PUBLIC ${WADA_COMMON_DEFS})
target_compile_options(wada_lvgl PRIVATE -w -O2)

# ---- Lua 5.4 (lib/lua, as the firmware) ------------------------------------------
file(GLOB LUA_SRCS ${REPO}/lib/lua/src/*.c)
list(FILTER LUA_SRCS EXCLUDE REGEX "/(lua|luac)\\.c$")
add_library(wada_lua STATIC ${LUA_SRCS})
target_include_directories(wada_lua PUBLIC ${REPO}/lib/lua/src)
target_compile_options(wada_lua PRIVATE -w)

# ---- third-party libraries (no ESP32 define: their portable code paths) ----------
set(CRYPTO ${TP}/arduinolibs/libraries/Crypto)
add_library(wada_thirdparty STATIC
  ${CRYPTO}/Crypto.cpp ${CRYPTO}/Hash.cpp ${CRYPTO}/SHA256.cpp ${CRYPTO}/SHA512.cpp
  ${CRYPTO}/BlockCipher.cpp ${CRYPTO}/AESCommon.cpp ${CRYPTO}/AES128.cpp ${CRYPTO}/AES192.cpp ${CRYPTO}/AES256.cpp
  ${CRYPTO}/Ed25519.cpp ${CRYPTO}/Curve25519.cpp ${CRYPTO}/BigNumberUtil.cpp ${CRYPTO}/SHA3.cpp ${CRYPTO}/KeccakCore.cpp
  # AES-GCM: the MQTT bridge's sealed payloads (compat/src/gcm_host.cpp, mbedtls/gcm.h)
  ${CRYPTO}/Cipher.cpp ${CRYPTO}/AuthenticatedCipher.cpp ${CRYPTO}/GCM.cpp ${CRYPTO}/GHASH.cpp ${CRYPTO}/GF128.cpp
  ${TP}/CayenneLPP/src/CayenneLPP.cpp
  ${TP}/miniz/miniz.c ${TP}/miniz/miniz_tinfl.c ${TP}/miniz/miniz_tdef.c   # ROM tinfl stand-in + the PNG writer
  # the String/Print/Stream/FS layer of arduino-esp32 2.0.17, unmodified
  ${WEB}/compat/arduino/WString.cpp ${WEB}/compat/arduino/Print.cpp ${WEB}/compat/arduino/Stream.cpp
  ${WEB}/compat/arduino/StreamString.cpp ${WEB}/compat/arduino/stdlib_noniso.c ${WEB}/compat/arduino/IPAddress.cpp
  ${WEB}/compat/arduino/FS.cpp ${WEB}/compat/arduino/vfs_api.cpp
)
target_include_directories(wada_thirdparty PUBLIC ${WADA_COMPAT_INC} ${CRYPTO} ${TP}/CayenneLPP/src
                           ${TP}/ArduinoJson/src ${TP}/miniz)
target_compile_definitions(wada_thirdparty PUBLIC ${WADA_COMMON_DEFS})
target_compile_options(wada_thirdparty PRIVATE -w)
if(EMSCRIPTEN)
  # vfs_api.cpp's mkdir mode; musl only defines it under _GNU_SOURCE / _BSD_SOURCE.
  target_compile_definitions(wada_thirdparty PRIVATE ACCESSPERMS=0777)
endif()

# ---- MeshCore core: only the plain-data / crypto parts the UI touches ------------
# (No Dispatcher/Mesh/BaseChatMesh .cpp: the mesh is the stand-in in mesh/.)
file(GLOB ED25519_SRCS ${TP}/meshcore/lib/ed25519/*.c)
add_library(wada_core STATIC
  ${CORE}/Identity.cpp ${CORE}/Utils.cpp ${CORE}/Packet.cpp
  ${CORE}/helpers/AdvertDataHelpers.cpp ${CORE}/helpers/TxtDataHelpers.cpp
  ${ED25519_SRCS})
target_include_directories(wada_core PUBLIC ${CORE} ${TP}/meshcore/lib/ed25519)
target_link_libraries(wada_core PUBLIC wada_thirdparty)
target_compile_options(wada_core PRIVATE -w)

# ---- the app: the REAL touch UI + the web board ------------------------------------
# Every .cpp/.c in src/ui-touch is compiled (a new UI file joins automatically); only
# files that are another board's driver are excluded, each with its reason.
file(GLOB UI_SRCS CONFIGURE_DEPENDS ${UI}/*.cpp ${UI}/*.c)
set(APP_SRCS
  ${UI_SRCS}
  ${SRC}/LvglPsramAlloc.cpp
  ${SRC}/helpers/TouchDiagTrace.cpp
  ${SRC}/helpers/esp32/TouchPrefsStore.cpp
  ${SRC}/helpers/esp32/SdNvsPrefs.cpp
  ${SRC}/helpers/esp32/WebMirror.cpp
  ${SRC}/helpers/esp32/WifiRuntimeStore.cpp
  ${SRC}/helpers/esp32/MqttBridge.cpp   # the real bridge natively; a no-op in a browser (MQTT_BRIDGE_STUB)
  ${SRC}/helpers/ui/UIColorPalette.cpp
  # core helpers whose file layer is fs::FS (needs the ESP32 define, so they build with the app)
  ${CORE}/helpers/RegionMap.cpp
  ${CORE}/helpers/TransportKeyStore.cpp
  ${CORE}/helpers/IdentityStore.cpp
)
file(GLOB WEB_SRCS CONFIGURE_DEPENDS ${WEB}/compat/src/*.cpp ${WEB}/mesh/*.cpp ${WEB}/platform/*.cpp)
# One front end per target: host_main.cpp (SDL2) natively, web_main.cpp (a <canvas>) in a browser.
if(EMSCRIPTEN)
  list(FILTER WEB_SRCS EXCLUDE REGEX "/platform/host_main\\.cpp$")
else()
  list(FILTER WEB_SRCS EXCLUDE REGEX "/platform/web_main\\.cpp$")
  # The MQTT bridge's client (src/helpers/esp32/MqttBridge.cpp; a page has no sockets, so
  # not in a browser). Built with the app: its callback type follows the ESP32 define.
  if(NOT EXISTS ${TP}/PubSubClient/src/PubSubClient.h)
    message(FATAL_ERROR "PubSubClient missing: run web/fetch-deps.sh")
  endif()
  list(APPEND APP_SRCS ${TP}/PubSubClient/src/PubSubClient.cpp)
endif()

# Version strings: the defaults src/MyMesh.h carries (release.sh refreshes them), so the
# web build's About page names the same firmware as the device build of this commit.
file(STRINGS ${SRC}/MyMesh.h _mm_ver REGEX "^#define FIRMWARE_(VERSION|BUILD_DATE|CORE_VERSION|VER_CODE) ")
set(WADA_VERSION_DEFS "")
foreach(_l IN LISTS _mm_ver)
  string(REGEX REPLACE "^#define (FIRMWARE_[A-Z_]+) +(.*)$" "\\1=\\2" _d "${_l}")
  list(APPEND WADA_VERSION_DEFS "${_d}")
endforeach()
# A release build (scripts/build/zero-release.sh -> web/zero/build.sh): -DWADA_FW_TAG=beta_N
# names the build the way release.sh names the boards' (About, test reports).
set(WADA_FW_TAG "" CACHE STRING "release tag baked in (empty: a dev build)")
if(WADA_FW_TAG)
  list(FILTER WADA_VERSION_DEFS EXCLUDE REGEX "^FIRMWARE_VERSION=")
  list(APPEND WADA_VERSION_DEFS "FIRMWARE_RELEASE_TAG=\"${WADA_FW_TAG}\"" "FIRMWARE_VERSION=\"wadamesh ${WADA_FW_TAG}\"")
endif()

# The map tile server the web board may reach (compat/src/http_host.cpp, wada_http.h):
# the firmware's own default, read from its one definition so the two never drift.
file(STRINGS ${SRC}/helpers/esp32/TouchPrefsStore.cpp _tile_srv REGEX "DEFAULT_TILE_SERVER = \"")
string(REGEX REPLACE ".*DEFAULT_TILE_SERVER = (\"[^\"]+\").*" "\\1" WADA_TILE_SERVER "${_tile_srv}")
if(NOT WADA_TILE_SERVER MATCHES "^\"http://")
  message(FATAL_ERROR "DEFAULT_TILE_SERVER not found (or not http://) in TouchPrefsStore.cpp: ${_tile_srv}")
endif()

# The Store's base (catalogs, app and language files): the URLs are literals in
# UITask.cpp; this fails the configure when they move, so the proxy path never drifts.
file(STRINGS ${UI}/UITask.cpp _store_url REGEX "\"http://firmware\\.wadamesh\\.com/apps/apps\\.json\"")
if(NOT _store_url)
  message(FATAL_ERROR "the Store catalog URL http://firmware.wadamesh.com/apps/apps.json is gone from UITask.cpp: update WADA_STORE_BASE")
endif()
set(WADA_STORE_BASE "\"http://firmware.wadamesh.com/apps\"")

set(WADA_APP_DEFS
  ESP32=1                    # the UI's ESP32 code paths ARE the device code paths; compat/ backs them
  HAS_TOUCH_UI=1
  UI_LVGL=1
  WADAMESH_FORK_BUILD=1
  HAS_CARDKB=1               # the host keyboard drives the UI's external-keyboard path (platform/WebKeyboard.cpp)
  MULTI_TRANSPORT_COMPANION=1   # every touch board builds the multi-transport UI; compat/ stubs the transports
  MAX_CONTACTS=500
  MAX_GROUP_CHANNELS=40
  ENABLE_ADVERT_ON_BOOT=0
  HAS_GPS_MOTION=1           # speed + course from the host's location (platform/WebLocation.cpp wadaGpsMotion)
  WADA_TILE_SERVER=${WADA_TILE_SERVER}
  WADA_STORE_BASE=${WADA_STORE_BASE}
  NDEBUG
)

# WADA_HOST_BOARD=m9: the same host app with the ThinkNode M9's key path compiled in
# (HAS_M9_KEYBOARD: the d-pad, function keys and the M9 Back ladder in handleHwKey)
# instead of the external-keyboard path, so M9 navigation can be scripted headless.
# platform/WebM9Keyboard.cpp feeds the host keys in as the controller's bytes; run it
# with --size 320x240. Off by default: the web board is what ships.
set(WADA_HOST_BOARD "" CACHE STRING "host build flavour: empty = the web board, m9 = ThinkNode M9 keys")
if(WADA_HOST_BOARD STREQUAL "m9")
  list(APPEND WADA_APP_DEFS HAS_M9_KEYBOARD=1)   # the key path only; HAS_THINKNODE_M9 is the hardware
endif()
# WADA_HOST_BOARD=x2: the MeshPager X2's key path (MPX2_KEYS: focus navigation and typing
# with the D-pad on the on-screen keyboard), fed by platform/WebMpx2Keys.cpp. Run it with
# --size 320x240. The host keys are the X2's only input, so the CardKB path is left out.
if(WADA_HOST_BOARD STREQUAL "x2")
  list(APPEND WADA_APP_DEFS MPX2_KEYS=1)
  list(REMOVE_ITEM WADA_APP_DEFS HAS_CARDKB=1)
endif()

# T-LoRa Pager simulator (-DWADA_SIM_PAGER=ON): the host build laid out as the Pager —
# 480x222, no touch, the keyboard + rotary encoder as the only input, the Pager's own
# UI branches (TLORA_PAGER) — so its screens can be reviewed and scripted off-device.
# The Pager's hardware calls land on stubs (sim_pager/SimPager.cpp).
option(WADA_SIM_PAGER "build the host app as a T-LoRa Pager simulator" OFF)
# Cardputer Zero (-DWADA_ZERO=ON): the Pager layout on a Linux framebuffer + evdev keys,
# no SDL (zero/zero_main.cpp replaces host_main.cpp). Implies WADA_SIM_PAGER.
option(WADA_ZERO "build wadamesh-zero for the M5Stack Cardputer Zero (fbdev + evdev)" OFF)
if(WADA_ZERO)
  set(WADA_SIM_PAGER ON)
  list(APPEND WADA_APP_DEFS WADA_ZERO=1)
  list(FILTER WEB_SRCS EXCLUDE REGEX "/platform/host_main\\.cpp$")
  list(APPEND WEB_SRCS ${WEB}/zero/zero_main.cpp ${WEB}/zero/zero_battery.cpp ${WEB}/zero/zero_gps.cpp ${WEB}/zero/zero_hw.cpp ${WEB}/zero/zero_audio.cpp ${WEB}/zero/zero_term.cpp ${WEB}/zero/zero_sys.cpp ${WEB}/zero/zero_phone.cpp ${WEB}/zero/zero_ctl.cpp ${WEB}/zero/zero_settings.cpp ${WEB}/zero/zero_update.cpp ${WEB}/zero/instance_lock.cpp ${SRC}/helpers/CityLocator.cpp)
endif()
if(WADA_SIM_PAGER)
  list(APPEND WADA_APP_DEFS WADA_SIM_PAGER=1 TLORA_PAGER=1 HAS_PAGER_KEYBOARD=1 HAS_PAGER_ENCODER=1)
  list(REMOVE_ITEM WADA_APP_DEFS HAS_CARDKB=1)   # keys arrive through the Pager keyboard's queue
endif()

# wadamesh-gtk (-DWADA_GTK=ON, #980): the same host app with its LVGL screens kept off the
# display, under native GTK3 screens (web/gtk) drawn from src/ui-touch/DesktopBridge.h.
# The Cardputer Zero's HDMI desktop (-DWADA_GTK_ZERO=ON names the board as such), and any
# Linux or macOS desktop with gtkmm-3.0. The fonts: web/gtk/fetch-fonts.sh.
option(WADA_GTK "build wadamesh-gtk, the GTK3 desktop app (gtkmm-3.0)" OFF)
option(WADA_GTK_ZERO "wadamesh-gtk for the Cardputer Zero's HDMI desktop" OFF)
if(WADA_GTK)
  if(EMSCRIPTEN OR WADA_ZERO OR WADA_SIM_PAGER OR WADA_HOST_BOARD)
    message(FATAL_ERROR "WADA_GTK is a build of its own: not with EMSCRIPTEN, WADA_ZERO, WADA_SIM_PAGER or WADA_HOST_BOARD")
  endif()
  if(NOT EXISTS ${TP}/fonts/Montserrat-Medium.ttf OR NOT EXISTS ${TP}/fonts/lucide.ttf)
    message(FATAL_ERROR "the GTK app's fonts are missing: run web/gtk/fetch-fonts.sh")
  endif()
  find_package(PkgConfig REQUIRED)
  pkg_check_modules(GTKMM REQUIRED gtkmm-3.0)
  pkg_check_modules(FONTCONFIG REQUIRED fontconfig)
  list(APPEND WADA_APP_DEFS WADA_GTK=1)
  if(WADA_GTK_ZERO)
    if(NOT CMAKE_SYSTEM_NAME STREQUAL "Linux")
      message(FATAL_ERROR "WADA_GTK_ZERO is the Cardputer Zero's (Linux) build")
    endif()
    # The board's name (platform/WebBoard.h), and the Zero's battery, GPS, sound, city
    # locator, store update check and Wi-Fi / Bluetooth state, as wadamesh-zero has them (only one of the two runs at a time).
    list(APPEND WADA_APP_DEFS WADA_ZERO_DESKTOP=1)
    list(APPEND WEB_SRCS ${WEB}/zero/zero_battery.cpp ${WEB}/zero/zero_gps.cpp ${WEB}/zero/zero_audio.cpp
                         ${WEB}/zero/zero_settings.cpp ${WEB}/zero/zero_update.cpp ${WEB}/zero/zero_hw.cpp
                         ${WEB}/zero/zero_phone.cpp ${SRC}/helpers/CityLocator.cpp)
  endif()
  list(FILTER WEB_SRCS EXCLUDE REGEX "/platform/host_main\\.cpp$")   # web/gtk/main_gtk.cpp is main()
endif()
if(EMSCRIPTEN OR WADA_ZERO OR WADA_GTK)
  set(SDL2_LIBS "")   # the page / the framebuffer is the window: no SDL
else()
  find_package(SDL2 REQUIRED)
  set(SDL2_LIBS SDL2::SDL2)
endif()

add_executable(wadamesh-host ${APP_SRCS} ${WEB_SRCS})
target_include_directories(wadamesh-host PRIVATE
  ${WEB}/mesh ${WEB}/platform     # <target.h> + the MyMesh stand-in
  $<$<STREQUAL:${WADA_HOST_BOARD},m9>:${REPO}/variants/thinknode_m9>   # <M9Keyboard.h>
  $<$<STREQUAL:${WADA_HOST_BOARD},x2>:${REPO}/variants/meshpager_x2>   # <MeshPagerX2Keys.h>
  ${WADA_COMPAT_INC}
  ${SRC} ${UI} ${REPO}/include
  ${CORE}
  ${TP}/ArduinoJson/src
  $<$<NOT:$<BOOL:${EMSCRIPTEN}>>:${TP}/PubSubClient/src>)
target_compile_definitions(wadamesh-host PRIVATE ${WADA_APP_DEFS} ${WADA_VERSION_DEFS})
target_link_libraries(wadamesh-host PRIVATE wada_core wada_lvgl wada_lua wada_thirdparty ${SDL2_LIBS})
if(NOT EMSCRIPTEN)
  # Natively the HTTP hook is libcurl (compat/src/http_host.cpp): http:// and https://,
  # verified against the system's CA store. Debian: libcurl4-openssl-dev.
  find_package(CURL REQUIRED)
  target_link_libraries(wadamesh-host PRIVATE CURL::libcurl)
endif()
if(WADA_SIM_PAGER)
  # The stubs come first so <driver/i2s.h>, "Es8311Codec.h", ... resolve to them.
  target_include_directories(wadamesh-host BEFORE PRIVATE ${WEB}/sim_pager)
  if(WADA_ZERO)
    target_include_directories(wadamesh-host PRIVATE ${WEB}/zero)
  endif()
  target_sources(wadamesh-host PRIVATE ${WEB}/sim_pager/SimPager.cpp ${SRC}/helpers/HardwareRtcClock.cpp ${SRC}/helpers/esp32/WebFileTransfer.cpp)
endif()
if(WADA_GTK_ZERO)
  target_include_directories(wadamesh-host PRIVATE ${WEB}/zero)
endif()
# The UI is warning-clean under the firmware's GCC flags, not under clang -Wall; keep
# the host build readable. Errors are what matter here (they are the drift alarm).
target_compile_options(wadamesh-host PRIVATE -w -fno-strict-aliasing)
if(CMAKE_CXX_COMPILER_ID MATCHES "Clang")
  # 81k-line UITask.cpp: keep clang's bracket-nesting / constexpr limits out of the way.
  target_compile_options(wadamesh-host PRIVATE -fbracket-depth=512)
endif()

if(WADA_GTK)
  # The GTK screens see only plain headers of the app (DesktopBridge.h, the prefs, i18n,
  # the icon codepoints), never the compat layer's Arduino.h: GTK's headers and the
  # app's stay apart, and the GTK sources build with warnings on.
  file(GLOB GTK_SRCS CONFIGURE_DEPENDS ${WEB}/gtk/*.cpp)
  add_library(wada_gtk_ui OBJECT ${GTK_SRCS} ${WEB}/zero/instance_lock.cpp)
  target_include_directories(wada_gtk_ui PRIVATE ${UI} ${SRC}/helpers/esp32 ${WEB}/mesh ${WEB}/platform ${WEB}/zero)
  target_include_directories(wada_gtk_ui SYSTEM PRIVATE ${GTKMM_INCLUDE_DIRS} ${FONTCONFIG_INCLUDE_DIRS})
  target_compile_options(wada_gtk_ui PRIVATE ${GTKMM_CFLAGS_OTHER} ${FONTCONFIG_CFLAGS_OTHER} -Wall -Wno-deprecated-declarations)
  target_compile_definitions(wada_gtk_ui PRIVATE WADA_GTK=1 ${WADA_VERSION_DEFS}
                             $<$<BOOL:${WADA_GTK_ZERO}>:WADA_GTK_ZERO=1>)
  target_sources(wadamesh-host PRIVATE $<TARGET_OBJECTS:wada_gtk_ui>)
  # The full library paths, not the include dirs: those stay off the app's sources. dl:
  # main_gtk.cpp finds Xlib's XSetIOErrorHandler at run time (glibc before 2.34).
  target_link_libraries(wadamesh-host PRIVATE ${GTKMM_LINK_LIBRARIES} ${FONTCONFIG_LINK_LIBRARIES} ${CMAKE_DL_LIBS})
  set_target_properties(wadamesh-host PROPERTIES OUTPUT_NAME wadamesh-gtk)
  # The fonts next to the program (main_gtk.cpp looks there, then in ../share/wadamesh/fonts),
  # with their licenses.
  file(GLOB GTK_FONTS ${TP}/fonts/*.ttf)
  add_custom_command(TARGET wadamesh-host POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory $<TARGET_FILE_DIR:wadamesh-host>/fonts
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${GTK_FONTS} ${WEB}/gtk/FONT_LICENSES.txt
            $<TARGET_FILE_DIR:wadamesh-host>/fonts/)
endif()

if(EMSCRIPTEN)
  # Output: wadamesh.js (loader + pthread worker entry) + wadamesh.wasm. build.sh web
  # copies them next to web/shell/ into web/dist/.
  set_target_properties(wadamesh-host PROPERTIES OUTPUT_NAME wadamesh)
  if(WADA_NO_THREADS)
    set(WADA_THREAD_LINK
      -sASYNCIFY=1                 # fibers: the FreeRTOS tasks on the page's one thread
      -sASYNCIFY_STACK_SIZE=65536)
  else()
    set(WADA_THREAD_LINK
      -pthread
      # Threads the UI starts in the browser: hist_flush (always), tile_fetch, the Reader
      # and the prefs writer on demand. Pre-spawned so pthread_create from the main loop
      # never waits for a Worker to boot; more are created on demand if ever needed.
      -sPTHREAD_POOL_SIZE=6
      -sPTHREAD_POOL_SIZE_STRICT=0
      -sDEFAULT_PTHREAD_STACK_SIZE=262144)   # device tasks ask 6-16 KB; generous for Lua/FatFs-style paths
  endif()
  set(WADA_WEB_LINK
    ${WADA_THREAD_LINK}
    -sSTACK_SIZE=2097152                  # the UI loop's stack (the device's loopTask runs 16-32 KB)
    # Heap: the tour peaks at ~17 MB RSS natively (code included). Start at 64 MB and
    # grow on demand (big histories, Lua apps) up to 1 GB; the growable-heap cost of
    # pthreads only touches JS-side heap reads (one framebuffer upload per frame).
    -sINITIAL_MEMORY=67108864
    -sALLOW_MEMORY_GROWTH=1
    -sMAXIMUM_MEMORY=1073741824
    -sMODULARIZE=1 -sEXPORT_NAME=createWadamesh
    -sENVIRONMENT=web,worker
    -sEXIT_RUNTIME=0
    -lidbfs.js
    -sFETCH=1 -sFETCH_SUPPORT_INDEXEDDB=0   # map tiles: a synchronous same-origin fetch from the tile_fetch pthread
    -sEXPORTED_RUNTIME_METHODS=FS,IDBFS,addRunDependency,removeRunDependency,ccall
    -sEXPORTED_FUNCTIONS=_main,_malloc,_free
  )
  if(CMAKE_BUILD_TYPE STREQUAL "Release")
    list(APPEND WADA_WEB_LINK -sASSERTIONS=0)
  else()
    list(APPEND WADA_WEB_LINK -sASSERTIONS=1 -sSAFE_HEAP=0)
  endif()
  target_link_options(wadamesh-host PRIVATE ${WADA_WEB_LINK})
  # The browser companion transports (Web Serial / Web Bluetooth / WebSocket) are JS
  # glue that shares the module scope; the framing is C++ (web/mesh/BrowserTransport.cpp).
  target_link_options(wadamesh-host PRIVATE "SHELL:--pre-js ${WEB}/mesh/js/companion-transports.js")
  # A --pre-js file is not a source CMake tracks: without this, editing the transports
  # left wadamesh.js stale (the change built "fine" and never shipped).
  set_property(TARGET wadamesh-host APPEND PROPERTY LINK_DEPENDS ${WEB}/mesh/js/companion-transports.js)
endif()
