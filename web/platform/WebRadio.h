#pragma once
// The web board has no LoRa radio of its own: the mesh lives behind the backend
// (web/mesh). This is the radio_driver global the UI's radio tools read (Spectrum,
// RF monitor, airtime). Like the stand-in it declares only what the UI calls, so a new
// radio_driver.foo() in the UI fails to compile here too. The counters and the noise
// floor are the linked node's (g_node_radio_stats, its GET_STATS replies); every other
// reading reports "no radio" (0 / false / -128 dBm) and every setter is a no-op.
#include <stdint.h>
struct NodeRadioStats {
  bool valid = false;
  int16_t noise_floor = 0;
  int8_t last_rssi = 0, last_snr_q4 = 0;
  uint32_t tx_air_s = 0, rx_air_s = 0;
  uint32_t recv = 0, sent = 0, sent_flood = 0, sent_direct = 0, recv_flood = 0, recv_direct = 0, recv_errors = 0;
};
extern NodeRadioStats g_node_radio_stats;   // web/mesh/WebMesh.cpp
class WebRadio {
public:
  const char* chipName() const { return "none (web)"; }
  void setParams(float freq, float bw, uint8_t sf, uint8_t cr) { (void)freq; (void)bw; (void)sf; (void)cr; }
  void setTxPower(int8_t dbm) { (void)dbm; }
  int16_t setRxBoostedGainMode(bool en) { (void)en; return -1; }
  void rxQueueEnable(bool en) { (void)en; }
  void rxQueueSuspend(bool s) { (void)s; }
  bool rxQueueEnabled() const { return false; }
  uint32_t getRxQueueDrops() const { return 0; }
  uint32_t getRxEvents() const { return 0; }
  uint32_t getPacketsRecv() const { return g_node_radio_stats.recv; }
  uint32_t getPacketsRecvErrors() const { return g_node_radio_stats.recv_errors; }
  uint32_t getPacketsSent() const { return g_node_radio_stats.sent; }
  int getNoiseFloor() const { return g_node_radio_stats.noise_floor; }
  float getCurrentRSSI() { return -128.0f; }
  int recvRaw(uint8_t* bytes, int sz) { (void)bytes; (void)sz; return 0; }
  void radioAcquire() {}
  void radioRelease() {}
};
