// SPDX-License-Identifier: GPL-3.0-or-later
// T-Display P4 accelerometer (ICM-20948 or QMI8658) -- see P4Imu.h.
#if defined(HAS_TDISPLAY_P4)

#include "P4Imu.h"
#include "P4I2c1.h"
#include <Arduino.h>
#include <Wire.h>

namespace {

// Bus waits: the probe can afford to wait for a sound to finish a transfer; a
// poll from the UI loop cannot, and just skips that sample.
constexpr uint32_t kProbeWaitMs = 50;
constexpr uint32_t kReadWaitMs  = 8;

// ---- ICM-20948 (bank 0 unless noted) ----
constexpr uint8_t kIcmAddr        = 0x68;
constexpr uint8_t kIcmWhoAmI      = 0x00;   // 0xEA
constexpr uint8_t kIcmId          = 0xEA;
constexpr uint8_t kIcmPwrMgmt1    = 0x06;   // [7] reset, [6] sleep, [2:0] clock (1 = auto)
constexpr uint8_t kIcmPwrMgmt2    = 0x07;   // [5:3] accel off, [2:0] gyro off
constexpr uint8_t kIcmAccelXoutH  = 0x2D;   // 6 bytes, big-endian X/Y/Z
constexpr uint8_t kIcmBankSel     = 0x7F;   // [5:4] user bank
// bank 2
constexpr uint8_t kIcmAccelDiv1   = 0x10;
constexpr uint8_t kIcmAccelDiv2   = 0x11;
constexpr uint8_t kIcmAccelConfig = 0x14;   // [5:3] DLPFCFG, [2:1] FS, [0] FCHOICE
// ±2 g, DLPF on (cfg 6, ~9 Hz bandwidth: tilt is slow, hand tremor is not),
// 1125 / (1 + 19) = 56 Hz.
constexpr uint8_t kIcmAccelCfgVal = (6 << 3) | (0 << 1) | 1;
constexpr uint8_t kIcmDivVal      = 19;

// ---- QMI8658 (register use as variants/thinknode_m9/M9Imu.cpp) ----
constexpr uint8_t kQmiAddr       = 0x6A;
constexpr uint8_t kQmiWhoAmI     = 0x00;   // 0x05
constexpr uint8_t kQmiId         = 0x05;
constexpr uint8_t kQmiCtrl1      = 0x02;
constexpr uint8_t kQmiCtrl2      = 0x03;
constexpr uint8_t kQmiCtrl3      = 0x04;
constexpr uint8_t kQmiCtrl5      = 0x06;
constexpr uint8_t kQmiCtrl7      = 0x08;
constexpr uint8_t kQmiStatus0    = 0x2E;
constexpr uint8_t kQmiAxL        = 0x35;
constexpr uint8_t kQmiResetOk    = 0x4D;
constexpr uint8_t kQmiReset      = 0x60;
constexpr uint8_t kQmiCtrl1Val   = 0x40;   // ADDR_AI: burst reads walk the registers
constexpr uint8_t kQmiCtrl2Val   = 0x07;   // ±2 g, 62.5 Hz
constexpr uint8_t kQmiCtrl5Val   = 0x01;   // accel low-pass on

constexpr float    kGPerLsb       = 1.0f / 16384.0f;   // ±2 g on both parts
constexpr uint32_t kWakeSettleMs  = 60;
constexpr int      kMaxBusErrors  = 8;

enum Chip : uint8_t { CHIP_NONE, CHIP_ICM20948, CHIP_QMI8658 };

Chip     s_chip     = CHIP_NONE;
bool     s_probed   = false;
bool     s_awake    = false;
uint32_t s_wake_ms  = 0;
int      s_errors   = 0;
TwoWire* s_w        = nullptr;   // valid only between acquire and release

bool wr(uint8_t addr, uint8_t reg, uint8_t val) {
  s_w->beginTransmission(addr);
  s_w->write(reg);
  s_w->write(val);
  return s_w->endTransmission() == 0;
}

bool rd(uint8_t addr, uint8_t reg, uint8_t* out, uint8_t n) {
  s_w->beginTransmission(addr);
  s_w->write(reg);
  if (s_w->endTransmission(false) != 0) return false;
  if (s_w->requestFrom((int)addr, (int)n) != n) return false;
  for (uint8_t i = 0; i < n; ++i) out[i] = (uint8_t)s_w->read();
  return true;
}

// Zero-length write: an absent address NACKs quietly (i2c_master_probe), where a
// register read would log an I2C error for every miss.
bool ping(uint8_t addr) {
  s_w->beginTransmission(addr);
  return s_w->endTransmission() == 0;
}

bool acquire(uint32_t wait_ms) {
  s_w = p4I2c1Acquire(P4_I2C1_AUDIO, wait_ms);
  return s_w != nullptr;
}
void release() {
  s_w = nullptr;
  p4I2c1Release();
}

bool icmBank(uint8_t bank) { return wr(kIcmAddr, kIcmBankSel, (uint8_t)(bank << 4)); }

bool icmSetup() {
  uint8_t id = 0;
  if (!icmBank(0) || !rd(kIcmAddr, kIcmWhoAmI, &id, 1) || id != kIcmId) return false;
  if (!wr(kIcmAddr, kIcmPwrMgmt1, 0x80)) return false;   // device reset
  delay(15);
  if (!icmBank(0)) return false;
  if (!wr(kIcmAddr, kIcmPwrMgmt1, 0x01)) return false;   // awake, auto clock
  delay(2);
  if (!wr(kIcmAddr, kIcmPwrMgmt2, 0x07)) return false;   // accel on, gyro off
  if (!icmBank(2)) return false;
  bool ok = wr(kIcmAddr, kIcmAccelDiv1, 0) && wr(kIcmAddr, kIcmAccelDiv2, kIcmDivVal) &&
            wr(kIcmAddr, kIcmAccelConfig, kIcmAccelCfgVal);
  uint8_t cfg = 0;
  ok = ok && rd(kIcmAddr, kIcmAccelConfig, &cfg, 1) && cfg == kIcmAccelCfgVal;
  return icmBank(0) && ok;
}

bool qmiSetup() {
  uint8_t id = 0;
  if (!rd(kQmiAddr, kQmiWhoAmI, &id, 1) || id != kQmiId) return false;
  if (!wr(kQmiAddr, kQmiReset, 0xB0)) return false;
  uint8_t ok = 0;
  for (int i = 0; i < 16; ++i) {   // ~15 ms on the A, up to ~150 ms on the C
    delay(10);
    if (rd(kQmiAddr, kQmiResetOk, &ok, 1) && ok == 0x80) break;
  }
  if (ok != 0x80) return false;
  if (!wr(kQmiAddr, kQmiCtrl1, kQmiCtrl1Val) || !wr(kQmiAddr, kQmiCtrl2, kQmiCtrl2Val) ||
      !wr(kQmiAddr, kQmiCtrl3, 0x00) || !wr(kQmiAddr, kQmiCtrl5, kQmiCtrl5Val) ||
      !wr(kQmiAddr, kQmiCtrl7, 0x01)) return false;
  uint8_t c1 = 0;
  return rd(kQmiAddr, kQmiCtrl1, &c1, 1) && c1 == kQmiCtrl1Val;
}

// Bus held by the caller.
bool sleepLocked(bool sleep) {
  if (s_chip == CHIP_ICM20948) {
    return icmBank(0) && wr(kIcmAddr, kIcmPwrMgmt1, sleep ? 0x41 : 0x01);
  }
  if (s_chip == CHIP_QMI8658) {
    // CTRL7 aEN, then CTRL1 SensorDisable (bit 0) -- the part's real power-down.
    if (sleep) return wr(kQmiAddr, kQmiCtrl7, 0x00) && wr(kQmiAddr, kQmiCtrl1, kQmiCtrl1Val | 0x01);
    return wr(kQmiAddr, kQmiCtrl1, kQmiCtrl1Val) && wr(kQmiAddr, kQmiCtrl7, 0x01);
  }
  return false;
}

}  // namespace

