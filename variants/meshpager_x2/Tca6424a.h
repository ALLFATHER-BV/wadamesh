// SPDX-License-Identifier: GPL-3.0-or-later
//
// Minimal TCA6424A (24-bit I2C I/O expander) driver for meshpager_x2.
//
// Almost every rail, reset and status line of this board sits on this chip, so
// the driver is written to never glitch a pin it was not asked to change:
//  - begin() SEEDS its output and direction shadows from the chip instead of
//    writing defaults. The chip survives a CPU reset, so after a warm reset it
//    is still holding the power on (expander 20) and still driving the panel,
//    radio and GNSS lines: rewriting the power-on defaults would drop the power
//    hold or pulse a reset.
//  - an output's level is written BEFORE its direction flips to output, so the
//    pin comes up at the requested level, never at the register's old value.
//  - every access takes one recursive mutex, so the UI task, the radio task and
//    a battery read can share the chip.
//
// Pin index = port * 8 + bit (P00 = 0 ... P27 = 23), as in MeshPagerX2Config.h.
#pragma once

#include <Arduino.h>
#include <Wire.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>

class Tca6424a {
public:
  static constexpr uint8_t PINS = 24;

  // Registers (command byte bit 7 = auto-increment across the 3 ports).
  static constexpr uint8_t REG_INPUT    = 0x00;
  static constexpr uint8_t REG_OUTPUT   = 0x04;
  static constexpr uint8_t REG_POLARITY = 0x08;
  static constexpr uint8_t REG_CONFIG   = 0x0C;   // 1 = input, 0 = output
  static constexpr uint8_t AUTO_INC     = 0x80;

  bool begin(TwoWire& wire, uint8_t addr);
  bool ok() const { return ok_; }

  // Output level first, then direction: the pin starts at `level`.
  bool output(uint8_t pin, bool level);
  bool input(uint8_t pin);
  bool write(uint8_t pin, bool level);
  // -1 = I2C error (distinguishable from a real 0/1).
  int  read(uint8_t pin);
  // All 24 inputs in one transaction (bit n = pin n). False on I2C error.
  bool readAll(uint32_t* bits);

  // Raw register helpers (no shadows, no lock).
  static bool readRegs(TwoWire& wire, uint8_t addr, uint8_t reg, uint8_t* buf, uint8_t n);
  static bool writeRegs(TwoWire& wire, uint8_t addr, uint8_t reg, const uint8_t* buf, uint8_t n);

private:
  bool lock();
  void unlock();

  TwoWire* wire_ = nullptr;
  uint8_t addr_ = 0;
  bool ok_ = false;
  uint8_t out_[3] = { 0xFF, 0xFF, 0xFF };   // chip power-on defaults
  uint8_t cfg_[3] = { 0xFF, 0xFF, 0xFF };
  SemaphoreHandle_t mutex_ = nullptr;
};
