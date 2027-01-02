// SPDX-License-Identifier: GPL-3.0-or-later
//
// meshpager_x2 target wiring: LR2021 on its own SPI host (HSPI: SCK3 MOSI4 MISO5,
// NSS6, BUSY8, IRQ = chip DIO8 on GPIO7, reset on expander 22, RF switch on
// chip DIO5/DIO6), AG3335 GNSS on UART1, the SPI TFT on FSPI, and the board's
// TCA6424A rails.
#pragma once

#define RADIOLIB_STATIC_ONLY 1
#include <RadioLib.h>
#include "MeshPagerX2Config.h"
// CustomLR2021::std_init() reads LR2021_TCXO_VOLTAGE; the value (3.0 V, on
// DIO3) lives with the other board values in MeshPagerX2Config.h.
#ifndef LR2021_TCXO_VOLTAGE
  #define LR2021_TCXO_VOLTAGE MPX2_LR2021_TCXO_VOLTAGE
#endif
#include <helpers/radiolib/RadioLibWrappers.h>
#include <helpers/radiolib/CustomLR2021Wrapper.h>
#include "MeshPagerX2Board.h"
#include <helpers/AutoDiscoverRTCClock.h>
#include "../../src/helpers/ClockFloorRTC.h"   // monotonic send-timestamp floor (issue #89)
#include <helpers/SensorManager.h>
#include "helpers/sensors/EnvironmentSensorManager.h"
#include "helpers/sensors/MicroNMEALocationProvider.h"
#include "MeshPagerX2Gps.h"
#ifdef DISPLAY_CLASS
  #include "MeshPagerX2Display.h"
#endif

// The core wrapper plus the two things the T-Display P4's LR2021 build found
// it needs: an RX-done check that reads the chip's IRQ flags, and a boosted-gain
// state that reflects what the chip was last told.
class MeshPagerX2LR2021Wrapper : public CustomLR2021Wrapper {
public:
  MeshPagerX2LR2021Wrapper(CustomLR2021& radio, mesh::MainBoard& board)
      : CustomLR2021Wrapper(radio, board) {}

  bool pollRxDone() override {
    return (static_cast<CustomLR2021*>(_radio)->getIrqFlags() & RADIOLIB_LR2021_IRQ_RX_DONE) != 0;
  }

  bool setRxBoostedGainMode(bool enabled) override {
    const bool applied = CustomLR2021Wrapper::setRxBoostedGainMode(enabled);
    if (applied) _rx_boosted = enabled;
    return applied;
  }

  bool getRxBoostedGainMode() const override { return _rx_boosted; }

private:
#if defined(LR2021_RX_BOOSTED_GAIN) && LR2021_RX_BOOSTED_GAIN
  bool _rx_boosted = true;
#else
  bool _rx_boosted = false;
#endif
};

extern MeshPagerX2Board board;
extern WRAPPER_CLASS radio_driver;
extern RADIO_CLASS radio;
extern ClockFloorRTC rtc_clock;
extern EnvironmentSensorManager sensors;

#ifdef DISPLAY_CLASS
  extern DISPLAY_CLASS display;
#endif

bool radio_init();
mesh::LocalIdentity radio_new_identity();
void mpx2GpsPowerDown();   // GPS switched off / power-off; begin() restores the rail
// Speed/course over ground for the Lua host (HAS_GPS_MOTION).
bool wadaGpsMotion(float* speed_kmh, float* course_deg);
