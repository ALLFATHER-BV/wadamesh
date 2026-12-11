// Adapted from MeshCoreRPI (https://github.com/engperini/MeshCoreRPI, commit f68e48d,
// host/rpi_native_cli/src/SX1262LinuxRadio.cpp) for wadamesh-node: the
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
#include "SX1262LinuxRadio.h"

#include <fcntl.h>
#include <linux/gpio.h>
#include <linux/spi/spidev.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <string>
#include <thread>

namespace {
constexpr uint16_t IRQ_TX_DONE = 0x0001;
constexpr uint16_t IRQ_RX_DONE = 0x0002;
constexpr uint16_t IRQ_CRC_ERR = 0x0040;
constexpr uint16_t IRQ_TIMEOUT = 0x0200;
constexpr uint16_t NUM_NOISE_FLOOR_SAMPLES = 64;
constexpr int16_t DEFAULT_SAMPLING_THRESHOLD = 14;

// The label `gpioinfo` and wadamesh-radio's pins-free show for the lines this holds.
constexpr const char* GPIO_CONSUMER = "wadamesh-node";
}

SX1262LinuxRadio::SX1262LinuxRadio(const Config& cfg_) : cfg(cfg_) {}

SX1262LinuxRadio::~SX1262LinuxRadio() {
  if (spi_fd >= 0) {
    close(spi_fd);
    spi_fd = -1;
  }
  for (auto& l : gpio_lines) close(l.second);
  gpio_lines.clear();
  if (gpio_chip_fd >= 0) close(gpio_chip_fd);
  gpio_chip_fd = -1;
}

void SX1262LinuxRadio::openSpi() {
  const std::string dev = cfg.spi_dev_prefix + std::to_string(cfg.spi_bus) + "." + std::to_string(cfg.spi_cs);
  spi_fd = open(dev.c_str(), O_RDWR);
  if (spi_fd < 0) {
    throw std::runtime_error("failed to open SPI device: " + dev);
  }

  uint8_t mode = SPI_MODE_0;
  if (cfg.cs_pin >= 0) {
    // We'll assert CS manually with a GPIO.
    mode |= SPI_NO_CS;
  }
  uint8_t bits = 8;
  uint32_t speed = static_cast<uint32_t>(cfg.spi_speed_hz);

  ioctl(spi_fd, SPI_IOC_WR_MODE, &mode);
  ioctl(spi_fd, SPI_IOC_WR_BITS_PER_WORD, &bits);
  ioctl(spi_fd, SPI_IOC_WR_MAX_SPEED_HZ, &speed);
}

void SX1262LinuxRadio::spiTransfer(const uint8_t* tx, uint8_t* rx, size_t len) {
  if (len == 0) return;
  if (spi_fd < 0) throw std::runtime_error("SPI not opened");

  if (cfg.cs_pin >= 0) gpioWrite(cfg.cs_pin, 0);

  spi_ioc_transfer tr{};
  tr.tx_buf = reinterpret_cast<__u64>(tx);
  tr.rx_buf = reinterpret_cast<__u64>(rx);
  tr.len = static_cast<__u32>(len);
  tr.speed_hz = static_cast<__u32>(cfg.spi_speed_hz);
  tr.bits_per_word = 8;
  ioctl(spi_fd, SPI_IOC_MESSAGE(1), &tr);

  if (cfg.cs_pin >= 0) gpioWrite(cfg.cs_pin, 1);
}

