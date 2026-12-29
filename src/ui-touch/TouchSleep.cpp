#include "TouchSleep.h"
#include <esp_timer.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

#if defined(WADA_EXPERIMENTAL_PM_SLEEP)
#include <esp_pm.h>
#if !CONFIG_PM_ENABLE || !CONFIG_FREERTOS_USE_TICKLESS_IDLE || !CONFIG_ESP_INT_WDT || \
    !CONFIG_ESP_INT_WDT_CHECK_CPU1 || CONFIG_ESP_INT_WDT_TIMEOUT_MS != 300
#error "The automatic light-sleep pilot needs PM, tickless idle and the 300 ms dual-core interrupt watchdog"
#endif
#endif

namespace touchSleep {
namespace {
  // The bounded FreeRTOS park avoids the interrupt watchdog resets observed
  // when the Arduino loop forced light sleep. The pilot lets ESP-IDF schedule
  // automatic sleep inside that same park.
  constexpr uint32_t THROTTLE_MS = 50;

  uint64_t g_acc_idle_us = 0;     // cumulative time spent parked/throttled

  // Per-condition attribution of the time the gate was SHUT. "asleep 15%" on its own
  // cannot distinguish "parks are too short" from "the device was hardly ever
  // eligible", which is the whole question when someone reports the saver doing
  // nothing (#465). Charge the wall time between checks to whichever condition was
  // blocking at that moment.
  uint64_t g_blocked_us[(int)Blocker::Count] = { 0 };
  uint64_t g_measured_us  = 0;    // total time actually attributed (blocked + eligible)
  uint64_t g_last_check_us = 0;   // when loopEnd last finished
  // A gap longer than this means the loop was stalled somewhere unrelated (a long
  // flash write, a modal, a boot pause); charging it to a condition would be a lie.
  constexpr uint64_t MAX_ATTRIBUTABLE_US = 5ULL * 1000000ULL;

  Hooks        g_hooks = {};
  TransitionCb g_transition = nullptr;
  bool         g_enabled = false;     // default OFF; driven from NVS via touchPrefsGetSleepIdle() at init
  bool         g_asleep_regime = false;
  uint32_t     g_cycle_count = 0;     // throttle cycles while parked (liveness counter)
  WakeReason   g_last_reason = WakeReason::None;

#if defined(WADA_EXPERIMENTAL_PM_SLEEP)
  esp_pm_lock_handle_t g_no_light_sleep = nullptr;
  bool g_pm_configured = false;
  bool g_pm_ready = false;
  uint32_t g_pm_windows = 0;

  bool g_light_wanted = false;   // Settings > Battery > Light sleep (pref "lt_sleep", default off)
  bool g_begun = false;

  // Power management is configured only once the user turns light sleep on: until then
  // the framework's PM support is idle and the board runs as on the stock framework
  // (setCpuForScreen keeps its own 240/80 MHz switch). From then on PM owns the CPU clock
  // (240 MHz, 80 when idle) for the rest of the boot; turning the setting off only stops
  // the light sleep. The no-light-sleep lock is held except inside a park.
  void configureAutomaticSleep() {
    if (!g_no_light_sleep) {
      if (esp_pm_lock_create(ESP_PM_NO_LIGHT_SLEEP, 0, "wada_idle", &g_no_light_sleep) != ESP_OK) {
        g_no_light_sleep = nullptr;
        return;
      }
      if (esp_pm_lock_acquire(g_no_light_sleep) != ESP_OK) {
        esp_pm_lock_delete(g_no_light_sleep);
        g_no_light_sleep = nullptr;
        return;
      }
    }
    const esp_pm_config_esp32s3_t config{240, 80, true};
    const bool ok = esp_pm_configure(&config) == ESP_OK;
    if (ok) g_pm_configured = true;
    g_pm_ready = ok;
  }

  void disableAutomaticSleep() {
    g_pm_ready = false;
    const esp_pm_config_esp32s3_t config{240, 80, false};
    // Fail closed if a lock error also prevents disabling automatic sleep.
    ESP_ERROR_CHECK(esp_pm_configure(&config));
  }
#endif