bool p4ImuBegin() {
  if (s_probed) return s_chip != CHIP_NONE;
  if (!acquire(kProbeWaitMs)) return false;   // busy: try again next call
  if (ping(kIcmAddr) && icmSetup()) {
    s_chip = CHIP_ICM20948;
  } else if (ping(kQmiAddr) && qmiSetup()) {
    s_chip = CHIP_QMI8658;
  }
  s_probed = true;
  // Parked until auto-rotate asks for a reading.
  if (s_chip != CHIP_NONE && sleepLocked(true)) s_awake = false;
  release();
  if (s_chip == CHIP_NONE) printf("[P4IMU] no accelerometer at 0x68/0x6A on Wire1 20/21\n");
  else printf("[P4IMU] %s found (accel only, +/-2 g)\n", p4ImuName());
  return s_chip != CHIP_NONE;
}

bool p4ImuPresent() { return s_chip != CHIP_NONE; }

const char* p4ImuName() {
  switch (s_chip) {
    case CHIP_ICM20948: return "ICM-20948";
    case CHIP_QMI8658:  return "QMI8658";
    default:            return "";
  }
}

bool p4ImuReadAccelG(float* x, float* y, float* z) {
  if (s_chip == CHIP_NONE) return false;
  if (!acquire(kReadWaitMs)) return false;
  const uint32_t now = millis();
  bool ok = true;
  if (!s_awake) {
    ok = sleepLocked(false);
    if (ok) { s_awake = true; s_wake_ms = now; }
  }
  bool fresh = false;
  int16_t r[3] = {0, 0, 0};
  if (ok && (now - s_wake_ms) >= kWakeSettleMs) {
    uint8_t b[6];
    if (s_chip == CHIP_ICM20948) {
      ok = rd(kIcmAddr, kIcmAccelXoutH, b, 6);
      if (ok) {
        for (int i = 0; i < 3; ++i) r[i] = (int16_t)(((uint16_t)b[2 * i] << 8) | b[2 * i + 1]);
        fresh = true;
      }
    } else {
      uint8_t st = 0;
      ok = rd(kQmiAddr, kQmiStatus0, &st, 1);
      if (ok && (st & 0x01)) {
        ok = rd(kQmiAddr, kQmiAxL, b, 6);
        if (ok) {
          for (int i = 0; i < 3; ++i) r[i] = (int16_t)((uint16_t)b[2 * i] | ((uint16_t)b[2 * i + 1] << 8));
          fresh = true;
        }
      }
    }
  }
  release();
  if (!ok) {
    if (++s_errors >= kMaxBusErrors) {
      // Lost it: probe again from scratch on the next p4ImuBegin().
      printf("[P4IMU] %s stopped answering, will re-probe\n", p4ImuName());
      s_chip = CHIP_NONE;
      s_probed = false;
      s_awake = false;
      s_errors = 0;
    }
    return false;
  }
  s_errors = 0;
  if (!fresh) return false;
  if (x) *x = r[0] * kGPerLsb;
  if (y) *y = r[1] * kGPerLsb;
  if (z) *z = r[2] * kGPerLsb;
  return true;
}

void p4ImuSleep(bool sleep) {
  if (!sleep || s_chip == CHIP_NONE || !s_awake) return;
  if (!acquire(kReadWaitMs)) return;   // busy: the next call tries again
  if (sleepLocked(true)) s_awake = false;
  release();
}

#endif  // HAS_TDISPLAY_P4
