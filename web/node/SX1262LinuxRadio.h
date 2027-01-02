// Adapted from MeshCoreRPI (https://github.com/engperini/MeshCoreRPI, commit f68e48d,
// host/rpi_native_cli/src/SX1262LinuxRadio.h, LinuxRadioBase.h) for wadamesh-node: the
// spidev transport only, behind NodeRadioBackend; control lines moved to the GPIO
// character device. Original license (license.txt):
//
// MIT License
//
// Copyright (c) 2025 Scott Powell / rippleradios.com (there are modifications made by
// Bernhard Marker to run the base Code on native Raspberry PI)
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this
// software and associated documentation files (the "Software"), to deal in the Software
// without restriction, including without limitation the rights to use, copy, modify,
// merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
// permit persons to whom the Software is furnished to do so, subject to the following
// conditions:
//
// The above copyright notice and this permission notice shall be included in all copies
// or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
// INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
// PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
// HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
// CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR
// THE USE OR OTHER DEALINGS IN THE SOFTWARE.
#pragma once

#include "NodeRadio.h"

#include <cstdint>
#include <map>
#include <string>

struct LinuxRadioConfig {
  std::string spi_dev_prefix = "/dev/spidev";
  int spi_bus = 0;
  int spi_cs = 0;
  int spi_speed_hz = 8000000;
  std::string gpio_chip = "/dev/gpiochip0";  // pins are line offsets on it
  int cs_pin = 21;
  int reset_pin = 18;
  int busy_pin = 20;
  int irq_pin = 16;
  int txen_pin = -1;
  int rxen_pin = -1;

  bool use_dio3_tcxo = true;
  uint8_t tcxo_voltage = 0x02;
  uint32_t tcxo_delay_us = 5000;

  bool use_dio2_rf_switch = true;
  int frequency_hz = 869618000;
  int tx_power_dbm = 22;
  uint16_t sync_word = 0x1424;
  int bandwidth_hz = 625000;
  int spreading_factor = 8;
  int coding_rate = 8;
  int preamble_len = 17;
};

// An SX1262 on Linux spidev, its control lines on the GPIO character device.
class SX1262LinuxRadio : public NodeRadioBackend {
public:
  using Config = LinuxRadioConfig;

  explicit SX1262LinuxRadio(const Config& cfg);
  ~SX1262LinuxRadio();

  void setConfig(const Config& cfg_);
  const Config& getConfig() const { return cfg; }
  const char* driverName() const override { return "sx1262"; }
  void setParams(float freq_mhz, float bw_khz, uint8_t sf, uint8_t cr) override;
  void setTxPower(int8_t dbm) override;

  void begin() override;
  int recvRaw(uint8_t* bytes, int sz) override;
  uint32_t getEstAirtimeFor(int len_bytes) override;
  float packetScore(float snr, int packet_len) override;
  bool startSendRaw(const uint8_t* bytes, int len) override;
  bool isSendComplete() override;
  void onSendFinished() override;
  bool isInRecvMode() const override;
  bool isReceiving() override;
  void loop() override;
  float getLastRSSI() const override;
  float getLastSNR() const override;
  int getNoiseFloor() const override;
  void triggerNoiseFloorCalibrate(int threshold) override;
  void resetAGC() override;

  uint32_t getRecvErrorEvents() const override { return recv_error_events; }

private:
  Config cfg;
  int spi_fd = -1;
  bool tx_pending = false;
  bool started = false;
  bool rf_apply_pending = false;
  bool rx_mode = false;
  float last_rssi = -120.0f;
  float last_snr = 0.0f;
  float noise_floor = -120.0f;
  uint32_t recv_error_events = 0;
  int16_t noise_threshold = 0;
  uint16_t floor_samples = 0;
  int32_t floor_sample_sum = 0;
  int gpio_chip_fd = -1;
  std::map<int, int> gpio_lines;  // pin -> line request fd

  void openSpi();
  void spiTransfer(const uint8_t* tx, uint8_t* rx, size_t len);
  void gpioRequest(int pin, bool output, int value = 0);
  void gpioWrite(int pin, int value);
  int gpioRead(int pin);
  void gpioPulseReset();

  void verifyChip();
  void applyRfConfig();
  void waitBusyLow();
  void spiCommand(uint8_t cmd, const uint8_t* payload, int payload_len);
  void spiReadCommand(uint8_t cmd, uint8_t* out, int out_len);
  uint8_t spiReadStatusByte(uint8_t cmd);

  void sxSetStandby();
  void sxSetRegulatorMode(uint8_t mode);
  void sxSetPacketTypeLora();
  void sxSetSyncWord(uint16_t sync_word);
  void sxSetDio2AsRfSwitchCtrl(bool enable);
  void sxSetDio3AsTcxoCtrl(uint8_t voltage, uint32_t delay_us);
  void sxSetRfFrequency(int hz);
  void sxSetBufferBase(uint8_t tx_base, uint8_t rx_base);
  void sxSetModulation();
  void sxSetPacketParams(int payload_len);
  void sxSetPaConfig();
  void sxSetTxParams(int power_dbm);
  void sxSetDioIrqMask(uint16_t mask);
  void sxClearIrq(uint16_t mask = 0xFFFF);
  uint16_t sxGetIrq();
  uint16_t sxGetDeviceErrors();
  void sxClearDeviceErrors();
  void sxSetRxContinuous();
  void sxSetTx();
  void sxWriteBuffer(const uint8_t* data, int len);
  int sxReadBuffer(uint8_t* out, int max_len);
  float sxReadInstantRssi();
  void sxUpdateNoiseFloor(float rssi_dbm);
  void sxUpdateSignalMetrics();
};
