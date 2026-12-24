// SPDX-License-Identifier: GPL-3.0-or-later

#include "../variants/thinknode_m9/M9RxDutyCycle.h"

#include <cassert>
#include <limits>

int main() {
  constexpr double tick_us = 1000000.0 / 32768.0;
  constexpr uint32_t transition_us = 6000;
  M9RxDutyCycle window{};
  assert(m9RxDutyCycle(8, 62.5f, 32, transition_us, window));
  assert(window.sleep_ticks == 581);
  assert(window.rx_ticks == 2612);
  assert(!m9RxDutyCycle(6, 250.0f, 16, transition_us, window));
  assert(!m9RxDutyCycle(8, 0.0f, 32, transition_us, window));
  assert(!m9RxDutyCycle(8, std::numeric_limits<float>::quiet_NaN(), 32, transition_us, window));

  const float bandwidths[] = {62.5f, 125.0f, 250.0f, 500.0f};
  for (uint8_t sf = 5; sf <= 12; ++sf) {
    const uint16_t preamble = sf <= 8 ? 32 : 16;
    for (float bw_khz : bandwidths) {
      const double symbol_us = 1000.0 * (1u << sf) / bw_khz;
      const bool supported = m9RxDutyCycle(sf, bw_khz, preamble, transition_us, window);
      assert(supported == ((5.8 * symbol_us - transition_us) >= 9 * tick_us));
      if (!supported) continue;

      assert(window.sleep_ticks * tick_us >= 250.0);
      assert(window.sleep_ticks * tick_us + transition_us <= 5.8 * symbol_us);
      assert((2 * window.rx_ticks + window.sleep_ticks) * tick_us >=
             (preamble + 11.0) * std::ceil(symbol_us) + 1000.0);
    }
  }
}
