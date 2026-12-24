// SPDX-License-Identifier: MIT
// Timing adapted from IoTThinks/MeshCore PowerSaving-v18.
#pragma once

#include <cmath>
#include <cstdint>

struct SX1262RxDutyCycle {
  uint32_t rx_us;
  uint32_t sleep_us;
};

inline bool sx1262RxDutyCycle(uint8_t sf, float bw_khz, uint32_t transition_us,
                            SX1262RxDutyCycle& out) {
  if (sf < 5 || sf > 12 || !std::isfinite(bw_khz) || bw_khz <= 0) return false;

  constexpr uint32_t max_ticks = 0xFFFFFF;
  constexpr double tick_us = 15.625;
  constexpr uint32_t min_sleep_ticks = 16;  // 250 us after RadioLib subtracts the transition
  const double symbol_ticks = 64.0 * (1u << sf) / bw_khz;
  const double header_symbols = (sf <= 6 ? 6.25 : 4.25) + 8.0 + 1.0;
  const double ticks_for_p32 = std::ceil((32.0 + header_symbols) * symbol_ticks);
  if (ticks_for_p32 > max_ticks) return false;

  // Balanced P16 leaves 10.2 preamble symbols to catch. Floor the programmed sleep
  // so quantization cannot reduce that margin.
  const double sleep_budget_ticks = 5.8 * symbol_ticks - transition_us / tick_us;
  if (sleep_budget_ticks < min_sleep_ticks) return false;
  const uint32_t sleep_ticks = static_cast<uint32_t>(sleep_budget_ticks);
  const uint32_t ticks_for_p16 =
      static_cast<uint32_t>(std::ceil((16.0 + header_symbols) * symbol_ticks));
  const uint32_t nominal_rx_ticks = (ticks_for_p16 - sleep_ticks + 1u) / 2u;

  // The measured SX1262 reload uses the low RX bits. Start at remainder 1 and
  // increase it only until the timer also covers a 32-symbol sender's header.
  uint32_t rx_ticks = ((nominal_rx_ticks + 62u) & ~63u) + 1u;
  for (; rx_ticks <= max_ticks && (rx_ticks & 63u) <= 62u; ++rx_ticks) {
    const uint32_t reload = (sleep_ticks + 2u * (rx_ticks & 0xFFFFu) +
                             ((rx_ticks & 63u) << 18u)) & max_ticks;
    if (reload >= ticks_for_p32) {
      // Round up to undo RadioLib's truncating microsecond-to-tick conversion.
      out = {(rx_ticks * 125u + 7u) / 8u, transition_us + (sleep_ticks * 125u + 7u) / 8u};
      return true;
    }
  }
  return false;
}
