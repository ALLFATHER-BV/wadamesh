# SPDX-License-Identifier: GPL-3.0-or-later
# wadamesh-node (experimental, #984): wadamesh's own companion node (src/MyMesh.cpp,
# src/DataStore.cpp and the MeshCore core they run on) as a native Linux / macOS daemon
# that serves the companion protocol over TCP, as MeshCoreRPI does for the front ends.
#
#   web/fetch-deps.sh
#   cmake -S web/node -B build-node -G Ninja && cmake --build build-node
#   python3 web/node/test/test_node.py build-node/wadamesh-node
#
# The sources are the ones the firmware and the host build use: the MeshCore core at the
# platformio.ini pin, rweather/Crypto and densaugeo/base64, all fetched by web/fetch-deps.sh, and the
# Arduino / ESP-IDF surface of web/compat (its ESP32 code paths are the device's).
cmake_minimum_required(VERSION 3.20)
project(wadamesh_node C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE RelWithDebInfo)
endif()

set(NODE ${CMAKE_CURRENT_SOURCE_DIR})
get_filename_component(WEB "${NODE}/.." ABSOLUTE)
get_filename_component(REPO "${WEB}/.." ABSOLUTE)
set(TP     ${WEB}/third_party)
set(SRC    ${REPO}/src)
set(CORE   ${TP}/meshcore/src)
set(CRYPTO ${TP}/arduinolibs/libraries/Crypto)
set(COMPAT ${WEB}/compat)

if(NOT EXISTS ${CORE}/Mesh.h OR NOT EXISTS ${CRYPTO}/Ed25519.h OR NOT EXISTS ${TP}/ArduinoJson/src/ArduinoJson.h
   OR NOT EXISTS ${TP}/base64/src/base64.hpp)
  message(FATAL_ERROR "third-party sources missing: run web/fetch-deps.sh")
endif()
find_package(Python3 REQUIRED COMPONENTS Interpreter)
find_package(Threads REQUIRED)

# The firmware builds patch the fetched core before compiling it (platformio.ini
# extra_scripts); the node compiles a patched copy, so web/third_party stays as fetched.
set(PATCHED ${CMAKE_CURRENT_BINARY_DIR}/patched)
file(MAKE_DIRECTORY ${PATCHED})
configure_file(${CORE}/helpers/BaseChatMesh.cpp ${PATCHED}/BaseChatMesh.cpp COPYONLY)
execute_process(
  COMMAND ${Python3_EXECUTABLE} ${REPO}/scripts/build/patch_meshcore_txt_timestamp.py --patch-file ${PATCHED}/BaseChatMesh.cpp
  RESULT_VARIABLE _patch_rc OUTPUT_QUIET)
if(NOT _patch_rc EQUAL 0)
  message(FATAL_ERROR "patch_meshcore_txt_timestamp.py failed on the fetched core")
endif()

# What the firmware's companion is built with, less the device's hardware.
set(NODE_DEFS
  WADA_NODE=1                # the daemon build: no UI, no on-device transports (src/ guards)
  ESP32=1                    # the device code paths; web/compat backs them
  ARDUINO=10819
  WADAMESH_FORK_BUILD=1
  MAX_CONTACTS=500           # as MeshCoreRPI's companion and the host front ends
  MAX_GROUP_CHANNELS=40      # as every touch board
  ENABLE_ADVERT_ON_BOOT=0
  ENABLE_PRIVATE_KEY_IMPORT=1
  ENABLE_PRIVATE_KEY_EXPORT=1
  ADMIN_PASSWORD=\"password\"
  MAX_LORA_TX_POWER=22       # SX1262
  NDEBUG
)

