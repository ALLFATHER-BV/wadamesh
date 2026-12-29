// Host test for src/ui-touch/BattCurve.h (beta_117 battery percentage).
#include <cassert>
#include <cstdio>
#include "../src/ui-touch/BattCurve.h"
using batt_curve::percent;
int main() {
  // Ends and clamps
  assert(percent(4250, 0, 0) == 100 && percent(4190, 0, 0) == 100);
  assert(percent(3300, 0, 0) == 0 && percent(3000, 0, 0) == 0);
  // The curve's own points
  assert(percent(3720, 0, 0) == 50);
  assert(percent(3530, 0, 0) == 30);
  assert(percent(3420, 0, 0) == 20);
  // Monotonic over the whole range
  int prev = -1;
  for (int mv = 3300; mv <= 4190; ++mv) { const int p = percent((uint16_t)mv, 0, 0); assert(p >= prev && p <= 100); prev = p; }
  // The old linear scale's failure: 3.50 V read 22%; the curve says ~27, 3.40 V ~17
  assert(percent(3400, 0, 0) >= 14 && percent(3400, 0, 0) <= 18);
  // A calibrated full of 4.10 V: that is 100%, the middle stretches with it
  assert(percent(4100, 4100, 0) == 100);
  assert(percent(4099, 4100, 0) < 100 && percent(4099, 4100, 0) >= 98);
  // A picked empty of 3.40 V: that is 0%
  assert(percent(3400, 0, 3400) == 0 && percent(3401, 0, 3400) <= 1);
  // A full too close to empty falls back to the defaults rather than dividing by ~0
  assert(percent(3700, 3500, 3400) == percent(3700, 0, 0));
  std::printf("test_batt_curve: ok\n");
  return 0;
}
