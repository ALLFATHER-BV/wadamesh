// SPDX-License-Identifier: MIT
// Timing adapted from IoTThinks/MeshCore PowerSaving-v18.
#pragma once

#include <cmath>
#include <cstdint>

struct M9RxDutyCycle {
  uint32_t rx_ticks;
  uint32_t sleep_ticks;
};

inline bool m9RxDutyCycle(uint8_t sf, float bw_khz, uint16_t preamble,
                          uint32_t transition_us, M9RxDutyCycle& window) {
  if (sf < 5 || sf > 12 || !std::isfinite(bw_khz) || bw_khz <= 0 ||
      (preamble != 16 && preamble != 32)) return false;

  constexpr double ticks_per_us = 32768.0 / 1000000.0;
  constexpr double max_ticks = 0xFFFFFF;
  const double symbol_us = 1000.0 * (1u << sf) / bw_khz;

  // Balanced P16 leaves 10.2 symbols for preamble detection.
  const double sleep = std::floor((5.8 * symbol_us - transition_us) * ticks_per_us);
  if (sleep < std::ceil(250.0 * ticks_per_us) || sleep > max_ticks) return false;

  // Extend RX to cover the configured preamble and header on the LR1110's RTC.
  const double extended = ((preamble + 11.0) * std::ceil(symbol_us) + 1000.0) * ticks_per_us;
  const double rx = std::ceil((extended - sleep) / 2.0);
  if (rx < 1 || rx > max_ticks) return false;

  window = {static_cast<uint32_t>(rx), static_cast<uint32_t>(sleep)};
  return true;
}