add_library(node_platform STATIC
  # rweather/Crypto: what the core's Identity / Utils use
  ${CRYPTO}/Crypto.cpp ${CRYPTO}/Hash.cpp ${CRYPTO}/SHA256.cpp ${CRYPTO}/SHA512.cpp
  ${CRYPTO}/BlockCipher.cpp ${CRYPTO}/AESCommon.cpp ${CRYPTO}/AES128.cpp ${CRYPTO}/AES192.cpp ${CRYPTO}/AES256.cpp
  ${CRYPTO}/Ed25519.cpp ${CRYPTO}/Curve25519.cpp ${CRYPTO}/BigNumberUtil.cpp
  ${TP}/CayenneLPP/src/CayenneLPP.cpp
  # the String/Print/Stream/FS layer of arduino-esp32 2.0.17 (web/compat/arduino, unmodified)
  ${COMPAT}/arduino/WString.cpp ${COMPAT}/arduino/Print.cpp ${COMPAT}/arduino/Stream.cpp
  ${COMPAT}/arduino/StreamString.cpp ${COMPAT}/arduino/stdlib_noniso.c ${COMPAT}/arduino/IPAddress.cpp
  ${COMPAT}/arduino/FS.cpp ${COMPAT}/arduino/vfs_api.cpp
  # millis / RNG / timers, SPIFFS-LittleFS-SD under the data dir, NVS, FreeRTOS on threads
  ${COMPAT}/src/arduino_host.cpp ${COMPAT}/src/fs_host.cpp ${COMPAT}/src/prefs_host.cpp
  ${COMPAT}/src/freertos_host.cpp ${COMPAT}/src/crypto_rng_host.cpp ${COMPAT}/src/base64_host.cpp
)
target_include_directories(node_platform PUBLIC ${COMPAT} ${COMPAT}/arduino ${CRYPTO}
                           ${TP}/CayenneLPP/src ${TP}/ArduinoJson/src ${TP}/base64/src)
target_compile_definitions(node_platform PUBLIC ${NODE_DEFS})
target_compile_options(node_platform PRIVATE -w)
target_link_libraries(node_platform PUBLIC Threads::Threads)

# The MeshCore core: the mesh itself, as the firmware compiles it.
file(GLOB ED25519_SRCS ${TP}/meshcore/lib/ed25519/*.c)
add_library(node_core STATIC
  ${CORE}/Dispatcher.cpp ${CORE}/Mesh.cpp ${CORE}/Packet.cpp ${CORE}/Identity.cpp ${CORE}/Utils.cpp
  ${PATCHED}/BaseChatMesh.cpp
  ${CORE}/helpers/StaticPoolPacketManager.cpp ${CORE}/helpers/AdvertDataHelpers.cpp
  ${CORE}/helpers/TxtDataHelpers.cpp ${CORE}/helpers/IdentityStore.cpp
  ${CORE}/helpers/TransportKeyStore.cpp ${CORE}/helpers/RegionMap.cpp
  ${ED25519_SRCS})
# ${NODE} first: <target.h> is the node's.
target_include_directories(node_core PUBLIC ${NODE} ${CORE} ${TP}/meshcore/lib/ed25519)
target_link_libraries(node_core PUBLIC node_platform)
target_compile_options(node_core PRIVATE -w)

set(NODE_SRCS
  ${SRC}/MyMesh.cpp
  ${SRC}/DataStore.cpp
  ${NODE}/main_node.cpp
  ${NODE}/NodeTarget.cpp
  ${NODE}/SimRadio.cpp
  ${NODE}/LinuxTcpSerialInterface.cpp
  ${NODE}/node_time.c
)
# The Cap LoRa-1262 driver (spidev + sysfs GPIO) is Linux's.
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  list(APPEND NODE_SRCS ${NODE}/SX1262LinuxRadio.cpp)
  set(NODE_HAS_SX1262 1)
else()
  set(NODE_HAS_SX1262 0)
endif()
add_executable(wadamesh-node ${NODE_SRCS})
target_include_directories(wadamesh-node PRIVATE ${SRC} ${REPO}/include)
target_compile_definitions(wadamesh-node PRIVATE NODE_HAS_SX1262=${NODE_HAS_SX1262}
                           settimeofday=wada_node_settimeofday)   # node_time.c
target_link_libraries(wadamesh-node PRIVATE node_core)
# src/ is warning-clean under the firmware's GCC flags, not under every host compiler; and
# its {}-initialisers of uint32_t from millis() narrow where unsigned long is 64 bits.
set_source_files_properties(${SRC}/MyMesh.cpp ${SRC}/DataStore.cpp PROPERTIES COMPILE_OPTIONS "-w;-Wno-narrowing;-fno-strict-aliasing")
