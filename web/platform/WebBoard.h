#pragma once
// The web board: mesh::MainBoard for a host. No battery, no GPIO, no radio front end.
#include <MeshCore.h>
#if defined(WADA_ZERO_DESKTOP)
#include "zero_battery.h"   // the Cardputer Zero's HDMI desktop app: its fuel gauge (web/zero)
#endif
class WebBoard : public mesh::MainBoard {
public:
#if defined(WADA_ZERO_DESKTOP)
  // 0 (no reading) while no gauge answers, rather than zero_battery's stand-in figures.
  uint16_t getBattMilliVolts() override { return zeroBattery().valid ? (uint16_t)zeroBattery().mv : 0; }
  int getBattStateOfCharge() { return zeroBattery().valid ? zeroBattery().soc : -1; }
  int externalPowerPresent() { return zeroBattery().valid ? (zeroBattery().external ? 1 : 0) : -1; }
  const char* getManufacturerName() const override { return "M5Stack Cardputer Zero (HDMI)"; }
#else
  uint16_t getBattMilliVolts() override { return 0; }      // CAP_BATTERY 0: never shown
  const char* getManufacturerName() const override { return "wadamesh web"; }
#endif
  void reboot() override;                                   // web/platform/host_main.cpp
  void powerOff() override;
  uint8_t getStartupReason() const override { return BD_STARTUP_NORMAL; }
};
// CAP_NATIVE_KEYBOARD: the phone's own keyboard types (web/platform/WebKeyboard.cpp).
bool boardNativeKeyboard();
