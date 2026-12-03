// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <stdint.h>

// Attaky "Expand: LoRa Pager 1.0" (EBYTE E22-900M22S) and "LoRa Pager 1W 1.0"
// (E22-900M30S, SX1262 + external PA) support, #955. Both share one pinout and are
// found at radio_init() by their oscillator: the Junior's Ra-01SH has a crystal, the
// E22 modules a TCXO powered from DIO3. The two Pagers cannot be told apart, so the
// user picks one in Radio settings (touchPrefsGetAttakyExpModule()).
//   RXEN  IO15  HIGH = RX, LOW = TX (driven by RadioLib once a Pager is found)
//   SD CS IO39  on the LoRa SPI bus (IO5/6/7)
//   Buzzer IO40 passive, ~4 kHz resonance
//   Vibration motor: AW9523 @0x59, P14

#define ATTAKY_PAGER_RXEN_PIN  15
#define ATTAKY_PAGER_SD_CS_PIN 39

// Nominal PA gain of the E22-900M30S (22 dBm drive -> ~30 dBm out). Datasheet figure,
// not yet measured on this module: measure on hardware and adjust.
#ifndef ATTAKY_PAGER_1W_PA_GAIN_DB
  #define ATTAKY_PAGER_1W_PA_GAIN_DB 8
#endif

class SPIClass;

/** True when the last radio_init() brought the radio up on the TCXO path (a Pager is fitted). */
bool attakyPagerDetected();

/** The LoRa SPI bus the Pager's microSD slot shares, or nullptr when no Pager is fitted
 *  (the Junior has no card slot, so SD must never be started there). */
SPIClass* attakySharedSPI();

/** Run the Pager's vibration motor (AW9523 P14). No-op without a Pager. */
void attakyPagerMotor(bool on);