// Each line is claimed on its own request, as Camillia-MT's LinuxHal does, so a line
// another program holds fails here instead of being driven under it, and the kernel
// frees them all when the node exits.
void SX1262LinuxRadio::gpioRequest(int pin, bool output, int value) {
  if (pin < 0) return;
  if (gpio_chip_fd < 0) {
    gpio_chip_fd = open(cfg.gpio_chip.c_str(), O_RDWR | O_CLOEXEC);
    if (gpio_chip_fd < 0) throw std::runtime_error("failed to open " + cfg.gpio_chip + ": " + strerror(errno));
  }
  gpio_v2_line_request req{};
  req.offsets[0] = static_cast<uint32_t>(pin);
  req.num_lines = 1;
  std::strncpy(req.consumer, GPIO_CONSUMER, sizeof(req.consumer) - 1);
  req.config.flags = output ? GPIO_V2_LINE_FLAG_OUTPUT : GPIO_V2_LINE_FLAG_INPUT;
  if (output) {
    req.config.num_attrs = 1;
    req.config.attrs[0].attr.id = GPIO_V2_LINE_ATTR_ID_OUTPUT_VALUES;
    req.config.attrs[0].attr.values = value ? 1 : 0;
    req.config.attrs[0].mask = 1;
  }
  if (ioctl(gpio_chip_fd, GPIO_V2_GET_LINE_IOCTL, &req) < 0) {
    const int err = errno;
    std::string holder;
    gpio_v2_line_info info{};
    info.offset = static_cast<uint32_t>(pin);
    if (ioctl(gpio_chip_fd, GPIO_V2_GET_LINEINFO_IOCTL, &info) == 0 && info.consumer[0])
      holder = std::string(" by ") + info.consumer;
    throw std::runtime_error("GPIO" + std::to_string(pin) + " is in use" + holder + " (" + strerror(err) + ")");
  }
  gpio_lines[pin] = req.fd;
}

void SX1262LinuxRadio::gpioWrite(int pin, int value) {
  auto it = gpio_lines.find(pin);
  if (it == gpio_lines.end()) return;
  gpio_v2_line_values v{};
  v.mask = 1;
  v.bits = value ? 1 : 0;
  ioctl(it->second, GPIO_V2_LINE_SET_VALUES_IOCTL, &v);
}

int SX1262LinuxRadio::gpioRead(int pin) {
  auto it = gpio_lines.find(pin);
  if (it == gpio_lines.end()) return 0;
  gpio_v2_line_values v{};
  v.mask = 1;
  if (ioctl(it->second, GPIO_V2_LINE_GET_VALUES_IOCTL, &v) < 0) return 0;
  return static_cast<int>(v.bits & 1);
}

void SX1262LinuxRadio::gpioPulseReset() {
  if (cfg.reset_pin < 0) return;
  gpioWrite(cfg.reset_pin, 0);
  std::this_thread::sleep_for(std::chrono::milliseconds(20));
  gpioWrite(cfg.reset_pin, 1);
  std::this_thread::sleep_for(std::chrono::milliseconds(20));
}

