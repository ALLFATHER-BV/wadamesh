// SPDX-License-Identifier: GPL-3.0-or-later
//
// meshpager_x2 keys: six keys on the TCA6424A (expander 0..4 = up, down, left,
// right, confirm; 5 = Return, see MPX2_NAV_KEY_TABLE) and the power key on
// GPIO9 (active high). No touch panel and no keyboard: these seven keys are the
// whole input of the device, so the UI drives its focus group from them.
//
// Events are queued by mpx2KeysPoll() (once per UI tick) and drained by the
// UI. Directions auto-repeat while held; holding Confirm or Return gives a long
// press. The power key acts on RELEASE (short = screen, held = power menu): it
// is also the deep-sleep wake (ext1 ANY_HIGH), so nothing may happen while it is
// still down, and the press that switched the unit on is ignored until the key
// has been seen released once.
#pragma once

#include <stdint.h>
#include "MeshPagerX2Config.h"

enum MeshPagerX2KeyEvent : uint8_t {
  MPX2_EV_NONE = 0,
  MPX2_EV_UP = MPX2_NAV_UP,
  MPX2_EV_DOWN = MPX2_NAV_DOWN,
  MPX2_EV_LEFT = MPX2_NAV_LEFT,
  MPX2_EV_RIGHT = MPX2_NAV_RIGHT,
  MPX2_EV_CONFIRM = MPX2_NAV_CONFIRM,   // released before the long-press time
  MPX2_EV_CONFIRM_LONG = 0x10,              // held past it (fires once, while held)
  MPX2_EV_BACK,                             // Return, short
  MPX2_EV_BACK_LONG,                        // Return held: Home
  MPX2_EV_UP_LONG,                          // an arrow held (only in hold mode, see below)
  MPX2_EV_DOWN_LONG,
  MPX2_EV_LEFT_LONG,
  MPX2_EV_RIGHT_LONG,
};

enum MeshPagerX2PowerEvent : uint8_t {
  MPX2_PWR_NONE = 0,
  MPX2_PWR_SHORT,   // released quickly: screen on / off
  MPX2_PWR_LONG,    // released after a hold: the power menu
};

/** Sample the keys. Call once per UI tick; rate-limits its own I2C traffic. */
void mpx2KeysPoll();

/** Next queued key event (MeshPagerX2KeyEvent), MPX2_EV_NONE when empty. */
int mpx2KeyRead();

/** Drop every queued key event (screen-off wake, remote mode). */
void mpx2KeysDiscard();

/** How the arrows behave. Hold mode (navigating): an arrow fires on release, or its
 *  _LONG event once when held past the long-press time. Off (typing): an arrow fires on
 *  press and repeats while held. */
void mpx2KeysSetArrowHold(bool on);

/** Power key event, consumed by the call. */
int mpx2PowerKeyRead();

/** True while any key (front, Return or power) is physically down. */
bool mpx2AnyKeyDown();
