// SPDX-License-Identifier: GPL-3.0-or-later
// One Li-ion discharge curve for every board without a fuel gauge (#842, #853, #480,
// #473, #990). The percentage used to be linear between "empty" (3.30 V) and "full"
// (4.20 V), but a cell under a light load is not: it spends most of its charge between
// 3.6 and 4.0 V and falls off steeply below 3.5 V, so a linear scale read ~22% where
// about 10% was left and then emptied "suddenly". The points are the widely used
// loaded-cell curve (the same shape Meshtastic's OCV table has), 0% at 3.30 V.
// A calibrated full and a picked "empty at" stretch the curve between them, so the
// Settings calibration keeps working. Header-only, host-tested (test_batt_curve).
#pragma once
#include <stdint.h>

namespace batt_curve {

struct Pt { uint16_t mv; uint8_t pct; };
static const Pt kPts[] = {
  {4190, 100}, {4050, 90}, {3990, 80}, {3890, 70}, {3800, 60}, {3720, 50},
  {3630, 40}, {3530, 30}, {3420, 20}, {3350, 10}, {3300, 0},
};
static const uint16_t kFull = 4190, kEmpty = 3300;

// mv: the reading; full/empty: the board's calibrated ends (0 = the curve's own).
// Returns 0..100.
inline int percent(uint16_t mv, uint16_t full, uint16_t empty) {
  if (full == 0) full = kFull;
  if (empty == 0) empty = kEmpty;
  if (full <= empty + 300) { empty = kEmpty; if (full <= empty + 300) full = kFull; }
  if (mv >= full) return 100;
  if (mv <= empty) return 0;
  // Map the reading onto the curve's own span, then interpolate.
  const uint32_t v = kEmpty + (uint32_t)(mv - empty) * (kFull - kEmpty) / (uint32_t)(full - empty);
  const int n = (int)(sizeof(kPts) / sizeof(kPts[0]));
  for (int i = 1; i < n; ++i) {
    if (v >= kPts[i].mv) {
      const Pt& hi = kPts[i - 1];
      const Pt& lo = kPts[i];
      return lo.pct + (int)((v - lo.mv) * (uint32_t)(hi.pct - lo.pct) / (uint32_t)(hi.mv - lo.mv));
    }
  }
  return 0;
}

}  // namespace batt_curve
