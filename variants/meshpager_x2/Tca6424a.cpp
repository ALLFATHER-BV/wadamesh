// SPDX-License-Identifier: GPL-3.0-or-later
#include "Tca6424a.h"

bool Tca6424a::readRegs(TwoWire& wire, uint8_t addr, uint8_t reg, uint8_t* buf, uint8_t n) {
  wire.beginTransmission(addr);
  wire.write((uint8_t)(reg | (n > 1 ? AUTO_INC : 0)));
  if (wire.endTransmission(false) != 0) return false;
  if (wire.requestFrom((int)addr, (int)n) != n) return false;
  for (uint8_t i = 0; i < n; ++i) buf[i] = (uint8_t)wire.read();
  return true;
}

bool Tca6424a::writeRegs(TwoWire& wire, uint8_t addr, uint8_t reg, const uint8_t* buf, uint8_t n) {
  wire.beginTransmission(addr);
  wire.write((uint8_t)(reg | (n > 1 ? AUTO_INC : 0)));
  for (uint8_t i = 0; i < n; ++i) wire.write(buf[i]);
  return wire.endTransmission() == 0;
}

bool Tca6424a::lock() {
  if (!mutex_) return true;
  return xSemaphoreTakeRecursive(mutex_, pdMS_TO_TICKS(100)) == pdTRUE;
}

void Tca6424a::unlock() {
  if (mutex_) xSemaphoreGiveRecursive(mutex_);
}

bool Tca6424a::begin(TwoWire& wire, uint8_t addr) {
  wire_ = &wire;
  addr_ = addr;
  if (!mutex_) mutex_ = xSemaphoreCreateRecursiveMutex();
  if (!lock()) return false;
  // Seed the shadows from the chip (see the header for why nothing is written).
  ok_ = readRegs(wire, addr, REG_OUTPUT, out_, 3) && readRegs(wire, addr, REG_CONFIG, cfg_, 3);
  if (ok_) {
    // A previous firmware may have left input inversion on; it would invert
    // every key, the card detect and USB_IN. Clear it only when it is set.
    uint8_t pol[3] = { 0, 0, 0 };
    if (readRegs(wire, addr, REG_POLARITY, pol, 3) && (pol[0] | pol[1] | pol[2])) {
      const uint8_t zero[3] = { 0, 0, 0 };
      writeRegs(wire, addr, REG_POLARITY, zero, 3);
    }
  }
  unlock();
  return ok_;
}

bool Tca6424a::output(uint8_t pin, bool level) {
  if (!ok_ || pin >= PINS || !lock()) return false;
  const uint8_t port = pin >> 3, mask = (uint8_t)(1u << (pin & 7));
  const uint8_t out = level ? (out_[port] | mask) : (out_[port] & ~mask);
  bool good = writeRegs(*wire_, addr_, REG_OUTPUT + port, &out, 1);
  if (good) out_[port] = out;
  if (good && (cfg_[port] & mask)) {
    const uint8_t cfg = cfg_[port] & ~mask;
    good = writeRegs(*wire_, addr_, REG_CONFIG + port, &cfg, 1);
    if (good) cfg_[port] = cfg;
  }
  unlock();
  return good;
}

bool Tca6424a::input(uint8_t pin) {
  if (!ok_ || pin >= PINS || !lock()) return false;
  const uint8_t port = pin >> 3, mask = (uint8_t)(1u << (pin & 7));
  bool good = true;
  if (!(cfg_[port] & mask)) {
    const uint8_t cfg = cfg_[port] | mask;
    good = writeRegs(*wire_, addr_, REG_CONFIG + port, &cfg, 1);
    if (good) cfg_[port] = cfg;
  }
  unlock();
  return good;
}

bool Tca6424a::write(uint8_t pin, bool level) {
  if (!ok_ || pin >= PINS || !lock()) return false;
  const uint8_t port = pin >> 3, mask = (uint8_t)(1u << (pin & 7));
  const uint8_t out = level ? (out_[port] | mask) : (out_[port] & ~mask);
  bool good = true;
  if (out != out_[port]) {
    good = writeRegs(*wire_, addr_, REG_OUTPUT + port, &out, 1);
    if (good) out_[port] = out;
  }
  unlock();
  return good;
}

int Tca6424a::read(uint8_t pin) {
  if (!ok_ || pin >= PINS || !lock()) return -1;
  uint8_t v = 0;
  const bool good = readRegs(*wire_, addr_, REG_INPUT + (pin >> 3), &v, 1);
  unlock();
  if (!good) return -1;
  return (v >> (pin & 7)) & 1;
}

bool Tca6424a::readAll(uint32_t* bits) {
  if (!ok_ || !bits || !lock()) return false;
  uint8_t v[3] = { 0, 0, 0 };
  const bool good = readRegs(*wire_, addr_, REG_INPUT, v, 3);
  unlock();
  if (!good) return false;
  *bits = (uint32_t)v[0] | ((uint32_t)v[1] << 8) | ((uint32_t)v[2] << 16);
  return true;
}
