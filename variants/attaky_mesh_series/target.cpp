// SPDX-License-Identifier: GPL-3.0-or-later

#include <Arduino.h>
#include "target.h"

namespace {
struct BootTrace {
  BootTrace() { set_boot_phase(1); }
} _boot_trace;
}

AttakyMeshSeriesBoard board;

#if defined(P_LORA_SCLK)
  static SPIClass spi;
  RADIO_CLASS radio = new Module(P_LORA_NSS, P_LORA_DIO_1, P_LORA_RESET, P_LORA_BUSY, spi);
#else
  RADIO_CLASS radio = new Module(P_LORA_NSS, P_LORA_DIO_1, P_LORA_RESET, P_LORA_BUSY);
#endif

WRAPPER_CLASS radio_driver(radio, board);

ESP32RTCClock fallback_clock;
ClockFloorRTC        rtc_clock(fallback_clock);

#if ENV_INCLUDE_GPS
  #include <helpers/sensors/MicroNMEALocationProvider.h>
  NmeaGpsDriver gps_driver(Serial1);
  MicroNMEALocationProvider nmea(gps_driver, &rtc_clock);
  EnvironmentSensorManager sensors = EnvironmentSensorManager(nmea);
#else
  EnvironmentSensorManager sensors;
#endif

#ifdef DISPLAY_CLASS
  DISPLAY_CLASS display(NULL);
  MomentaryButton user_btn(PIN_USER_BTN, 1000, true);
#endif

float attaky_radio_tcxo_v = 0.0f;
static bool s_pager_detected = false;

bool attakyPagerDetected() { return s_pager_detected; }

SPIClass* attakySharedSPI() {
#if defined(P_LORA_SCLK)
  return s_pager_detected ? &spi : nullptr;
#else
  return nullptr;
#endif
}

static bool radioStdInit() {
#if defined(P_LORA_SCLK)
  return radio.std_init(&spi);
#else
  return radio.std_init();
#endif
}

// A TCXO module started on the crystal path has no reference clock, which shows up
// either as a failed begin() or as oscillator / PLL errors on an otherwise "good" start.
static bool radioClockFaulted() {
  return (radio.getDeviceErrors() & (RADIOLIB_SX126X_XOSC_START_ERR | RADIOLIB_SX126X_PLL_CALIB_ERR |
                                     RADIOLIB_SX126X_PLL_LOCK_ERR)) != 0;
}

// Expansion detection (#955). The Junior's Ra-01SH is clocked by a crystal; the Pager
// and Pager 1W (EBYTE E22) by a TCXO that DIO3 must power at 1.8 V. The crystal path
// runs first and, when it works, is exactly what this board always did. Otherwise the
// TCXO path is tried: begin() resets the chip itself, and if a crystal part ends up here
// RadioLib falls back to XTAL and clears tcxoVoltage, so only a real TCXO start counts.
// SX126X_DIO3_TCXO_VOLTAGE is this variable (platformio.ini) so MeshCore's std_init()
// can be reused unchanged for both paths.
bool radio_init() {
  fallback_clock.begin();
  rtc_clock.begin(Wire);

  s_pager_detected = false;
  attaky_radio_tcxo_v = 0.0f;
  // A Pager's microSD sits on this bus: keep its CS from floating low while the radio is
  // probed. Only a weak pull-up, released again below if no Pager turns up.
  pinMode(ATTAKY_PAGER_SD_CS_PIN, INPUT_PULLUP);
  if (radioStdInit() && !radioClockFaulted()) {
    pinMode(ATTAKY_PAGER_SD_CS_PIN, INPUT);
    Serial.println("Attaky: LoRa Junior (Ra-01SH, crystal) detected");
    return true;
  }

  attaky_radio_tcxo_v = 1.8f;
  const bool ok = radioStdInit();
  s_pager_detected = ok && radio.tcxoVoltage > 0.0f;
  if (s_pager_detected) {
    radio.setRfSwitchPins(ATTAKY_PAGER_RXEN_PIN, RADIOLIB_NC);   // RadioLib drives RXEN HIGH in RX, LOW in TX
    pinMode(ATTAKY_PAGER_SD_CS_PIN, OUTPUT);
    digitalWrite(ATTAKY_PAGER_SD_CS_PIN, HIGH);   // card deselected until SD.begin()
    Serial.println("Attaky: LoRa Pager / Pager 1W (E22, TCXO 1.8 V) detected");
  } else if (ok) {
    pinMode(ATTAKY_PAGER_SD_CS_PIN, INPUT);
    Serial.println("Attaky: LoRa Junior (Ra-01SH, crystal) detected on retry");
  } else {
    pinMode(ATTAKY_PAGER_SD_CS_PIN, INPUT);
    Serial.println("Attaky: no LoRa expansion answered");
  }
  return ok;
}

mesh::LocalIdentity radio_new_identity() {
  RadioNoiseListener rng(radio);
  return mesh::LocalIdentity(&rng);
}
