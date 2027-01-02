// SPDX-License-Identifier: GPL-3.0-or-later
//
// Board class for meshpager_x2 (ESP32-S3R8 keypad handheld, LR2021 + AG3335).
//
// Nearly every rail and reset hangs off the TCA6424A expander on I2C0, and the
// unit only stays powered while the firmware holds PWR_HOLD (expander 20) high.
// The sequence follows the vendor's bring-up, with its delays:
//
//   initVariant() (before setup() and the USB console delay):
//     1. free a stuck I2C bus on both buses (9 SCL clocks + STOP), Wire.begin
//     2. adopt the expander's live registers, PWR_HOLD high
//   begin():
//     3. key / power key / card detect / IMU inputs
//     4. battery divider, sensor rail, SD rail (staggered), amp rail held off,
//        LoRa reset released
//     5. panel rail, panel reset pulse, 120 ms for the panel's own init
//     6. LoRa reset pulse (radio_init() pulses it again right before init)
//     7. GNSS rails, reset pulse, SLEEP_INT high, RTC_INT low
//
// Power off is a deep sleep with PWR_HOLD still high (the RTC keeps time), the
// logic lines pulled low first and then the rails switched off, woken by the
// power key (GPIO9, active high).
#pragma once

#include <Arduino.h>
#include <Wire.h>
#include <helpers/ESP32Board.h>
#include <driver/rtc_io.h>
#include "MeshPagerX2Config.h"
#include "Tca6424a.h"

class MeshPagerX2Board : public ESP32Board {
public:
  // Steps 1 and 2 above. Called from initVariant(); safe to call again.
  bool earlyPowerHold();
  void begin();

  // ---- power ----------------------------------------------------------------
  // Vendor shutdown order, then deep sleep woken by the power key only. Does
  // not return.
  void powerOff() override;
  void enterDeepSleep(uint32_t secs, int pin_wake_btn);
  uint16_t getBattMilliVolts() override;
  const char* getManufacturerName() const override { return "meshpager_x2"; }

  // ---- rails and resets (all on the expander; false = expander busy/absent) ----
  bool resetRadio();                 // pulse expander 22: low 10 ms, high, 10 ms
  bool setGpsPower(bool on);         // vendor GNSS power-up / power-down sequence
  bool gpsPowerIsOn() const { return gps_on_; }
  bool setSdPower(bool on);
  bool sdCardPresent();              // true when unknown: never tear down a live mount on an I2C blip
  bool charging();                   // charger STAT on expander 6
  int  usbIn();                      // USB power in on expander 19: 1, 0, or -1 unknown
  // Speaker amplifier. Off at boot; MeshPagerX2Audio switches it on for a chime or a
  // stream and off again after (an idle amp only hisses and drains).
  bool setAmpPower(bool on);

  // ---- inputs ---------------------------------------------------------------
  // All 24 expander inputs in one read (bit n = pin n). False on an I2C error.
  bool readExpanderInputs(uint32_t* bits) { return xp_.readAll(bits); }
  bool expanderOk() const { return xp_.ok(); }

  Tca6424a& expander() { return xp_; }

private:
  bool rail(uint8_t pin, bool on);
  bool gnssPowerUp();
  bool gnssPowerDown();
  void shutdownPeripherals();

  Tca6424a xp_;
  bool early_hold_ok_ = false;
  bool gps_on_ = false;
  uint16_t batt_mv_ = 0;
  uint32_t batt_ms_ = 0;
  bool chg_ = false;
  uint32_t chg_ms_ = 0;
  int8_t   usb_ = -1;
  uint32_t usb_ms_ = 0;
};
