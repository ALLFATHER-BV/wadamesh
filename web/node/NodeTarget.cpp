// SPDX-License-Identifier: GPL-3.0-or-later
// The node's board, clock and RNG (target.h; the globals are in main_node.cpp), and the
// few firmware symbols MyMesh.cpp links against that a device's board files define.
#include "target.h"
#include <helpers/HttpOtaDisplayState.h>
#include <esp_system.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

// Serial-owned USB file transfer is a device feature; nothing on a host takes the port.
volatile bool g_usb_files_owns_serial = false;
void gpsEnsureBigRxRing() {}
// No URL OTA on a host (core ESP32Board.cpp defines these on a device).
volatile int g_meshcore_http_ota_display_active = 0;
volatile uint8_t g_meshcore_http_ota_display_pct = 0xFF;
char g_meshcore_http_ota_display_line[28] = {0};

// A "reboot" from a companion app or the CLI ends the daemon; its supervisor (systemd,
// or whoever started it) decides whether it comes back.
void nodeFlushState();   // main_node.cpp

void NodeBoard::reboot() {
  nodeFlushState();
  fprintf(stderr, "wadamesh-node: reboot requested, exiting\n");
  fflush(nullptr);
  _exit(0);
}
void NodeBoard::powerOff() {
  nodeFlushState();
  fprintf(stderr, "wadamesh-node: power off requested, exiting\n");
  fflush(nullptr);
  _exit(0);
}

uint32_t NodeRTCClock::getCurrentTime() { return (uint32_t)((int64_t)time(nullptr) + _offset); }
void NodeRTCClock::setCurrentTime(uint32_t t) { _offset = (int64_t)t - (int64_t)time(nullptr); }

// AutoDiscoverRTCClock (core): no I2C RTC chips on a host, the fallback clock is it.
void AutoDiscoverRTCClock::begin(TwoWire&) {}
uint32_t AutoDiscoverRTCClock::getCurrentTime() { return _fallback->getCurrentTime(); }
void AutoDiscoverRTCClock::setCurrentTime(uint32_t t) { _fallback->setCurrentTime(t); }

void NodeRNG::random(uint8_t* dest, size_t sz) { esp_fill_random(dest, sz); }

mesh::LocalIdentity radio_new_identity() {
  NodeRNG rng;
  return mesh::LocalIdentity(&rng);
}
