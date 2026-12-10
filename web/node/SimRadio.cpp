// SPDX-License-Identifier: GPL-3.0-or-later
#include "SimRadio.h"
#include <Arduino.h>

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

// Each datagram: "WSIM", the channel (freq kHz u32 LE, bw Hz/100 u16 LE, sf u8), payload.
static const uint8_t SIM_MAGIC[4] = {'W', 'S', 'I', 'M'};
static const int SIM_HDR = 4 + 4 + 2 + 1;
static const int SIM_MAX_PACKET = 255;
static const int SIM_PREAMBLE = 16;

uint32_t loraAirtimeMs(int len, float bw_khz, uint8_t sf, uint8_t cr, int preamble_len) {
  const double tsym_ms = std::ldexp(1.0, sf) / bw_khz;
  const int de = tsym_ms > 16.0 ? 1 : 0;
  const double num = 8.0 * len - 4.0 * sf + 28 + 16;   // CRC on, explicit header
  const double den = 4.0 * (sf - 2 * de);
  const double payload_syms = 8 + std::max(std::ceil(num / den) * cr, 0.0);
  return (uint32_t)std::ceil((preamble_len + 4.25 + payload_syms) * tsym_ms);
}

SimRadio::SimRadio(const Config& cfg) : _cfg(cfg) {}

SimRadio::~SimRadio() {
  if (_fd >= 0) ::close(_fd);
}

bool SimRadio::open() {
  _fd = ::socket(AF_INET, SOCK_DGRAM, 0);
  if (_fd < 0) return false;
  for (int i = 0; i < _cfg.slots; i++) {
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)(_cfg.base_port + i));
    inet_pton(AF_INET, _cfg.host.c_str(), &a.sin_addr);
    if (::bind(_fd, reinterpret_cast<sockaddr*>(&a), sizeof(a)) == 0) {
      _slot = i;
      break;
    }
  }
  if (_slot < 0) {
    ::close(_fd);
    _fd = -1;
    return false;
  }
  fcntl(_fd, F_SETFL, fcntl(_fd, F_GETFL, 0) | O_NONBLOCK);
  fcntl(_fd, F_SETFD, FD_CLOEXEC);
  return true;
}

void SimRadio::setParams(float freq_mhz, float bw_khz, uint8_t sf, uint8_t cr) {
  _freq = freq_mhz;
  _bw = bw_khz;
  _sf = sf;
  _cr = cr;
}

static void putChannel(uint8_t* h, float freq, float bw, uint8_t sf) {
  const uint32_t f = (uint32_t)lroundf(freq * 1000.0f);
  const uint16_t b = (uint16_t)lroundf(bw * 10.0f);
  memcpy(h, SIM_MAGIC, 4);
  h[4] = f & 0xFF; h[5] = (f >> 8) & 0xFF; h[6] = (f >> 16) & 0xFF; h[7] = (f >> 24) & 0xFF;
  h[8] = b & 0xFF; h[9] = (b >> 8) & 0xFF;
  h[10] = sf;
}

void SimRadio::pump() {
  if (_fd < 0) return;
  uint8_t buf[SIM_HDR + SIM_MAX_PACKET + 1];
  uint8_t mine[SIM_HDR];
  putChannel(mine, _freq, _bw, _sf);
  while (true) {
    ssize_t n = ::recv(_fd, buf, sizeof(buf), 0);
    if (n < 0) return;
    if (n <= SIM_HDR || n > SIM_HDR + SIM_MAX_PACKET) continue;
    if (memcmp(buf, mine, SIM_HDR) != 0) continue;   // another channel, or not ours
    if (_cfg.debug) fprintf(stderr, "sim rx %d bytes\n", (int)(n - SIM_HDR));
    _rx.emplace_back(buf + SIM_HDR, buf + n);
    if (_rx.size() > 32) _rx.pop_front();
  }
}

int SimRadio::recvRaw(uint8_t* bytes, int sz) {
  pump();
  if (_rx.empty()) return 0;
  std::vector<uint8_t> p = std::move(_rx.front());
  _rx.pop_front();
  const int n = (int)std::min(p.size(), (size_t)sz);
  memcpy(bytes, p.data(), n);
  _last_rssi = _cfg.rssi;
  _last_snr = _cfg.snr;
  return n;
}

uint32_t SimRadio::getEstAirtimeFor(int len_bytes) {
  return loraAirtimeMs(len_bytes, _bw, _sf, _cr, SIM_PREAMBLE);
}

float SimRadio::packetScore(float snr, int packet_len) {
  static const float threshold[] = {-7.5f, -10.0f, -12.5f, -15.0f, -17.5f, -20.0f};
  if (_sf < 7 || _sf > 12) return 0.0f;
  if (snr < threshold[_sf - 7]) return 0.0f;
  const float rate = (snr - threshold[_sf - 7]) / 10.0f;
  const float collision = 1.0f - (packet_len / 256.0f);
  return std::max(0.0f, std::min(1.0f, rate * collision));
}

bool SimRadio::startSendRaw(const uint8_t* bytes, int len) {
  if (_fd < 0 || len <= 0 || len > SIM_MAX_PACKET) return false;
  uint8_t buf[SIM_HDR + SIM_MAX_PACKET];
  putChannel(buf, _freq, _bw, _sf);
  memcpy(buf + SIM_HDR, bytes, len);
  for (int i = 0; i < _cfg.slots; i++) {
    if (i == _slot) continue;
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)(_cfg.base_port + i));
    inet_pton(AF_INET, _cfg.host.c_str(), &a.sin_addr);
    ::sendto(_fd, buf, SIM_HDR + len, 0, reinterpret_cast<sockaddr*>(&a), sizeof(a));
  }
  if (_cfg.debug) fprintf(stderr, "sim tx %d bytes\n", len);
  _tx_active = true;
  _tx_done_at = millis() + getEstAirtimeFor(len);
  return true;
}

bool SimRadio::isSendComplete() {
  return _tx_active && (long)(millis() - _tx_done_at) >= 0;
}

void SimRadio::onSendFinished() {
  _tx_active = false;
}
