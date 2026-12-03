// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <stdint.h>

// LoRa output power with an external PA after the radio chip (#955).
//
// NodePrefs.tx_power_dbm is always CHIP power, clamped to -9..MAX_LORA_TX_POWER
// everywhere it is stored or set (prefs file, companion protocol, CLI, backups).
// Only the touch UI shows and accepts OUTPUT power = chip + loraPaGainDb(). With a
// gain of 0 (every board without such a PA) nothing below changes any value.

#if defined(ATTAKY_MESH_SERIES) && defined(HAS_TOUCH_UI)
/** dB the fitted PA adds after the chip; 0 when there is none. */
int loraPaGainDb();
#else
static inline int loraPaGainDb() { return 0; }
#endif

static constexpr int LORA_NO_REGION_LIMIT = 127;

/** Regulatory output (conducted) power limit for a frequency, dBm, or
 *  LORA_NO_REGION_LIMIT. Only applied when loraPaGainDb() > 0, so it caps the PA
 *  boards without changing any existing one:
 *    433.05-434.79 MHz 10 dBm (EU 433 SRD); 863-870 MHz 14 dBm (EU 868), except
 *    869.4-869.65 MHz 27 dBm (the EU 500 mW sub-band); 902-928 MHz 30 dBm (US / AU 915). */
static inline int loraRegionOutputLimitDbm(float freq_mhz) {
  if (freq_mhz >= 433.05f && freq_mhz <= 434.79f) return 10;
  if (freq_mhz >= 869.4f && freq_mhz <= 869.65f) return 27;
  if (freq_mhz >= 863.0f && freq_mhz <= 870.0f) return 14;
  if (freq_mhz >= 902.0f && freq_mhz <= 928.0f) return 30;
  return LORA_NO_REGION_LIMIT;
}

/** Highest chip power the region allows at freq_mhz with the fitted PA, or
 *  LORA_NO_REGION_LIMIT when nothing beyond the chip's own range applies. */
static inline int loraRegionChipLimitDbm(float freq_mhz) {
  const int gain = loraPaGainDb();
  if (gain <= 0) return LORA_NO_REGION_LIMIT;
  const int lim = loraRegionOutputLimitDbm(freq_mhz);
  return lim == LORA_NO_REGION_LIMIT ? LORA_NO_REGION_LIMIT : lim - gain;
}

/** The chip power to program for a stored chip power at freq_mhz: unchanged unless a
 *  PA is fitted and the region caps its output. Never below the SX126x minimum. */
static inline int8_t loraEffectiveChipTxDbm(float freq_mhz, int chip_dbm) {
  const int lim = loraRegionChipLimitDbm(freq_mhz);
  if (lim == LORA_NO_REGION_LIMIT || chip_dbm <= lim) return (int8_t)chip_dbm;
  return (int8_t)(lim < -9 ? -9 : lim);
}
