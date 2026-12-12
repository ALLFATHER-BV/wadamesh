// SPDX-License-Identifier: GPL-3.0-or-later
#include "AttakyPager.h"

#if defined(ATTAKY_MESH_SERIES) && defined(ESP32)

#include <Arduino.h>
#include <Wire.h>
#include "AttakySharedI2C.h"

// The Pager's vibration motor hangs off the board's AW9523 @0x59, port 1 bit 4. The
// same expander carries the front buttons (P00-P07, AttakyMeshSeriesKeys.cpp) and the
// touch reset (P13, AttakyMeshSeriesTouch.cpp), so every write is a read-modify-write
// of P14 alone, done under one hold of the shared-bus lock.
static const uint8_t AW9523_ADDR        = 0x59;
static const uint8_t AW9523_REG_OUT_P1  = 0x03;
static const uint8_t AW9523_REG_CFG_P1  = 0x05;   // 0 = output
static const uint8_t AW9523_REG_LEDM_P1 = 0x13;   // 1 = GPIO mode
static const uint8_t MOTOR_BIT          = (1u << 4);

static bool s_motor_ready = false;

static bool awRead(uint8_t reg, uint8_t* val) {
  Wire.beginTransmission(AW9523_ADDR);
  Wire.write(reg);
  if (Wire.endTransmission(false) != 0) return false;
  if (Wire.requestFrom((int)AW9523_ADDR, 1) != 1) return false;
  *val = (uint8_t)Wire.read();
  return true;
}

static bool awUpdateBit(uint8_t reg, uint8_t bit, bool set) {
  uint8_t v = 0;
  if (!awRead(reg, &v)) return false;
  const uint8_t nv = set ? (uint8_t)(v | bit) : (uint8_t)(v & ~bit);
  if (nv == v) return true;
  Wire.beginTransmission(AW9523_ADDR);
  Wire.write(reg);
  Wire.write(nv);
  return Wire.endTransmission() == 0;
}

void attakyPagerMotor(bool on) {
  if (!attakyPagerDetected()) return;
  if (!attakyI2cLock(30)) return;
  bool ok = true;
  if (!s_motor_ready) {
    ok &= awUpdateBit(AW9523_REG_OUT_P1,  MOTOR_BIT, false);   // off before it becomes an output
    ok &= awUpdateBit(AW9523_REG_LEDM_P1, MOTOR_BIT, true);
    ok &= awUpdateBit(AW9523_REG_CFG_P1,  MOTOR_BIT, false);
    s_motor_ready = ok;
  }
  if (ok) awUpdateBit(AW9523_REG_OUT_P1, MOTOR_BIT, on);
  attakyI2cUnlock();
}

#else

void attakyPagerMotor(bool) {}

#endif
