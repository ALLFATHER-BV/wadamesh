# SPDX-License-Identifier: GPL-3.0-or-later
# MeshCoreRPI's companion, the program that drives the Cap LoRa-1262 for WADAMESH on the
# Cardputer Zero, built from the pinned source web/fetch-deps.sh puts in third_party
# (WADA_COMPANION=1). The sources and defines are its platformio.ini's
# [env:RaspberryPiMC_native_companion]; check them against it when the pin moves.
cmake_minimum_required(VERSION 3.20)
project(raspberrypimc_companion C CXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_EXTENSIONS ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

set(TP ${CMAKE_CURRENT_SOURCE_DIR}/../../third_party)
set(MC ${TP}/MeshCoreRPI)
set(NATIVE ${MC}/host/rpi_native_cli)
set(CRYPTO ${TP}/arduinolibs/libraries/Crypto)
if(NOT EXISTS ${NATIVE}/src/main_companion.cpp)
  message(FATAL_ERROR "MeshCoreRPI's source is missing: run WADA_COMPANION=1 web/fetch-deps.sh")
endif()

file(GLOB ED25519_SRCS ${MC}/lib/ed25519/*.c)
add_executable(raspberrypimc-companion
  ${MC}/src/Packet.cpp ${MC}/src/Dispatcher.cpp ${MC}/src/Mesh.cpp ${MC}/src/Utils.cpp ${MC}/src/Identity.cpp
  ${MC}/src/helpers/StaticPoolPacketManager.cpp ${MC}/src/helpers/BaseChatMesh.cpp
  ${MC}/src/helpers/TxtDataHelpers.cpp ${MC}/src/helpers/AdvertDataHelpers.cpp
  ${MC}/src/helpers/IdentityStore.cpp ${MC}/src/helpers/TransportKeyStore.cpp
  ${MC}/examples/companion_radio/DataStore.cpp ${MC}/examples/companion_radio/MyMesh.cpp
  ${NATIVE}/src/Ch341Bridge.cpp ${NATIVE}/src/XiaoBridge.cpp
  ${NATIVE}/src/SX1262LinuxRadio.cpp ${NATIVE}/src/SX127xLinuxRadio.cpp
  ${NATIVE}/src/target_linux.cpp ${NATIVE}/src/LinuxTcpSerialInterface.cpp ${NATIVE}/src/main_companion.cpp
  ${CRYPTO}/Crypto.cpp ${CRYPTO}/Hash.cpp ${CRYPTO}/SHA256.cpp ${CRYPTO}/SHA512.cpp
  ${CRYPTO}/BlockCipher.cpp ${CRYPTO}/AESCommon.cpp ${CRYPTO}/AES128.cpp ${CRYPTO}/AES192.cpp ${CRYPTO}/AES256.cpp
  ${CRYPTO}/Ed25519.cpp ${CRYPTO}/Curve25519.cpp ${CRYPTO}/BigNumberUtil.cpp ${CRYPTO}/RNG.cpp
  ${CRYPTO}/ChaCha.cpp ${CRYPTO}/Cipher.cpp
  ${ED25519_SRCS})
target_include_directories(raspberrypimc-companion PRIVATE
  ${NATIVE}/include ${NATIVE}/src ${MC}/lib/ed25519 ${MC}/src ${MC}/src/helpers
  ${MC}/examples/companion_radio ${CRYPTO})
target_compile_definitions(raspberrypimc-companion PRIVATE
  ARDUINO=1 RP2040_PLATFORM=1 MAX_LORA_TX_POWER=22 MESH_PACKET_LOGGING=1 MESH_DEBUG=0
  MAX_CONTACTS=500 MAX_GROUP_CHANNELS=20 MAX_NEIGHBOURS=100)
target_compile_options(raspberrypimc-companion PRIVATE -w)
find_package(Threads REQUIRED)
target_link_libraries(raspberrypimc-companion PRIVATE Threads::Threads ${CMAKE_DL_LIBS})
