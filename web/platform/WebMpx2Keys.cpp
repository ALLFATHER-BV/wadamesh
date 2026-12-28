// SPDX-License-Identifier: GPL-3.0-or-later
// The MeshPager X2's keys for the X2 flavour of the host build (cmake -DWADA_HOST_BOARD=x2):
// its key path (MPX2_KEYS: focus navigation and typing with the D-pad) without its hardware.
// The host keys arrive through the ring WebKeyboard.cpp fills: the arrows are the four
// directions, Enter is OK, Esc is Back. A script sends the held keys and the power key
// with `key`: 0x0E = OK held, 0x1C = Back held, 0x12-0x15 = up/down/left/right held, 0x10 = power key, 0x11 = power key held.
#if defined(MPX2_KEYS) && defined(WADA_WEB)
#include <MeshPagerX2Keys.h>
int cardKbReadKey();   // WebKeyboard.cpp: the host key ring

namespace {
int s_power = MPX2_PWR_NONE;
uint8_t s_pending = MPX2_EV_NONE;   // a key event read ahead while looking for the power key
}

void mpx2KeysPoll() {}
void mpx2KeysSetArrowHold(bool) {}

int mpx2KeyRead() {
  if (s_pending != MPX2_EV_NONE) { const int ev = s_pending; s_pending = MPX2_EV_NONE; return ev; }
  for (;;) {
    const int k = cardKbReadKey();
    switch (k) {
      case 0:    return MPX2_EV_NONE;
      case 0xB5: return MPX2_EV_UP;
      case 0xB6: return MPX2_EV_DOWN;
      case 0xB4: return MPX2_EV_LEFT;
      case 0xB7: return MPX2_EV_RIGHT;
      case 0x0D: return MPX2_EV_CONFIRM;
      case 0x1B: return MPX2_EV_BACK;
      case 0x0E: return MPX2_EV_CONFIRM_LONG;
      case 0x1C: return MPX2_EV_BACK_LONG;
      case 0x12: return MPX2_EV_UP_LONG;      // the host's held arrows
      case 0x13: return MPX2_EV_DOWN_LONG;
      case 0x14: return MPX2_EV_LEFT_LONG;
      case 0x15: return MPX2_EV_RIGHT_LONG;
      case 0x10: s_power = MPX2_PWR_SHORT; continue;
      case 0x11: s_power = MPX2_PWR_LONG;  continue;
      default:   continue;   // the X2 has no other keys
    }
  }
}

void mpx2KeysDiscard() { while (mpx2KeyRead() != MPX2_EV_NONE) {} }

int mpx2PowerKeyRead() {
  // The power key is read before the front keys each pass: look ahead for it.
  if (s_power == MPX2_PWR_NONE && s_pending == MPX2_EV_NONE) s_pending = (uint8_t)mpx2KeyRead();
  const int ev = s_power;
  s_power = MPX2_PWR_NONE;
  return ev;
}

bool mpx2AnyKeyDown() { return false; }
#endif
