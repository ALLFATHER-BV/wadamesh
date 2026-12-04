// SPDX-License-Identifier: GPL-3.0-or-later

#include <cassert>
#include <limits>

#include "../include/SX1262RxDutyCycle.h"

static void checkProfile(uint8_t sf, float bw_khz, uint32_t transition_us) {
  SX1262RxDutyCycle periods{};
  const double symbol_us = 1000.0 * (1u << sf) / bw_khz;
  const bool supported = sx1262RxDutyCycle(sf, bw_khz, transition_us, periods);
  if (5.8 * symbol_us < transition_us + 250u) {
    assert(!supported);
    return;
  }
  assert(supported);

  const uint32_t rx_ticks = periods.rx_us * 8u / 125u;
  const uint32_t sleep_ticks = (periods.sleep_us - transition_us) * 8u / 125u;
  const double sleep_us = sleep_ticks * 15.625;
  assert(sleep_us >= 250.0);
  assert(sleep_us + transition_us <= 5.8 * symbol_us);
  assert(sleep_us + transition_us + 15.625 > 5.8 * symbol_us);

  const double header_symbols = (sf <= 6 ? 6.25 : 4.25) + 8.0 + 1.0;
  assert((2u * rx_ticks + sleep_ticks) * 15.625 >= (16.0 + header_symbols) * symbol_us);
  const uint32_t reload = (sleep_ticks + 2u * (rx_ticks & 0xFFFFu) +
                           ((rx_ticks & 63u) << 18u)) & 0xFFFFFFu;
  assert(reload * 15.625 >= (32.0 + header_symbols) * symbol_us);
}

int main() {
  constexpr uint32_t transition_us = 6000;
  SX1262RxDutyCycle periods{};
  assert(sx1262RxDutyCycle(8, 62.5f, transition_us, periods));
  assert(periods.rx_us == 52016 && periods.sleep_us == 23750);
  assert(!sx1262RxDutyCycle(6, 250.0f, transition_us, periods));
  assert(sx1262RxDutyCycle(8, 62.5f, 23506, periods));
  assert(periods.sleep_us - 23506 == 250);
  assert(!sx1262RxDutyCycle(8, 62.5f, 23507, periods));

  constexpr float bandwidths[] = {7.8f, 20.8f, 62.5f, 125.0f, 250.0f, 500.0f};
  for (uint8_t sf = 5; sf <= 12; ++sf) {
    for (float bw_khz : bandwidths) {
      checkProfile(sf, bw_khz, transition_us);
      checkProfile(sf, bw_khz, 1000);
    }
  }

  assert(!sx1262RxDutyCycle(4, 62.5f, transition_us, periods));
  assert(!sx1262RxDutyCycle(13, 62.5f, transition_us, periods));
  assert(!sx1262RxDutyCycle(8, 0.0f, transition_us, periods));
  assert(!sx1262RxDutyCycle(8, -1.0f, transition_us, periods));
  assert(!sx1262RxDutyCycle(8, std::numeric_limits<float>::quiet_NaN(), transition_us, periods));
  assert(!sx1262RxDutyCycle(8, std::numeric_limits<float>::infinity(), transition_us, periods));
  assert(!sx1262RxDutyCycle(12, 0.01f, transition_us, periods));
  assert(!sx1262RxDutyCycle(8, 62.5f, UINT32_MAX, periods));
}
