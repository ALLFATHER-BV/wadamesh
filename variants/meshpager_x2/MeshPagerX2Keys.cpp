// SPDX-License-Identifier: GPL-3.0-or-later
#include <Arduino.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <freertos/task.h>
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

// The keys are read on a task of their own every kTaskTickMs, not once per UI pass: a
// pass that redraws the keyboard takes 30-50 ms, and a quick tap fell between two reads.
constexpr uint32_t kTaskTickMs     = 5;
constexpr uint32_t kSafetyPollMs   = 120;   // read the expander even with /INT idle
constexpr uint32_t kDebounceMs     = 25;    // a change counts at once; changes within this after it are bounce
constexpr uint32_t kRepeatDelayMs  = 450;
constexpr uint32_t kRepeatEveryMs  = 130;
constexpr uint32_t kLongPressMs    = 700;
constexpr uint32_t kPowerLongMs    = 1200;

constexpr int kQueueLen = 32;
QueueHandle_t s_queue = nullptr;    // events, key task -> UI task
TaskHandle_t  s_task = nullptr;

uint32_t s_last_read = 0;

struct KeyState {
  volatile bool down = false;  // debounced (read by the UI task through mpx2AnyKeyDown)
  bool     raw = false;
  uint32_t edge_at = 0;        // when the last change was accepted
  uint32_t down_at = 0;
  uint32_t next_repeat = 0;
  bool     long_fired = false;
};
KeyState s_nav[kNavCount];
KeyState s_pwr;
KeyState s_ret;                 // Return on GPIO0 (V1.0 boards)
bool     s_pwr_armed = false;   // the power-on press has been seen released
volatile uint8_t s_pwr_event = MPX2_PWR_NONE;

void push(uint8_t ev) {
  if (s_queue) xQueueSend(s_queue, &ev, 0);   // full: drop it, never block
}

// Debounce one key, leading edge: a change counts on the first reading that shows it,
// unless it comes within kDebounceMs of the last accepted change (contact bounce). A
// change hidden in that window is taken as soon as it is over, so a tap shorter than
// the window still gives its press and its release. +1 = pressed, -1 = released.
int debounce(KeyState& k, bool raw, uint32_t now) {
  k.raw = raw;
  if (raw == k.down || now - k.edge_at < kDebounceMs) return 0;
  k.down = raw;
  k.edge_at = now;
  if (raw) {
    k.down_at = now;
    k.next_repeat = now + kRepeatDelayMs;
    k.long_fired = false;
    return +1;
  }
  return -1;
}

// Confirm and Return: a tap on release, a hold once while still held.
volatile bool s_arrow_hold = true;

void tapOrHold(KeyState& k, int edge, uint32_t now, uint8_t tap_ev, uint8_t hold_ev) {
  if (k.down && !k.long_fired && now - k.down_at >= kLongPressMs) {
    k.long_fired = true;
    push(hold_ev);
  } else if (edge < 0 && !k.long_fired) {
    push(tap_ev);
  }
}

void keysTick() {
  const uint32_t now = millis();

  // Expander keys: read when /INT says an input changed, while a key is held
  // (repeat and long press need fresh state), and every so often anyway (a
  // missed edge must not leave a key stuck).
  bool any_nav_down = false;
  for (int i = 0; i < kNavCount; ++i) any_nav_down |= s_nav[i].raw || s_nav[i].down;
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
        } else if (s_arrow_hold) {
          uint8_t hold = MPX2_EV_UP_LONG;
          if (key == MPX2_NAV_DOWN) hold = MPX2_EV_DOWN_LONG;
          else if (key == MPX2_NAV_LEFT) hold = MPX2_EV_LEFT_LONG;
          else if (key == MPX2_NAV_RIGHT) hold = MPX2_EV_RIGHT_LONG;
          tapOrHold(k, edge, now, key, hold);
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

void keysTask(void*) {
  for (;;) {
    keysTick();
    vTaskDelay(pdMS_TO_TICKS(kTaskTickMs));
  }
}

}  // namespace

// Called once per UI pass: starts the key task the first time (the expander is up by
// then: board.begin() ran in setup()). The task does the reading from then on.
void mpx2KeysPoll() {
  if (s_task) return;
  if (!s_queue) s_queue = xQueueCreate(kQueueLen, sizeof(uint8_t));
  if (!s_queue) { keysTick(); return; }   // no memory for the queue: read here, as before
  // Same core as the UI and a step above its priority: short reads, never starved by a frame.
  if (xTaskCreatePinnedToCore(keysTask, "x2keys", 3072, nullptr, 2, &s_task, 1) != pdPASS) {
    s_task = nullptr;
    keysTick();
  }
}

void mpx2KeysSetArrowHold(bool on) { s_arrow_hold = on; }

int mpx2KeyRead() {
  uint8_t ev = MPX2_EV_NONE;
  if (!s_queue || xQueueReceive(s_queue, &ev, 0) != pdTRUE) return MPX2_EV_NONE;
  return ev;
}

void mpx2KeysDiscard() { if (s_queue) xQueueReset(s_queue); }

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
