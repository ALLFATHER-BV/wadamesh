// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// radio_driver for wadamesh-node: the mesh::Radio MyMesh runs on, with the setters and
// counters MyMesh.cpp calls on a device's RadioLib wrapper. It forwards to a backend
// chosen at start-up (--radio sim | sx1262).
#include <Dispatcher.h>
#include <stdint.h>

class NodeRadioBackend : public mesh::Radio {
public:
  virtual ~NodeRadioBackend() = default;
  virtual const char* driverName() const = 0;
  virtual void setParams(float freq_mhz, float bw_khz, uint8_t sf, uint8_t cr) = 0;
  virtual void setTxPower(int8_t dbm) = 0;
  virtual uint32_t getRecvErrorEvents() const { return 0; }
};

// Time on air of a LoRa packet (explicit header, CRC on), Semtech AN1200.13.
uint32_t loraAirtimeMs(int len_bytes, float bw_khz, uint8_t sf, uint8_t cr, int preamble_len);

class NodeRadio : public mesh::Radio {
  NodeRadioBackend* _b = nullptr;
  bool _begun = false;
  uint32_t _recv = 0, _sent = 0, _recv_errors_base = 0;
public:
  void setBackend(NodeRadioBackend* b) { _b = b; _recv_errors_base = b ? b->getRecvErrorEvents() : 0; }
  NodeRadioBackend* backend() const { return _b; }
  const char* driverName() const { return _b ? _b->driverName() : "none"; }

  // main_node starts the radio (and reports a failure) before the mesh does; the
  // Dispatcher's begin() then finds it running.
  void begin() override {
    if (_begun) return;
    _b->begin();
    _begun = true;
  }
  int recvRaw(uint8_t* bytes, int sz) override {
    int n = _b->recvRaw(bytes, sz);
    if (n > 0) _recv++;
    return n;
  }
  uint32_t getEstAirtimeFor(int len_bytes) override { return _b->getEstAirtimeFor(len_bytes); }
  float packetScore(float snr, int packet_len) override { return _b->packetScore(snr, packet_len); }
  bool startSendRaw(const uint8_t* bytes, int len) override { return _b->startSendRaw(bytes, len); }
  bool isSendComplete() override {
    bool done = _b->isSendComplete();
    if (done) _sent++;
    return done;
  }
  void onSendFinished() override { _b->onSendFinished(); }
  void loop() override { _b->loop(); }
  int getNoiseFloor() const override { return _b->getNoiseFloor(); }
  void triggerNoiseFloorCalibrate(int threshold) override { _b->triggerNoiseFloorCalibrate(threshold); }
  void setCADEnabled(bool enable) override { _b->setCADEnabled(enable); }
  void resetAGC() override { _b->resetAGC(); }
  bool isInRecvMode() const override { return _b->isInRecvMode(); }
  bool isReceiving() override { return _b->isReceiving(); }
  float getLastRSSI() const override { return _b->getLastRSSI(); }
  float getLastSNR() const override { return _b->getLastSNR(); }

  // What MyMesh.cpp calls on a device's radio wrapper.
  void setParams(float freq, float bw, uint8_t sf, uint8_t cr) { _b->setParams(freq, bw, sf, cr); }
  void setTxPower(int8_t dbm) { _b->setTxPower(dbm); }
  void radioAcquire() {}
  void radioRelease() {}
  uint32_t getPacketsRecv() const { return _recv; }
  uint32_t getPacketsSent() const { return _sent; }
  uint32_t getPacketsRecvErrors() const { return _b ? _b->getRecvErrorEvents() - _recv_errors_base : 0; }
  void resetStats() { _recv = _sent = 0; _recv_errors_base = _b ? _b->getRecvErrorEvents() : 0; }
};
