// SPDX-License-Identifier: GPL-3.0-or-later
#include <Arduino.h>
#include "target.h"
#include <helpers/ArduinoHelpers.h>   // RadioNoiseListener

MeshPagerX2Board board;

// The radio has an SPI host to itself (the panel is on FSPI), so there is no
// bus sharing to arbitrate. RESET is on the expander (22): RadioLib gets NC and
// radio_init() pulses it through the board instead.
static SPIClass spi(HSPI);
RADIO_CLASS radio = new Module(P_LORA_NSS, P_LORA_DIO_1, P_LORA_RESET, P_LORA_BUSY, spi);
WRAPPER_CLASS radio_driver(radio, board);

ESP32RTCClock fallback_clock;
// The board RTC (0x32 on I2C0, INT on GPIO45) is an RX8900-class part with no
// driver in HardwareRtcClock, and the core probe at 0x32 would drive it as an
// RX8130CE (a different register map), so it is not used and CAP_HARDWARE_RTC
// stays 0. Time is the ESP32 clock plus the floor; power-off keeps PWR_HOLD
// high, so the ESP32 clock runs on through it (only a battery pull loses it).
ClockFloorRTC rtc_clock(fallback_clock);

// AG3335 on UART1. PIN_GPS_TX is the pin the ESP32 RECEIVES on (the core calls
// Serial1.setPins(PIN_GPS_TX, PIN_GPS_RX) and setPins takes (rx, tx)), same as
// the Pager's env.
MeshPagerX2Gps gps(Serial1, &rtc_clock, PIN_GPS_TX, PIN_GPS_RX, GPS_BAUD_RATE);
EnvironmentSensorManager sensors(gps);

void mpx2GpsPowerDown() { gps.powerDown(); }

#ifdef DISPLAY_CLASS
  DISPLAY_CLASS display;
#endif

// RF switch, driven by the LR2021 itself from DIO5 and DIO6. RadioLib's LR2021
// setRfSwitchTable() turns this table into a per-DIO "active in these modes"
// mask (SetDioFunction RF_SWITCH + SetDioRfSwitchConfig), the same mechanism
// the T-Display P4's LR2021 build uses. DIO8 is the IRQ line, so it is not here.
// A wrong table fails silently (TX power gone, RX deaf): check RSSI both ways.
static const uint32_t s_rfsw_dios[Module::RFSWITCH_MAX_PINS] = {
  MPX2_LR2021_RFSW_DIO_A, MPX2_LR2021_RFSW_DIO_B, RADIOLIB_NC, RADIOLIB_NC, RADIOLIB_NC,
};
static const Module::RfSwitchMode_t s_rfsw_table[] = {
  //  mode                  DIO5   DIO6
  { LR2021::MODE_STBY,    { LOW,  LOW  } },
  { LR2021::MODE_RX,      { HIGH, HIGH } },   // sub-GHz receive
  { LR2021::MODE_TX,      { LOW,  HIGH } },   // sub-GHz transmit
  { LR2021::MODE_RX_HF,   { LOW,  HIGH } },   // 2.4 GHz receive
  { LR2021::MODE_TX_HF,   { HIGH, HIGH } },   // 2.4 GHz transmit
  END_OF_MODE_TABLE,
};

bool radio_init() {
  fallback_clock.begin();

  // board.begin() already pulsed the reset; the vendor pulses it again right
  // before radio init (low 10 ms, high, 10 ms), and so does every radio_init()
  // (main.cpp retries once), so each attempt starts from a fresh chip.
  board.resetRadio();
  spi.begin(P_LORA_SCLK, P_LORA_MISO, P_LORA_MOSI, P_LORA_NSS);
  // std_init() applies LR2021_TCXO_VOLTAGE (3.0 V on DIO3, from MeshPagerX2Config.h)
  // and falls back to crystal mode on -707/-706.
  if (!radio.std_init(nullptr)) return false;
  radio.setRfSwitchTable(s_rfsw_dios, s_rfsw_table);
  return true;
}

mesh::LocalIdentity radio_new_identity() {
  RadioNoiseListener rng(radio);
  return mesh::LocalIdentity(&rng);
}

bool wadaGpsMotion(float* speed_kmh, float* course_deg) {
  return gps.motion(speed_kmh, course_deg);
}
