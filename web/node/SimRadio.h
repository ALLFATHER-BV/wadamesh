// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// A simulated LoRa channel for wadamesh-node (--radio sim): every node on this host that
// shares a UDP port range and the same frequency / bandwidth / spreading factor hears the
// others, as nodes within radio range would. No hardware; for tests and development.
#include "NodeRadio.h"
#include <deque>
#include <string>
#include <vector>

class SimRadio : public NodeRadioBackend {
public:
  struct Config {
    std::string host = "127.0.0.1";
    int base_port = 47100;   // the "ether": ports base_port .. base_port + slots - 1
    int slots = 16;
    float snr = 8.0f;
    float rssi = -60.0f;
    bool debug = false;      // log each packet sent and heard to stderr
  };

  explicit SimRadio(const Config& cfg);
  ~SimRadio() override;

  // Takes the first free slot; false if all are taken.
  bool open();
  int slot() const { return _slot; }

  const char* driverName() const override { return "sim"; }
  void setParams(float freq_mhz, float bw_khz, uint8_t sf, uint8_t cr) override;
  void setTxPower(int8_t dbm) override { _tx_power = dbm; }

  int recvRaw(uint8_t* bytes, int sz) override;
  uint32_t getEstAirtimeFor(int len_bytes) override;
  float packetScore(float snr, int packet_len) override;
  bool startSendRaw(const uint8_t* bytes, int len) override;
  bool isSendComplete() override;
  void onSendFinished() override;
  bool isInRecvMode() const override { return !_tx_active; }
  bool isReceiving() override { return false; }
  float getLastRSSI() const override { return _last_rssi; }
  float getLastSNR() const override { return _last_snr; }
  int getNoiseFloor() const override { return -120; }

private:
  Config _cfg;
  int _fd = -1;
  int _slot = -1;
  float _freq = 869.525f, _bw = 250.0f;
  uint8_t _sf = 11, _cr = 5;
  int8_t _tx_power = 22;
  bool _tx_active = false;
  unsigned long _tx_done_at = 0;
  float _last_rssi = 0, _last_snr = 0;
  std::deque<std::vector<uint8_t>> _rx;

  void pump();
};
