// SPDX-License-Identifier: GPL-3.0-or-later
#include <Arduino.h>
#include "MeshPagerX2Keys.h"
#include "MeshPagerX2Board.h"

extern MeshPagerX2Board board;

#ifndef PIN_MPX2_POWER_BTN
  #define PIN_MPX2_POWER_BTN 9
#endif

namespace {

struct NavMap { uint8_t pin; uint8_t key; };
constexpr NavMap kNavMap[] = MPX2_NAV_KEY_TABLE;
constexpr int kNavCount = sizeof(kNavMap) / sizeof(kNavMap[0]);

constexpr uint32_t kSafetyPollMs   = 120;   // read the expander even with /INT idle
constexpr uint32_t kMinPollMs      = 10;    // never faster than this
constexpr uint32_t kDebounceMs     = 25;
constexpr uint32_t kRepeatDelayMs  = 450;
constexpr uint32_t kRepeatEveryMs  = 130;
constexpr uint32_t kLongPressMs    = 700;
constexpr uint32_t kPowerLongMs    = 1200;

constexpr int kQueueLen = 16;
uint8_t  s_q[kQueueLen];
uint8_t  s_q_head = 0, s_q_tail = 0;

uint32_t s_last_poll = 0;
uint32_t s_last_read = 0;

struct KeyState {
  bool     down = false;       // debounced
  bool     raw = false;
  uint32_t raw_since = 0;
  uint32_t down_at = 0;
  uint32_t next_repeat = 0;
  bool     long_fired = false;
};
KeyState s_nav[kNavCount];
KeyState s_pwr;
KeyState s_ret;                 // Return on GPIO0 (V1.0 boards)
bool     s_pwr_armed = false;   // the power-on press has been seen released
uint8_t  s_pwr_event = MPX2_PWR_NONE;

void push(uint8_t ev) {
  const uint8_t next = (uint8_t)((s_q_head + 1) % kQueueLen);
  if (next == s_q_tail) return;   // full: drop the newest, never block the UI
  s_q[s_q_head] = ev;
  s_q_head = next;
}

// Debounce one key; returns +1 on a press edge, -1 on a release edge, 0 otherwise.
int debounce(KeyState& k, bool raw, uint32_t now) {
  if (raw != k.raw) { k.raw = raw; k.raw_since = now; return 0; }
  if (raw == k.down || now - k.raw_since < kDebounceMs) return 0;
  k.down = raw;
  if (raw) {
    k.down_at = now;
    k.next_repeat = now + kRepeatDelayMs;
    k.long_fired = false;
    return +1;
  }
  return -1;
}

// Confirm and Return: a tap on release, a hold once while still held.
void tapOrHold(KeyState& k, int edge, uint32_t now, uint8_t tap_ev, uint8_t hold_ev) {
  if (k.down && !k.long_fired && now - k.down_at >= kLongPressMs) {
    k.long_fired = true;
    push(hold_ev);
  } else if (edge < 0 && !k.long_fired) {
    push(tap_ev);
  }
}

}  // namespace

void mpx2KeysPoll() {
  const uint32_t now = millis();
  if (now - s_last_poll < kMinPollMs) return;
  s_last_poll = now;

  // Expander keys: read when /INT says an input changed, while a key is held
  // (repeat and long press need fresh state), and every so often anyway (a
  // missed edge must not leave a key stuck).
  bool any_nav_down = false;
  for (int i = 0; i < kNavCount; ++i) any_nav_down |= s_nav[i].raw;
  const bool int_low = digitalRead(MPX2_XP_INT_PIN) == LOW;
  if (int_low || any_nav_down || now - s_last_read >= kSafetyPollMs) {
    uint32_t bits = 0;
    if (board.readExpanderInputs(&bits)) {
      s_last_read = now;
      for (int i = 0; i < kNavCount; ++i) {
        const bool raw = (((bits >> kNavMap[i].pin) & 1u) == MPX2_KEY_PRESSED);
        KeyState& k = s_nav[i];
        const int edge = debounce(k, raw, now);
        const uint8_t key = kNavMap[i].key;
        if (key == MPX2_NAV_CONFIRM) {
          tapOrHold(k, edge, now, MPX2_EV_CONFIRM, MPX2_EV_CONFIRM_LONG);
        } else if (key == MPX2_NAV_RETURN) {
          tapOrHold(k, edge, now, MPX2_EV_BACK, MPX2_EV_BACK_LONG);   // Back / Home
        } else if (edge > 0) {
          push(key);
        } else if (k.down && (int32_t)(now - k.next_repeat) >= 0) {
          k.next_repeat = now + kRepeatEveryMs;
          push(key);
        }
      }
    }
  }

#if MPX2_RETURN_GPIO >= 0
  // Return (GPIO0, active low): read every pass, it is not behind the expander.
  {
    const int edge = debounce(s_ret, digitalRead(MPX2_RETURN_GPIO) == LOW, now);
    tapOrHold(s_ret, edge, now, MPX2_EV_BACK, MPX2_EV_BACK_LONG);   // Back / Home
  }
#endif

  // Power key (GPIO9, active high). Both events fire on RELEASE: the key is the
  // deep-sleep wake, and the press that powered the unit on does not count.
  {
    const bool raw = digitalRead(PIN_MPX2_POWER_BTN) == MPX2_POWER_PRESSED;
    if (!s_pwr_armed) {
      if (!raw) s_pwr_armed = true;
      return;
    }
    const int edge = debounce(s_pwr, raw, now);
    if (edge < 0) {
      s_pwr_event = (now - s_pwr.down_at >= kPowerLongMs) ? MPX2_PWR_LONG : MPX2_PWR_SHORT;
    }
  }
}

int mpx2KeyRead() {
  if (s_q_tail == s_q_head) return MPX2_EV_NONE;
  const uint8_t ev = s_q[s_q_tail];
  s_q_tail = (uint8_t)((s_q_tail + 1) % kQueueLen);
  return ev;
}

void mpx2KeysDiscard() { s_q_tail = s_q_head; }

int mpx2PowerKeyRead() {
  const int ev = s_pwr_event;
  s_pwr_event = MPX2_PWR_NONE;
  return ev;
}

bool mpx2AnyKeyDown() {
  if (s_pwr.down || s_ret.down) return true;
  for (int i = 0; i < kNavCount; ++i) if (s_nav[i].down) return true;
  return false;
}