void SX1262LinuxRadio::waitBusyLow() {
  if (cfg.busy_pin < 0) return;
  for (int i = 0; i < 200; ++i) {
    if (gpioRead(cfg.busy_pin) == 0) return;
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
}

void SX1262LinuxRadio::spiCommand(uint8_t cmd, const uint8_t* payload, int payload_len) {
  waitBusyLow();
  std::string tx;
  tx.resize(static_cast<size_t>(1 + payload_len));
  tx[0] = static_cast<char>(cmd);
  if (payload_len > 0) {
    std::memcpy(&tx[1], payload, static_cast<size_t>(payload_len));
  }
  std::string rx(tx.size(), '\0');

  spiTransfer(reinterpret_cast<const uint8_t*>(tx.data()), reinterpret_cast<uint8_t*>(rx.data()), tx.size());
}

void SX1262LinuxRadio::spiReadCommand(uint8_t cmd, uint8_t* out, int out_len) {
  waitBusyLow();
  std::string tx;
  tx.resize(static_cast<size_t>(2 + out_len));
  tx[0] = static_cast<char>(cmd);
  tx[1] = 0x00;
  std::string rx(tx.size(), '\0');

  spiTransfer(reinterpret_cast<const uint8_t*>(tx.data()), reinterpret_cast<uint8_t*>(rx.data()), tx.size());

  if (out_len > 0) {
    std::memcpy(out, rx.data() + 2, static_cast<size_t>(out_len));
  }
}

uint8_t SX1262LinuxRadio::spiReadStatusByte(uint8_t cmd) {
  waitBusyLow();
  uint8_t tx[2] = {cmd, 0x00};
  uint8_t rx[2] = {0, 0};

  spiTransfer(tx, rx, sizeof(tx));
  return rx[1];
}

void SX1262LinuxRadio::sxSetStandby() {
  uint8_t p = 0x00;
  spiCommand(0x80, &p, 1);
}

void SX1262LinuxRadio::sxSetRegulatorMode(uint8_t mode) {
  spiCommand(0x96, &mode, 1);
}

void SX1262LinuxRadio::sxSetPacketTypeLora() {
  uint8_t p = 0x01;
  spiCommand(0x8A, &p, 1);
}

void SX1262LinuxRadio::sxSetSyncWord(uint16_t sync_word) {
  // SX126x LoRa sync-word register at 0x0740 / 0x0741.
  // Use WriteRegister opcode (0x0D): [opcode, addrMSB, addrLSB, data...]
  waitBusyLow();
  uint8_t tx[5] = {
    0x0D,
    0x07,
    0x40,
    static_cast<uint8_t>((sync_word >> 8) & 0xFF),
    static_cast<uint8_t>(sync_word & 0xFF),
  };
  uint8_t rx[sizeof(tx)] = {0};
  spiTransfer(tx, rx, sizeof(tx));
}

void SX1262LinuxRadio::sxSetDio2AsRfSwitchCtrl(bool enable) {
  uint8_t p = enable ? 0x01 : 0x00;
  spiCommand(0x9D, &p, 1);
}

void SX1262LinuxRadio::sxSetDio3AsTcxoCtrl(uint8_t voltage, uint32_t delay_us) {
  // delay is in units of 15.625us (= 1/64 ms). Convert microseconds -> units.
  const uint32_t units = std::min<uint32_t>(0xFFFFFFu, (delay_us * 64u + 999u) / 1000u);
  uint8_t p[4] = {
    voltage,
    static_cast<uint8_t>((units >> 16) & 0xFF),
    static_cast<uint8_t>((units >> 8) & 0xFF),
    static_cast<uint8_t>(units & 0xFF),
  };
  spiCommand(0x97, p, 4);
}

void SX1262LinuxRadio::sxSetPaConfig() {
  uint8_t p[4] = {
    0x04, // duty cycle
    0x07, // hp max
    0x00, // deviceSel (SX1262)
    0x01, // paLut
  };
  spiCommand(0x95, p, 4);
}

void SX1262LinuxRadio::sxSetRfFrequency(int hz) {
  uint32_t rf = static_cast<uint32_t>((static_cast<uint64_t>(hz) * 33554432ULL) / 32000000ULL);
  uint8_t p[4] = {
    static_cast<uint8_t>((rf >> 24) & 0xFF),
    static_cast<uint8_t>((rf >> 16) & 0xFF),
    static_cast<uint8_t>((rf >> 8) & 0xFF),
    static_cast<uint8_t>(rf & 0xFF),
  };
  spiCommand(0x86, p, 4);
}

void SX1262LinuxRadio::sxSetBufferBase(uint8_t tx_base, uint8_t rx_base) {
  uint8_t p[2] = {tx_base, rx_base};
  spiCommand(0x8F, p, 2);
}

void SX1262LinuxRadio::sxSetModulation() {
  uint8_t bw = 0x05;
  if (cfg.bandwidth_hz <= 62500) bw = 0x03;
  else if (cfg.bandwidth_hz <= 125000) bw = 0x04;
  else if (cfg.bandwidth_hz <= 250000) bw = 0x05;
  else bw = 0x06;

  uint8_t cr = 0x01;
  if (cfg.coding_rate >= 8) cr = 0x04;
  else if (cfg.coding_rate == 7) cr = 0x03;
  else if (cfg.coding_rate == 6) cr = 0x02;

  const double symbol_ms = (std::pow(2.0, cfg.spreading_factor) / (static_cast<double>(cfg.bandwidth_hz) / 1000.0));
  uint8_t ldro = symbol_ms > 16.0 ? 0x01 : 0x00;

  uint8_t p[4] = {
    static_cast<uint8_t>(cfg.spreading_factor),
    bw,
    cr,
    ldro,
  };
  spiCommand(0x8B, p, 4);
}

void SX1262LinuxRadio::sxSetPacketParams(int payload_len) {
  if (payload_len < 0) payload_len = 0;
  if (payload_len > 255) payload_len = 255;

  uint8_t p[6] = {
    static_cast<uint8_t>((cfg.preamble_len >> 8) & 0xFF),
    static_cast<uint8_t>(cfg.preamble_len & 0xFF),
    0x00, // variable length header
    static_cast<uint8_t>(payload_len),
    0x01, // CRC on
    0x00, // standard IQ
  };
  spiCommand(0x8C, p, 6);
}

void SX1262LinuxRadio::sxSetTxParams(int power_dbm) {
  const int p = std::max(-9, std::min(22, power_dbm));
  uint8_t payload[2] = {static_cast<uint8_t>(p & 0xFF), 0x02};
  spiCommand(0x8E, payload, 2);
}

void SX1262LinuxRadio::sxSetDioIrqMask(uint16_t mask) {
  uint8_t p[8] = {
    static_cast<uint8_t>((mask >> 8) & 0xFF), static_cast<uint8_t>(mask & 0xFF),
    static_cast<uint8_t>((mask >> 8) & 0xFF), static_cast<uint8_t>(mask & 0xFF),
    0x00, 0x00, 0x00, 0x00,
  };
  spiCommand(0x08, p, 8);
}

void SX1262LinuxRadio::sxClearIrq(uint16_t mask) {
  uint8_t p[2] = {static_cast<uint8_t>((mask >> 8) & 0xFF), static_cast<uint8_t>(mask & 0xFF)};
  spiCommand(0x02, p, 2);
}

uint16_t SX1262LinuxRadio::sxGetIrq() {
  uint8_t p[2] = {0, 0};
  spiReadCommand(0x12, p, 2);
  return static_cast<uint16_t>((p[0] << 8) | p[1]);
}

uint16_t SX1262LinuxRadio::sxGetDeviceErrors() {
  uint8_t p[2] = {0, 0};
  spiReadCommand(0x17, p, 2);
  return static_cast<uint16_t>((p[0] << 8) | p[1]);
}

void SX1262LinuxRadio::sxClearDeviceErrors() {
  uint8_t p[2] = {0x00, 0x00};
  spiCommand(0x07, p, 2);
}

void SX1262LinuxRadio::sxSetRxContinuous() {
  uint8_t p[3] = {0xFF, 0xFF, 0xFF};
  spiCommand(0x82, p, 3);
  rx_mode = true;
}

void SX1262LinuxRadio::sxSetTx() {
  uint8_t p[3] = {0xFF, 0xFF, 0xFF};
  spiCommand(0x83, p, 3);
  rx_mode = false;
}

void SX1262LinuxRadio::sxWriteBuffer(const uint8_t* data, int len) {
  waitBusyLow();
  std::string tx;
  tx.resize(static_cast<size_t>(2 + len));
  tx[0] = static_cast<char>(0x0E);
  tx[1] = 0x00;
  std::memcpy(&tx[2], data, static_cast<size_t>(len));
  std::string rx(tx.size(), '\0');

  spiTransfer(reinterpret_cast<const uint8_t*>(tx.data()), reinterpret_cast<uint8_t*>(rx.data()), tx.size());
}

int SX1262LinuxRadio::sxReadBuffer(uint8_t* out, int max_len) {
  uint8_t st[2] = {0, 0};
  spiReadCommand(0x13, st, 2);
  int payload_len = st[0];
  uint8_t offset = st[1];
  if (payload_len <= 0) return 0;
  if (payload_len > max_len) payload_len = max_len;

  waitBusyLow();
  std::string tx;
  tx.resize(static_cast<size_t>(3 + payload_len));
  tx[0] = static_cast<char>(0x1E);
  tx[1] = static_cast<char>(offset);
  tx[2] = 0x00;
  std::string rx(tx.size(), '\0');

  spiTransfer(reinterpret_cast<const uint8_t*>(tx.data()), reinterpret_cast<uint8_t*>(rx.data()), tx.size());

  std::memcpy(out, rx.data() + 3, static_cast<size_t>(payload_len));
  return payload_len;
}

float SX1262LinuxRadio::sxReadInstantRssi() {
  uint8_t st = 0;
  spiReadCommand(0x15, &st, 1);
  return -0.5f * static_cast<float>(st);
}

void SX1262LinuxRadio::sxUpdateNoiseFloor(float rssi_dbm) {
  if (!std::isfinite(rssi_dbm)) {
    return;
  }

  // Smooth ambient noise estimate while keeping quick adaptation to lower noise.
  if (rssi_dbm < noise_floor) {
    noise_floor = rssi_dbm;
  } else {
    noise_floor = (noise_floor * 0.95f) + (rssi_dbm * 0.05f);
  }
}

void SX1262LinuxRadio::sxUpdateSignalMetrics() {
  uint8_t st[3] = {0, 0, 0};
  spiReadCommand(0x14, st, 3);
  const float rssi = -0.5f * static_cast<float>(st[0]);
  const int8_t snr_raw = static_cast<int8_t>(st[1]);
  last_rssi = rssi;
  last_snr = static_cast<float>(snr_raw) / 4.0f;
  sxUpdateNoiseFloor(rssi - 6.0f);
}

void SX1262LinuxRadio::begin() {

  // Control lines; CS stays high (inactive) when it is driven by hand.
  gpioRequest(cfg.cs_pin, true, 1);
  gpioRequest(cfg.reset_pin, true, 1);
  gpioRequest(cfg.busy_pin, false);
  gpioRequest(cfg.irq_pin, false);
  gpioRequest(cfg.txen_pin, true, 0);
  gpioRequest(cfg.rxen_pin, true, 0);

  openSpi();
  gpioPulseReset();

  sxSetStandby();
  verifyChip();

  if (cfg.use_dio3_tcxo) {
    sxSetDio3AsTcxoCtrl(cfg.tcxo_voltage, cfg.tcxo_delay_us);
    // Guard wait after reset; some boards need a few ms before RF init.
    std::this_thread::sleep_for(std::chrono::microseconds(cfg.tcxo_delay_us));
  }

  sxSetRegulatorMode(0x01);
  sxClearDeviceErrors();

  sxSetPacketTypeLora();
  sxSetSyncWord(cfg.sync_word);
  sxSetDio2AsRfSwitchCtrl(cfg.use_dio2_rf_switch);
  sxSetPaConfig();
  sxSetRfFrequency(cfg.frequency_hz);
  sxSetTxParams(cfg.tx_power_dbm);
  sxSetModulation();
  sxSetPacketParams(0);
  sxSetBufferBase(0x00, 0x80);
  sxSetDioIrqMask(static_cast<uint16_t>(IRQ_TX_DONE | IRQ_RX_DONE | IRQ_CRC_ERR | IRQ_TIMEOUT));
  sxClearIrq();
  sxSetRxContinuous();

  if (cfg.txen_pin >= 0) gpioWrite(cfg.txen_pin, 0);
  if (cfg.rxen_pin >= 0) gpioWrite(cfg.rxen_pin, 1);

  // XOSC_START_ERR: the reference oscillator never started, so the radio can
  // neither receive nor transmit. Boards with a TCXO need --tcxo-mv.
  const uint16_t dev_errors = sxGetDeviceErrors();
  if ((dev_errors & 0x0020) != 0) {
    const std::string msg = std::string("SX1262 oscillator failed to start (device errors 0x0020); ") +
                            (cfg.use_dio3_tcxo ? "check the TCXO voltage/delay" : "this board likely needs a TCXO (--tcxo-mv)");
    std::fprintf(stderr, "warning: %s\n", msg.c_str());
  }

  noise_threshold = DEFAULT_SAMPLING_THRESHOLD;
  floor_samples = 0;
  floor_sample_sum = 0;
  started = true;
}

void SX1262LinuxRadio::setConfig(const Config& cfg_) {
  cfg = cfg_;
  if (!started) return;
  // Radio params (e.g. from saved prefs or the companion app) can change after
  // begin(); push them to the chip, but never in the middle of a TX.
  if (tx_pending) {
    rf_apply_pending = true;
    return;
  }
  applyRfConfig();
}

void SX1262LinuxRadio::applyRfConfig() {
  rf_apply_pending = false;
  sxSetStandby();
  sxSetRfFrequency(cfg.frequency_hz);
  sxSetTxParams(cfg.tx_power_dbm);
  sxSetModulation();
  sxSetPacketParams(0);
  sxSetSyncWord(cfg.sync_word);
  sxClearIrq();
  sxSetRxContinuous();
}

void SX1262LinuxRadio::verifyChip() {
  // After SetStandby the chip mode field (bits 6:4) must read STBY_RC (2) or
  // STBY_XOSC (3). 0x00/0xFF means nothing answered on the bus.
  const uint8_t st = spiReadStatusByte(0xC0);
  const int mode = (st >> 4) & 0x07;
  if (mode == 2 || mode == 3) return;

  char hex[8];
  std::snprintf(hex, sizeof(hex), "0x%02X", st);
  const std::string msg = std::string("SX1262 not responding (GetStatus=") + hex + ")";
  std::fprintf(stderr, "warning: %s; check SPI device and pins\n", msg.c_str());
}

int SX1262LinuxRadio::recvRaw(uint8_t* bytes, int sz) {
  const uint16_t irq = sxGetIrq();
  if ((irq & IRQ_RX_DONE) == 0) {
    // Keep ambient noise estimate alive while idling in RX mode.
    sxUpdateNoiseFloor(sxReadInstantRssi());

    if ((irq & (IRQ_CRC_ERR | IRQ_TIMEOUT)) != 0) {
      recv_error_events++;
      sxClearIrq();
      sxSetRxContinuous();
    }
    return 0;
  }

  sxClearIrq();
  if ((irq & IRQ_CRC_ERR) != 0) {
    recv_error_events++;
    sxSetRxContinuous();
    return 0;
  }

  const int len = sxReadBuffer(bytes, sz);
  sxUpdateSignalMetrics();
  sxSetRxContinuous();
  return len;
}

uint32_t SX1262LinuxRadio::getEstAirtimeFor(int len_bytes) {
  const double bw = static_cast<double>(cfg.bandwidth_hz);
  const double sf = static_cast<double>(cfg.spreading_factor);
  const double cr = static_cast<double>(cfg.coding_rate);
  const double tsym = std::pow(2.0, sf) / bw;
  const double de = (tsym > 0.016) ? 1.0 : 0.0;
  const double ih = 0.0;
  const double crc = 1.0;
  const double payload_symb_nb = 8.0 + std::max(0.0,
    std::ceil((8.0 * len_bytes - 4.0 * sf + 28.0 + 16.0 * crc - 20.0 * ih) / (4.0 * (sf - 2.0 * de))) * cr);
  const double preamble = (cfg.preamble_len + 4.25) * tsym;
  const double payload = payload_symb_nb * tsym;
  return static_cast<uint32_t>((preamble + payload) * 1000.0);
}

float SX1262LinuxRadio::packetScore(float snr, int packet_len) {
  const float s = std::max(-20.0f, std::min(10.0f, snr));
  const float q = (s + 20.0f) / 30.0f;
  const float penalty = 1.0f - std::min(1.0f, static_cast<float>(packet_len) / 255.0f);
  return std::max(0.0f, std::min(1.0f, q * (0.4f + 0.6f * penalty)));
}

bool SX1262LinuxRadio::startSendRaw(const uint8_t* bytes, int len) {
  if (cfg.txen_pin >= 0) gpioWrite(cfg.txen_pin, 1);
  if (cfg.rxen_pin >= 0) gpioWrite(cfg.rxen_pin, 0);
  sxClearIrq();
  sxSetPacketParams(len);
  sxWriteBuffer(bytes, len);
  sxSetTx();
  tx_pending = true;
  return true;
}

bool SX1262LinuxRadio::isSendComplete() {
  if (!tx_pending) return false;
  const uint16_t irq = sxGetIrq();
  if ((irq & IRQ_TIMEOUT) != 0) {
    sxClearIrq();
    tx_pending = false;
    return false;
  }
  if ((irq & IRQ_TX_DONE) == 0) return false;
  sxClearIrq();
  tx_pending = false;
  return true;
}

void SX1262LinuxRadio::onSendFinished() {
  if (cfg.txen_pin >= 0) gpioWrite(cfg.txen_pin, 0);
  if (cfg.rxen_pin >= 0) gpioWrite(cfg.rxen_pin, 1);
  if (rf_apply_pending) {
    applyRfConfig();
    return;
  }
  sxSetRxContinuous();
}

bool SX1262LinuxRadio::isInRecvMode() const {
  return rx_mode && !tx_pending;
}

bool SX1262LinuxRadio::isReceiving() {
  return gpioRead(cfg.busy_pin) != 0;
}

void SX1262LinuxRadio::loop() {
  if (!isInRecvMode()) {
    return;
  }

  if (floor_samples >= NUM_NOISE_FLOOR_SAMPLES) {
    if (floor_sample_sum != 0) {
      noise_floor = static_cast<float>(floor_sample_sum) / static_cast<float>(NUM_NOISE_FLOOR_SAMPLES);
      if (noise_floor < -120.0f) {
        noise_floor = -120.0f;
      }
    }
    floor_samples = 0;
    floor_sample_sum = 0;
    return;
  }

  if (!isReceiving()) {
    const float rssi = sxReadInstantRssi();
    const float threshold = noise_floor + static_cast<float>(noise_threshold);
    if (rssi < threshold) {
      floor_sample_sum += static_cast<int32_t>(std::lround(rssi));
      floor_samples++;
    }
    sxUpdateNoiseFloor(rssi);
  }
}

float SX1262LinuxRadio::getLastRSSI() const {
  return last_rssi;
}

float SX1262LinuxRadio::getLastSNR() const {
  return last_snr;
}

int SX1262LinuxRadio::getNoiseFloor() const {
  return static_cast<int>(std::lround(noise_floor));
}

void SX1262LinuxRadio::triggerNoiseFloorCalibrate(int threshold) {
  if (threshold > 0) {
    noise_threshold = static_cast<int16_t>(threshold);
  } else {
    noise_threshold = DEFAULT_SAMPLING_THRESHOLD;
  }
  floor_samples = 0;
  floor_sample_sum = 0;
}

void SX1262LinuxRadio::resetAGC() {
  // SX1262 AGC is internal; forcing RX restart refreshes the receive chain.
  if (tx_pending) {
    return;
  }
  sxClearIrq();
  sxSetStandby();
  sxSetRxContinuous();
}

// MyMesh's radio settings (freq MHz, bw kHz), applied to the chip as setConfig does.
void SX1262LinuxRadio::setParams(float freq_mhz, float bw_khz, uint8_t sf, uint8_t cr) {
  Config c = cfg;
  c.frequency_hz = static_cast<int>(std::lround(static_cast<double>(freq_mhz) * 1000000.0));
  c.bandwidth_hz = static_cast<int>(std::lround(static_cast<double>(bw_khz) * 1000.0));
  c.spreading_factor = sf;
  c.coding_rate = cr;
  setConfig(c);
}

void SX1262LinuxRadio::setTxPower(int8_t dbm) {
  Config c = cfg;
  c.tx_power_dbm = dbm;
  setConfig(c);
}