  // -1 = the gate passes; otherwise the (int)Blocker holding it shut.
  int gateBlocker() {
    if (!g_enabled) return (int)Blocker::Disabled;
    if (!g_hooks.screenOff || !g_hooks.screenOff()) return (int)Blocker::ScreenOn;
    if (!g_hooks.noClient  || !g_hooks.noClient())  return (int)Blocker::ClientConnected;
    if (!g_hooks.wifiOff   || !g_hooks.wifiOff())   return (int)Blocker::WifiOn;
    if (!g_hooks.bleOff    || !g_hooks.bleOff())    return (int)Blocker::BleOn;
    if (!g_hooks.onBattery || !g_hooks.onBattery()) return (int)Blocker::UsbPower;
    if (!g_hooks.meshIdle  || !g_hooks.meshIdle())  return (int)Blocker::MeshBusy;
    return -1;
  }
  void emitTransition(bool entering) {
    if (g_transition && g_hooks.epochNow) g_transition(g_hooks.epochNow(), entering);
  }
} // namespace

void begin(const Hooks& hooks) {
  g_hooks = hooks;
#if defined(WADA_EXPERIMENTAL_PM_SLEEP)
  g_begun = true;
  if (g_light_wanted) configureAutomaticSleep();
#endif
}
void setLightSleep(bool on) {
#if defined(WADA_EXPERIMENTAL_PM_SLEEP)
  g_light_wanted = on;
  if (!g_begun) return;   // begin() applies it
  if (on && !g_pm_ready) configureAutomaticSleep();
  else if (!on && g_pm_ready) disableAutomaticSleep();
#else
  (void)on;
#endif
}
void onTransition(TransitionCb cb) { g_transition = cb; }
void setEnabled(bool on) { g_enabled = on; }
bool enabled() { return g_enabled; }

void loopEnd(uint32_t now_ms) {
  const uint64_t t_enter = esp_timer_get_time();
  const int blocker = gateBlocker();
  // Charge the time since the last check. g_last_check_us is stamped AFTER the park
  // below, so a completed park is never mis-attributed to the next blocker.
  if (g_last_check_us) {
    const uint64_t dt = t_enter - g_last_check_us;
    if (dt < MAX_ATTRIBUTABLE_US) {
      g_measured_us += dt;
      if (blocker >= 0) g_blocked_us[blocker] += dt;
    }
  }
  if (blocker >= 0) {
    if (g_asleep_regime) { g_asleep_regime = false; emitTransition(false); } // sun — resumed activity
    g_last_check_us = esp_timer_get_time();
    return;
  }
  if (!g_asleep_regime) { g_asleep_regime = true; emitTransition(true); }    // moon — parked

  // Yield the CPU to the idle task, capped by the earliest retry/UI deadline.
  // This is the wake timer for these builds: unlike manual esp_light_sleep_start,
  // a timed FreeRTOS block remains watchdog-safe and resumes the loop on schedule.
  uint32_t park_ms = THROTTLE_MS;
  if (g_hooks.nextWakeForcingDueMs) {
    const uint32_t wake_due_ms = g_hooks.nextWakeForcingDueMs(now_ms);
    if (wake_due_ms < park_ms) park_ms = wake_due_ms;
  }
  if (park_ms == 0) {
    g_last_reason = WakeReason::Timer;
    g_last_check_us = esp_timer_get_time();
    return;
  }

  const uint64_t t0 = esp_timer_get_time();
  TickType_t park_ticks = pdMS_TO_TICKS(park_ms);
  if (park_ticks == 0) park_ticks = 1;
#if defined(WADA_EXPERIMENTAL_PM_SLEEP)
  bool pm_window = false;
  if (g_pm_ready && g_hooks.lightSleepAllowed && g_hooks.lightSleepAllowed()) {
    pm_window = esp_pm_lock_release(g_no_light_sleep) == ESP_OK;
    if (!pm_window) disableAutomaticSleep();
  }
#endif
  vTaskDelay(park_ticks);
#if defined(WADA_EXPERIMENTAL_PM_SLEEP)
  if (pm_window) {
    if (esp_pm_lock_acquire(g_no_light_sleep) != ESP_OK) disableAutomaticSleep();
    ++g_pm_windows;
    if (g_hooks.pollRadioAfterPark) g_hooks.pollRadioAfterPark();
  }
#endif
  g_acc_idle_us += (uint64_t)(esp_timer_get_time() - t0);
  g_cycle_count++;
  g_last_reason = WakeReason::Timer;   // a throttle is a timed yield
  g_last_check_us = esp_timer_get_time();
}

bool       isSleeping()      { return g_asleep_regime; }   // true while parked/throttling
uint32_t   wakeCount()       { return g_cycle_count; }     // throttle cycles while parked
WakeReason lastWakeReason()  { return g_last_reason; }

#if defined(WADA_EXPERIMENTAL_PM_SLEEP)
bool       pmOwnsCpuClock()   { return g_pm_configured; }
bool       pmReady()          { return g_pm_ready; }
uint32_t   pmWindowCount()    { return g_pm_windows; }
#endif

uint8_t blockedPct(Blocker b) {
  const int i = (int)b;
  if (i < 0 || i >= (int)Blocker::Count || g_measured_us == 0) return 0;
  const uint64_t pct = (g_blocked_us[i] * 100ULL) / g_measured_us;
  return pct > 100 ? 100 : (uint8_t)pct;
}

Blocker topBlocker() {
  int best = -1;
  uint64_t best_us = 0;
  for (int i = 0; i < (int)Blocker::Count; ++i)
    if (g_blocked_us[i] > best_us) { best_us = g_blocked_us[i]; best = i; }
  return best < 0 ? Blocker::Count : (Blocker)best;
}

uint8_t pctAsleep() {
  const uint64_t up = (uint64_t)esp_timer_get_time();
  if (up == 0) return 0;
  uint64_t pct = (g_acc_idle_us * 100ULL) / up;
  return pct > 100 ? 100 : (uint8_t)pct;
}

} // namespace touchSleep
