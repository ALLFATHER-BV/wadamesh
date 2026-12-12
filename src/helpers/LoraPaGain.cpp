// SPDX-License-Identifier: GPL-3.0-or-later
#include "LoraPaGain.h"

#if defined(ATTAKY_MESH_SERIES) && defined(HAS_TOUCH_UI)
#include <AttakyPager.h>
#include "esp32/TouchPrefsStore.h"

// The Pager and Pager 1W cannot be told apart, so the gain follows the user's pick.
// A wrong pick only mislabels power: the chip itself never exceeds MAX_LORA_TX_POWER.
int loraPaGainDb() {
  if (!attakyPagerDetected()) return 0;
  return touchPrefsGetAttakyExpModule() == TOUCH_ATTAKY_EXP_PAGER_1W ? ATTAKY_PAGER_1W_PA_GAIN_DB : 0;
}
#endif
