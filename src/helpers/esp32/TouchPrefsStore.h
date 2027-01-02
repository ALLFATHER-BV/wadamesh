#pragma once

// The theme colour a fresh install starts with (Settings > Theme > Reset goes back to it).
// Brand teal, except where the device's own colour reads better: the MeshPager X2 is an
// orange unit, so it starts on the picker's orange.
#if defined(HAS_MESHPAGER_X2)
  #define TOUCH_DEFAULT_ACCENT 0xE0823Cu
#else
  #define TOUCH_DEFAULT_ACCENT 0x15B6A6u
#endif

/* NVS-backed touch-UI prefs (screen timeout etc). Kept separate from
 * NodePrefs (which is file-persisted and shared across firmware variants)
 * so we don't risk breaking on-disk layout. */

#if defined(ESP32)

#include <stdint.h>
#include <stddef.h>   // size_t (blob helpers below)

static constexpr uint8_t TOUCH_THEME_NIGHT = 0;
static constexpr uint8_t TOUCH_THEME_DAY   = 1;
static constexpr uint8_t TOUCH_THEME_DAY_HIGH_CONTRAST = 2;
static constexpr uint8_t TOUCH_THEME_NIGHT_HIGH_CONTRAST = 3;

void touchPrefsBegin();
// Force a fresh load of the settings blob. Call after SdNvsPrefs::useFile() at
// boot: an earlier pref read may have cached the blob from the legacy backend.
void touchPrefsReload();
// Drive/force the deferred file-backed snapshot writer without exposing the
// vendored core's stale SdNvsPrefs header to UI translation units.
void touchPrefsTick(uint32_t now_ms);
bool touchPrefsFlush(uint32_t timeout_ms = 12000);
bool touchPrefsIoBusy();

/** Discrete screen-timeout stops used by storage and the settings slider. */
static constexpr uint16_t TOUCH_SCREEN_TIMEOUT_SECS[] = {
  30, 60, 120, 300, 600, 900, 1800, 3600, 0
};
static constexpr uint8_t TOUCH_SCREEN_TIMEOUT_COUNT =
    sizeof(TOUCH_SCREEN_TIMEOUT_SECS) / sizeof(TOUCH_SCREEN_TIMEOUT_SECS[0]);

/** Return the nearest timeout stop; ties round upward. Zero always means Never. */
static inline uint8_t touchPrefsScreenTimeoutIndex(uint16_t seconds) {
  if (seconds == 0) return TOUCH_SCREEN_TIMEOUT_COUNT - 1;
  uint8_t best = 0;
  uint32_t best_delta = UINT32_MAX;
  for (uint8_t i = 0; i + 1 < TOUCH_SCREEN_TIMEOUT_COUNT; ++i) {
    const uint16_t option = TOUCH_SCREEN_TIMEOUT_SECS[i];
    const uint32_t delta = seconds > option ? seconds - option : option - seconds;
    if (delta <= best_delta) { best = i; best_delta = delta; }
  }
  return best;
}

/** Screen timeout in seconds; 0 = never sleep. Default 30 seconds. */
uint16_t touchPrefsGetScreenTimeoutSecs();
bool touchPrefsSetScreenTimeoutSecs(uint16_t seconds);

/** Display backlight brightness, 5–100 %. Default 100. */
uint8_t touchPrefsGetBrightness();
bool    touchPrefsSetBrightness(uint8_t pct);

/** Firmware palette: Night/Day, each standard or High contrast. Applied after restart. */
uint8_t touchPrefsGetThemeMode();
bool    touchPrefsSetThemeMode(uint8_t mode);

/** Keyboard backlight mode: 0 = off, 1 = on, 2 = auto (on after activity until the screen timeout). Default auto. */
uint8_t touchPrefsGetKbBacklight();
bool    touchPrefsSetKbBacklight(uint8_t mode);

/** T-Display P4 keyboard expansion backlight step (F11 cycles it; 0 = off, see
 *  P4KB_LIGHT_STEPS). Its own key, separate from the off/on/auto mode above:
 *  `def` is returned until the first F11 press is saved. */
uint8_t touchPrefsGetP4KbLight(uint8_t def);
void    touchPrefsSetP4KbLight(uint8_t step);

/** Currently active keyboard layout. 0 = English, 1 = Bulgarian phonetic.
 *  Persisted so the device boots back into the last-used layout. */
uint8_t touchPrefsGetKeyboardLayout();
bool    touchPrefsSetKeyboardLayout(uint8_t layout);

/** Secondary keyboard preference. 0 = None (default), 1 = Bulgarian phonetic.
 *  When None, double-space does nothing. When set, double-space toggles
 *  between English and the selected secondary layout. */
uint8_t touchPrefsGetSecondaryKeyboard();
bool    touchPrefsSetSecondaryKeyboard(uint8_t secondary);

/** Enabled-layout bitmask for the keyboard space-cycle. Bit (1<<KeyboardLayoutId)
 *  marks a layout as part of the cycle; English (bit 0) is always implicit.
 *  Supersedes the single-secondary pref above — when the mask has never been
 *  written, the getter migrates the legacy secondary value into a one-bit mask. */
uint16_t touchPrefsGetEnabledLayouts();
bool     touchPrefsSetEnabledLayouts(uint16_t mask);

/** Keyboard accent-popup picker. When ON (default), typing a Latin letter that
 *  has accented variants pops up a tap-to-pick box; OFF means plain typing. */
bool touchPrefsGetAccentPopups();
bool touchPrefsSetAccentPopups(bool on);
bool touchPrefsGetSpellCheck();
bool touchPrefsSetSpellCheck(bool on);

/** Web control panel: serve the live UI to a phone browser over the WebSocket
 *  server and inject taps back (remote control). Opt-in, default OFF. */
bool touchPrefsGetWebMirror();
bool touchPrefsSetWebMirror(bool on);

/** Remote mode: on boot, render the UI to an off-screen web resolution (480x800)
 *  instead of the physical panel, served to a browser (headless/remote use). It is
 *  a boot mode (reboot to apply). Opt-in, default OFF. */
bool touchPrefsGetRemoteMode();
bool touchPrefsSetRemoteMode(bool on);

/** Remote-mode orientation: landscape (800x480, for desktop) vs portrait (480x800, for
 *  phones). Applied at boot (reboots to change). Default portrait. */
bool touchPrefsGetRemoteLandscape();
bool touchPrefsSetRemoteLandscape(bool on);
bool touchPrefsGetWebTerminal();
bool touchPrefsSetWebTerminal(bool on);
/** Fixed browser code for the web features (#837): 0 = a new random code each session. */
uint32_t touchPrefsGetWebFixedCode();
void     touchPrefsSetWebFixedCode(uint32_t code);

/** Web console "Always allow" browsers: an opaque blob (identity-tagged WebTrustedEntry
 *  records, see webTrustSave in UITask.cpp). Get returns the bytes read (0 = none); Set
 *  with len 0 clears it. */
size_t touchPrefsGetWebTrust(void* out, size_t cap);
bool touchPrefsSetWebTrust(const void* buf, size_t len);

/** UI language index (UiLang enum in i18n.h; 0 = English). Read at boot. */
uint8_t touchPrefsGetUiLang();
bool    touchPrefsSetUiLang(uint8_t lang);
/** File-language code ("" = none). When set, translations load at boot from
 *  <data>/lang/<code>.lang and overlay the built-in table (ui_lang = fallback). */
void    touchPrefsGetLangFile(char* out, size_t cap);
bool    touchPrefsSetLangFile(const char* code);

/** User-configurable quick-reply macros: up to 6 short strings the user can
 *  drop into the composer with a single tap (e.g. "ok", "on the way",
 *  "stuck — wait"). idx is 0..5; max length 100 chars + null. Returns the
 *  text length actually written into `out` (0 if the slot is empty or idx
 *  is out of range). `out` is always null-terminated when out_cap > 0. */
constexpr int TOUCH_QUICK_REPLY_COUNT  = 6;
constexpr int TOUCH_QUICK_REPLY_MAXLEN = 101;
int  touchPrefsGetQuickReply(int idx, char* out, int out_cap);
bool touchPrefsSetQuickReply(int idx, const char* text);

/** Show the live duty-cycle meter on the Home tab? Default true. The meter
 *  surfaces the regulator-imposed TX budget so the user can see when they're
 *  about to be throttled (LoRa duty caps in the 868/915 MHz ISM bands hit
 *  ~10%/50% depending on region). */
bool touchPrefsGetDutyMeterShown();
bool touchPrefsSetDutyMeterShown(bool show);

/** Distance units for the UI (contact distance badge, map, etc.).
 *  false = kilometres (default), true = miles. Pure display preference. */
bool touchPrefsGetUseMiles();
bool touchPrefsSetUseMiles(bool use_miles);

/** Map tile source: false = tile server + on-device cache (default), true = read tiles off the
 *  microSD card (/tiles/<z>/<x>/<y>.jpg). Supported and persisted on T-Deck and T-Pager. */
bool touchPrefsGetTilesFromSd();
bool touchPrefsSetTilesFromSd(bool from_sd);

/** Map night mode: invert tile colours at render time (cache stays untouched).
 *  Default false. */
bool touchPrefsGetMapNight();
bool touchPrefsSetMapNight(bool on);

// Chat-history flush: consecutive failed off-thread (background) writes before
// the flush falls back to the blocking loop-task write (reliable, but the UI
// hitches for the write's duration). 0 = never fall back. Default 2.
uint8_t touchPrefsGetHistSyncAfter();
bool    touchPrefsSetHistSyncAfter(uint8_t n);

/** Max stored messages kept per chat; 0 = no per-chat cap. Default 250.
 *  Without a cap one busy channel can fill the whole shared ring, starving every other
 *  chat of history and slowing the UI down as the ring fills. */
uint16_t touchPrefsGetHistPerChat();
bool     touchPrefsSetHistPerChat(uint16_t n);

/** Last map zoom level, persisted so the map reopens where the user left it.
 *  0 = unset (let the auto-snap pick a level for the available tile pack). */
uint8_t touchPrefsGetMapZoom();
bool    touchPrefsSetMapZoom(uint8_t z);

/** Per-element visibility of the map's on-screen text/markers. All default true
 *  (shown), so existing installs are unchanged. */
bool touchPrefsGetMapShowCoords();
bool touchPrefsSetMapShowCoords(bool on);
bool touchPrefsGetMapShowTileXYZ();
bool touchPrefsSetMapShowTileXYZ(bool on);
bool touchPrefsGetMapTileDebug();
bool touchPrefsSetMapTileDebug(bool on);
bool touchPrefsGetMapShowContacts();
bool touchPrefsSetMapShowContacts(bool on);
bool touchPrefsGetMapShowLinks();
bool touchPrefsSetMapShowLinks(bool on);

/** Map tile style: 0 = OpenStreetMap (default), 1 = OpenTopoMap (topographic, opt-in). */
uint8_t touchPrefsGetMapStyle();
bool    touchPrefsSetMapStyle(uint8_t style);

/** microSD PMTiles archive shown on the map, by name: "<name>" selects
 *  /maps/<name>/<name>.pmtiles, "-" means folder tiles only, unset = automatic
 *  (the "osm" archive if present, else the first one found). */
constexpr int TOUCH_MAP_PMTILES_MAXLEN = 32;
int  touchPrefsGetMapPmTiles(char* out, int out_cap);
bool touchPrefsSetMapPmTiles(const char* name);

/* App drawer: large grid (one fewer column → bigger icons + labels, for low vision).
 * Default false = the compact grid (T-Deck 4 cols / Heltec V4 3 cols). */
bool touchPrefsGetAppGridLarge();
bool touchPrefsSetAppGridLarge(bool on);
/** Idle light-sleep feature: when ON, the device enters light sleep while the
 *  screen is off and all activity gates pass. Default OFF. */
bool touchPrefsGetSleepIdle();
bool touchPrefsSetSleepIdle(bool on);
bool touchPrefsGetLightSleep();      // automatic light sleep (PM builds, #960), default off
void touchPrefsSetLightSleep(bool on);

/* UI-size preset. Large-screen boards retain their 0..2 percentage mapping;
 * V4-R8 uses 0..2 font-only presets, and T-Pager uses four 0..3 semantic font
 * presets. Reboot to apply. */
uint8_t touchPrefsGetUiScale();
bool    touchPrefsSetUiScale(uint8_t scale);

/* T-Deck keyboard navigation: false (default) = keys type / jump tabs as usual;
 * true = when no text field is focused, the WASDZ cluster moves focus — W up, A
 * left, Z down, D right, S select, Q back — and the programmable tab hotkeys
 * (touchPrefsGetNavKey) jump straight to a tab. The trackball always stays a soft
 * mouse cursor. Applied live (no reboot). */
bool    touchPrefsGetKbdNav();
bool    touchPrefsSetKbdNav(bool on);

/* T-Deck trackball mode. TB_MODE_SCROLL (the default) scrolls whatever is under the middle
 * of the screen and can move that way; TB_MODE_CURSOR is the soft mouse cursor (a click taps
 * where it points); TB_MODE_NAV drives the focus-group D-pad nav (up/down/left/right move the
 * selection, centre click selects; the same logic as the Tanmatsu keypad). Independent of the
 * keyboard nav above. Applied live (no reboot). touchPrefsGetTbNav() = the mode is TB_MODE_NAV. */
enum : uint8_t { TB_MODE_CURSOR = 0, TB_MODE_NAV = 1, TB_MODE_SCROLL = 2 };
uint8_t touchPrefsGetTbMode();
bool    touchPrefsSetTbMode(uint8_t mode);
bool    touchPrefsGetTbNav();
bool    touchPrefsSetTbNav(bool on);
/* Opt-in (issue #64): when true, direct/login/admin unicast floods are tagged with the
 * node's default region scope so a region-scoped repeater that is your ONLY path will
 * re-flood them. Default false (unscoped) — leaving it off keeps cross-region login/DMs. */
bool    touchPrefsGetScopeDirect();
bool    touchPrefsSetScopeDirect(bool on);
/* Heltec V4.3 high-gain FEM LNA (~17 dB external receive amplifier). Default false (bypassed,
 * matching the hardware default). On = better sensitivity in quiet areas; can desensitize in
 * noisy/urban areas. Only meaningful on V4.3 (board.femLnaControllable()). */
bool    touchPrefsGetFemLna();
bool    touchPrefsSetFemLna(bool on);
uint8_t touchPrefsGetFemLnaMode();             // 0 off, 1 on, 2 automatic (measures where it helps)
bool    touchPrefsSetFemLnaMode(uint8_t mode);

/* New-message notify flash (T-Deck): briefly light the keyboard backlight + wake the screen when a
 * message arrives, like the Tanmatsu envelope LED. Opt-in (default off). */
bool    touchPrefsGetMsgFlash();
bool    touchPrefsSetMsgFlash(bool on);

static constexpr uint8_t TOUCH_ATTAKY_NOTIFY_COLOR_COUNT = 7;
bool    touchPrefsGetAttakyNotifyEnabled();
bool    touchPrefsSetAttakyNotifyEnabled(bool on);
uint8_t touchPrefsGetAttakyNotifyRoomColor();
bool    touchPrefsSetAttakyNotifyRoomColor(uint8_t color);
uint8_t touchPrefsGetAttakyNotifyDmColor();
bool    touchPrefsSetAttakyNotifyDmColor(uint8_t color);

/* Advertise on boot (#76): fire one flood self-advert ~6s after boot so peers with auto-add on
 * refresh our pubkey (useful after a reflash wiped storage). Opt-in, default off. All boards. */
bool    touchPrefsGetConsoleMode();   // boot into the LVGL-free console (CONSOLE_MODE.md)
bool    touchPrefsSetConsoleMode(bool on);
// Skip raw-protocol detection on the T-Deck keyboard and always use the older
// one. Reachable by touch, so it is a way out when a misdetection has left the
// keyboard typing nonsense (#341, #351).
bool    touchPrefsGetKbForceLegacy();
bool    touchPrefsSetKbForceLegacy(bool on);
bool    touchPrefsGetConsoleMonitor();      // console: show incoming messages live
bool    touchPrefsSetConsoleMonitor(bool on);

/** Cold-boot clock acquisition over SAVED Wi-Fi (#383, helpers/esp32/BootTimeSync.h).
 *  Both default OFF. The first enables the bounded, power-on-only session at all;
 *  the second additionally permits saved OPEN networks, which is a separate trust
 *  decision and is never implied by the first. */
bool    touchPrefsGetBootWifiTime();
bool    touchPrefsSetBootWifiTime(bool on);
uint16_t touchPrefsGetGpsFuzzM();
bool     touchPrefsSetGpsFuzzM(uint16_t m);
/** Answer a telemetry position REQUEST with the true fix instead of the advert
 *  displacement. Off by default. The advert is a broadcast and stays displaced
 *  either way; this only widens what a contact you already granted the location
 *  permission to receives, in an encrypted reply they asked for. */
bool     touchPrefsGetTelemLocExact();
bool     touchPrefsSetTelemLocExact(bool on);
bool    touchPrefsGetLoudAlerts();
bool    touchPrefsSetLoudAlerts(bool on);
bool    touchPrefsGetBootWifiTimeOpen();
bool    touchPrefsSetBootWifiTimeOpen(bool on);
bool    touchPrefsGetBootAdvert();
bool    touchPrefsSetBootAdvert(bool on);

/* Compact chat (IRC-style): one dense "HH:MM name: text" row per message instead of
 * bubbles, so far more history fits on screen. Opt-in, default off (bubbles). */
bool    touchPrefsGetCompactChat();
bool    touchPrefsSetCompactChat(bool on);

/* Buffered LoRa receive (experimental): a high-priority drain task lifts each packet
 * out of the radio within ~1 ms so UI-thread stalls can't overwrite unread packets
 * (the missed-messages class). Opt-in, default off = stock receive path. */
bool    touchPrefsGetRxQueue();
bool    touchPrefsSetRxQueue(bool on);
#if defined(WADA_RX_POWER_SAVING)
bool    touchPrefsGetRxDutyCycle();
bool    touchPrefsSetRxDutyCycle(bool on);
#endif
uint32_t touchPrefsGetAppHide();       // v46: app-drawer hide bitmask (Store page toggles)
bool     touchPrefsSetAppHide(uint32_t mask);
bool    touchPrefsGetRetryEcho();      // v44/v45: auto-retry sends until echoed/ACKed (opt-in)
bool    touchPrefsSetRetryEcho(bool on);
uint32_t touchPrefsGetClockFloor();               // monotonic send-timestamp floor (#89)
bool    touchPrefsSetClockFloor(uint32_t epoch);  // only ever grows; no-op below current
bool    touchPrefsLowerClockFloor(uint32_t epoch); // after a trusted backward clock correction

/* Periodic self-advert intervals (the standard MeshCore flood/local advert, on a timer). 0 = off.
 * Flood in hours; local zero-hop in minutes (0 or 60-240). Scheduled in UITask::loop via sendAdvert. */
uint16_t touchPrefsGetFloodAdvHrs();
bool     touchPrefsSetFloodAdvHrs(uint16_t hrs);
uint16_t touchPrefsGetLocalAdvMin();
bool     touchPrefsSetLocalAdvMin(uint16_t mins);

/* OTA update channel: opt-in to test/beta firmware. When on, the on-device update
 * check AND the Install-update download both point at the beta channel (releases/BETA)
 * instead of the stable channel (releases/TOUCH). Default off (stable). */
bool    touchPrefsGetBetaUpdates();
bool    touchPrefsSetBetaUpdates(bool on);

// Beta test reports. The ping is the opt-in anonymous install count; the
// reported-beta number is the build this device has already reported on.
bool     touchPrefsGetReportPing();
bool     touchPrefsSetReportPing(bool on);
uint16_t touchPrefsGetReportedBeta();
bool     touchPrefsSetReportedBeta(uint16_t n);

// Condense Nav (#592): in landscape, the main nav bar becomes a rail on the
// right edge and Home's launcher column shows icons only. Default off. Read
// when the UI is built, so a change takes effect after a restart.
bool     touchPrefsGetCondenseNav();
bool     touchPrefsSetCondenseNav(bool on);

// Remove old contacts (#719, Settings > Contact Management): while on, contacts not
// heard from in the given number of days (1..999, default 30) are deleted.
// Favourites are always kept. Default off.
constexpr uint16_t TOUCH_CT_PURGE_DEFAULT_DAYS = 30;
constexpr uint16_t TOUCH_CT_PURGE_MIN_DAYS = 1;
constexpr uint16_t TOUCH_CT_PURGE_MAX_DAYS = 999;
bool     touchPrefsGetContactPurge();
bool     touchPrefsSetContactPurge(bool on);
uint16_t touchPrefsGetContactPurgeDays();
bool     touchPrefsSetContactPurgeDays(uint16_t days);

// The Chats unread chip (#824, #901), stepping A -> U -> U | UR: every thread, only threads with
// unread messages, or unread plus threads waiting on my reply. Within the active
// All / Channels / Direct chip. Stored in the v73 chats_unread_only byte (0/1 kept their
// meaning, so no schema change). Default all.
constexpr uint8_t TOUCH_CHATS_ALL       = 0;
constexpr uint8_t TOUCH_CHATS_UNREAD    = 1;
constexpr uint8_t TOUCH_CHATS_UNREPLIED = 2;
uint8_t  touchPrefsGetChatsUnreadMode();
bool     touchPrefsSetChatsUnreadMode(uint8_t mode);
/** Where the navigation bar sits (Settings > Display > Navigation bar). Stored in the
 *  v66 condense_nav byte, so no schema change: 0 bottom (the default) and 1 right (the
 *  old Condense Nav rail) keep their meaning; 2 top and 3 left are new. Read once when
 *  the UI is built; changing it restarts. */
constexpr uint8_t TOUCH_NAV_BOTTOM = 0;
constexpr uint8_t TOUCH_NAV_RIGHT  = 1;
constexpr uint8_t TOUCH_NAV_TOP    = 2;
constexpr uint8_t TOUCH_NAV_LEFT   = 3;
uint8_t  touchPrefsGetNavPos();
bool     touchPrefsSetNavPos(uint8_t pos);

/* Keyboard-nav tab hotkeys: the ASCII key that jumps to each main tab while
 * keyboard navigation is on. `tab` is the tab index 0..4 = chat / contacts / home
 * / map / settings. Defaults E/R/T/U/I. Programmable in Settings → Keyboard. */
uint8_t touchPrefsGetNavKey(int tab);
bool    touchPrefsSetNavKey(int tab, uint8_t ch);

/* Map zoom control style: false (default) = a zoom slider (toggled by the on-map
 * button); true = a +/- button pair like older builds. Set in the Map options popup. */
bool    touchPrefsGetMapZoomButtons();
bool    touchPrefsSetMapZoomButtons(bool on);

/* Keyboard-nav control keys (ASCII), one per action: idx 0..5 = up, down, left,
 * right, select, back; 6..7 = scroll up, scroll down. Defaults W/Z/A/D/S/Q/F/C.
 * Programmable in Settings → Keyboard. */
uint8_t touchPrefsGetNavDirKey(int idx);
bool    touchPrefsSetNavDirKey(int idx, uint8_t ch);

/* Home tab default: false (default) = the Commander screen; true = the app drawer
 * (for users who prefer the launcher as their home). Toggled in the app drawer's cog. */
bool    touchPrefsGetHomeIsDrawer();
bool    touchPrefsSetHomeIsDrawer(bool on);

/* M9 Home-key behavior: when true and the app drawer is configured as Home,
 * pressing Home stays in or returns to the drawer instead of toggling Commander. */
bool    touchPrefsGetHomeKeyKeepsDrawer();
bool    touchPrefsSetHomeKeyKeepsDrawer(bool on);
// External Bluetooth LE keyboard (v61): Bluetooth serves the phone app (false)
// or the keyboard (true); the keyboard's layout; the paired keyboard, if any.
bool    touchPrefsGetBleKbdMode();
bool    touchPrefsSetBleKbdMode(bool keyboard);
uint8_t touchPrefsGetBleKbdLayout();
bool    touchPrefsSetBleKbdLayout(uint8_t layout);
// v62: the HID usage of a key that acts as Back besides Esc (0 = none).
uint8_t touchPrefsGetBleKbdBackKey();
bool    touchPrefsSetBleKbdBackKey(uint8_t usage);
bool    touchPrefsGetBleKbdPeer(uint8_t addr[6], uint8_t* addr_type, char* name, size_t name_cap);
bool    touchPrefsSetBleKbdPeer(const uint8_t addr[6], uint8_t addr_type, const char* name);

/** Hide the device/profile name in the status bar and move the clock to the
 *  left where the name used to be. Default false (name shown). */
bool touchPrefsGetHideNodeName();
bool touchPrefsSetHideNodeName(bool hide);

/** Show the low-key toast/chip when a contact is auto-discovered/added.
 *  Default true (toast shown). Off keeps the diag-log line + tab badge. */
bool touchPrefsGetNewContactToast();
bool touchPrefsSetNewContactToast(bool on);

/** Heltec V4 Expansion Kit only: show the bottom "Sensors" tab + the Home
 *  environment widget. Default true. Combined with a runtime check for any
 *  ENVIRONMENT sensor actually being present, so a bare V4 hides the UI even
 *  with this on. Read in buildUiTree → applies after a restart. */
bool touchPrefsGetShowSensorsTab();
bool touchPrefsSetShowSensorsTab(bool on);

/** Store all device data (identity/prefs/contacts/channels) on the SD card under
 *  /meshcomod instead of internal SPIFFS. T-Deck only; read at boot before data
 *  loads, so changing it requires a reboot. Default false (SPIFFS). */
bool touchPrefsGetUseSdStorage();
bool touchPrefsSetUseSdStorage(bool use_sd);
/** Boot-time read for main.cpp's storage decision (before SdNvsPrefs::useFile).
 *  Checks NVS, then SPIFFS /prefs/touch.kv for a file-only write. */
bool touchPrefsReadUseSdAtBoot();

/** Global UI orientation, applied at boot before the screens are built so the
 *  whole layout reflows to the rotated resolution. Stored as the raw LVGL
 *  rotation code: 0 = portrait (LV_DISP_ROT_NONE), 1 = 90° (LV_DISP_ROT_90),
 *  2 = 180°, 3 = 270° (LV_DISP_ROT_270). Default 0. Distinct from the
 *  transient keyboard-landscape toggle ("kbrot"); changing it reboots the
 *  device so the UI rebuilds at the new orientation. */
uint8_t touchPrefsGetUiRotation();
bool    touchPrefsSetUiRotation(uint8_t rot);
#if defined(HELTEC_LORA_V4_R8)
uint8_t touchPrefsGetRotKept();              // landscape the user kept (0xFF = none yet)
void    touchPrefsSetRotKept(uint8_t r);
bool    touchPrefsGetRotTrying();            // a landscape boot is waiting for "Keep"
void    touchPrefsSetRotTrying(bool on);
#endif
// Pre-storage boot copy of the rotation (raw NVS), for the boot logo. Falls back
// to touchPrefsGetUiRotation() when absent. Sync after touchPrefsReload().
uint8_t touchPrefsGetBootUiRotation();
void    touchPrefsSyncBootUiRotation();

/** Calibrated battery "full" voltage in mV — the reading captured when the pack
 *  was fully charged, treated as 100%. 0 = not calibrated (use the 4200 mV
 *  default Li-ion full point). Lets custom batteries / builds read 100%. */
uint16_t touchPrefsGetBattFullMv();
bool     touchPrefsSetBattFullMv(uint16_t mv);
/** The voltage the battery curve calls 0%, as a step: 0..3 = 3.3 / 3.4 / 3.5 / 3.6 V.
 *  Standalone key, default 0 (3.3 V). For packs that shut down above 3.3 V. */
uint8_t  touchPrefsGetBattEmptyStep();
void     touchPrefsSetBattEmptyStep(uint8_t step);

/** Saved Wi-Fi profile slots. The "active" credentials still live in the
 *  meshcomod NVS namespace (WifiRuntimeStore.cpp) and are what
 *  wifiConfigApply() uses; these slots are a touch-UI convenience so the
 *  operator can switch between home / office / hotspot without retyping the
 *  passphrase. Activating a slot copies its ssid+pwd into the active store
 *  and requests an apply. idx is 0..2.
 *  Each slot holds a short user-chosen label (e.g. "home"), the ssid, and
 *  the pwd. All strings are zero-terminated; pass empty string to clear. */
constexpr int TOUCH_WIFI_SLOT_COUNT  = 3;
constexpr int TOUCH_WIFI_LABEL_MAX   = 16;
bool touchPrefsGetWifiSlot(int idx, char* label, int label_cap,
                           char* ssid, int ssid_cap,
                           char* pwd, int pwd_cap);
bool touchPrefsSetWifiSlot(int idx, const char* label,
                           const char* ssid, const char* pwd);
/** Apply slot idx as the active Wi-Fi credentials and request a reconnect.
 *  Returns false if idx out of range or the slot is empty. */
bool touchPrefsActivateWifiSlot(int idx);

/** Saved "known networks" (iPhone/Android-style) — the reworked Wi-Fi store.
 *  Up to 8 networks, each {ssid, passphrase, auto-join flag, recency rank}.
 *  Rank is a monotonic counter bumped on connect: highest = most recently used
 *  (drives the saved-list order + which entry is evicted when full). The "active"
 *  credentials still live in the meshcomod NVS namespace; connecting copies a
 *  saved network into it + requests an apply. ssid/pwd sizes mirror
 *  WIFI_CONFIG_SSID_MAX (32) / WIFI_CONFIG_PWD_MAX (64). */
constexpr int TOUCH_WIFI_NET_COUNT = 8;
struct TouchWifiNet {
  bool     used;
  bool     auto_join;
  uint32_t rank;
  char     ssid[33];
  char     pwd[65];
};
/** Read saved network idx (0..7). out.used == false when the slot is empty. */
bool touchPrefsGetWifiNet(int idx, TouchWifiNet& out);
/** Index of the saved network with this exact ssid, or -1. */
int  touchPrefsFindWifiNet(const char* ssid);
/** Add or update a network by ssid (preserves the old passphrase when pwd is
 *  empty), bumping its recency. Evicts the least-recent when full. -> idx / -1. */
int  touchPrefsSaveWifiNet(const char* ssid, const char* pwd, bool auto_join);
/** Delete saved network idx. */
bool touchPrefsForgetWifiNet(int idx);
/** Set the auto-join flag on saved network idx. */
bool touchPrefsSetWifiNetAutoJoin(int idx, bool on);
/** Load saved network idx into the active credentials + request a reconnect,
 *  and bump its recency so a reboot reconnects to it. Returns false if empty. */
bool touchPrefsConnectWifiNet(int idx);

/** Favorite contacts. Identified by the first 6 bytes of their pubkey — same
 *  prefix the firmware uses for short-key contact lookups — so 16 favorites
 *  fit in a 96-byte NVS blob. Pure UI metadata; the firmware contact table
 *  is untouched.
 *  • touchPrefsIsFavorite: returns true if the 6-byte prefix is stored.
 *  • touchPrefsSetFavorite: add/remove; returns the new state (true = is
 *    favorite after the call). Silently ignores adds past the cap (16). */
constexpr int TOUCH_FAVORITES_MAX = 16;
constexpr int TOUCH_FAVORITE_KEY_BYTES = 6;
bool touchPrefsIsFavorite(const uint8_t* pub_key6);
bool touchPrefsSetFavorite(const uint8_t* pub_key6, bool fav);

/** Copy all stored favorite prefixes into `out_buf` in one NVS read. Returns
 *  the number of records actually copied (0 .. TOUCH_FAVORITES_MAX). Used
 *  by the contact-list refresh which would otherwise hit NVS once per
 *  contact — measurably slow when the contact table grows past a couple
 *  dozen entries.
 *  `out_buf` must be at least TOUCH_FAVORITES_MAX * TOUCH_FAVORITE_KEY_BYTES
 *  bytes (96). Pair with touchPrefsFavoritesSnapshotContains() for the
 *  membership check. */
int  touchPrefsCopyFavorites(uint8_t* out_buf);
bool touchPrefsFavoritesSnapshotContains(const uint8_t* snapshot, int count,
                                          const uint8_t* pub_key6);

/** Ignored / blocked senders. Same 6-byte-prefix scheme as favorites. Incoming
 *  messages from a stored prefix are dropped (no chat entry, no notification).
 *  Managed from the chat "Blocked users" sheet; long-press a message to block.
 *  • touchPrefsIsIgnored: true if the 6-byte prefix is stored.
 *  • touchPrefsSetIgnored: add/remove; returns the new ignored state.
 *  • touchPrefsCopyIgnored: copy all stored prefixes (for the manager UI). */
constexpr int TOUCH_IGNORED_MAX = 64;   // was 32; full = Block silently did nothing
constexpr int TOUCH_IGNORE_KEY_BYTES = 6;
bool touchPrefsIsIgnored(const uint8_t* pub_key6);
bool touchPrefsSetIgnored(const uint8_t* pub_key6, bool ignored);
int  touchPrefsCopyIgnored(uint8_t* out_buf);

/** Contact nicknames: a name of the user's own for a contact, shown in place of the
 *  one it advertises. Local to this device and never sent, so the mesh and the phone
 *  app keep the real name. Same 6-byte prefix as favorites, in one blob that stays
 *  under the SD backend's 2048-byte value cap (48 x 38 B).
 *  • touchPrefsCopyNicknames: every record in one read ([6-byte key][32-byte name,
 *    NUL padded]); out_buf holds TOUCH_NICK_MAX * TOUCH_NICK_REC_BYTES. Returns the count.
 *  • touchPrefsSetNickname: set or replace; "" or nullptr clears. False when the
 *    table is full or the write failed. */
constexpr int TOUCH_NICK_MAX = 48;
constexpr int TOUCH_NICK_NAME_BYTES = 32;   // UTF-8 with its NUL, as a contact name
constexpr int TOUCH_NICK_REC_BYTES = TOUCH_FAVORITE_KEY_BYTES + TOUCH_NICK_NAME_BYTES;
int  touchPrefsCopyNicknames(uint8_t* out_buf);
bool touchPrefsSetNickname(const uint8_t* pub_key6, const char* nick);

/** Ignored / blocked sender NAMES — for channel/room senders who are NOT saved
 *  contacts, so the 6-byte pubkey scheme above can't target them (e.g. a bot
 *  posting inside a joined room: posts carry only a display name, not a pubkey).
 *  Incoming channel/room messages whose parsed sender name is stored here are
 *  dropped (no bubble, no notification, no sound). Case-sensitive exact match.
 *  • touchPrefsIsNameIgnored / touchPrefsSetNameIgnored: membership + add/remove.
 *  • touchPrefsCopyIgnoredNames: copy every stored name into `out_buf`
 *    (>= TOUCH_IGNORED_NAMES_MAX * TOUCH_IGNORED_NAME_LEN bytes); returns count. */
constexpr int TOUCH_IGNORED_NAMES_MAX = 48;   // was 16 (1536 B blob, under the SD 2048 cap)
// Fixed NUL-padded slot, and it MUST stay >= UITask::MAX_SENDER_NAME + 1 — a slot narrower
// than a sender stores a cut name that the full-width RX check can never match again, so
// the block shows in the list and silently never fires. That invariant was prose only; it
// is now a static_assert in UITask.cpp. Widened 28 -> 32 with MAX_SENDER_NAME 24 -> 31; the
// slot width is baked into the stored blob (the entry count is its length / this), so the
// key was renamed in the same change to migrate rather than mis-slot the old one.
constexpr int TOUCH_IGNORED_NAME_LEN  = 32;
bool touchPrefsIsNameIgnored(const char* name);
bool touchPrefsSetNameIgnored(const char* name, bool ignored);
int  touchPrefsCopyIgnoredNames(char* out_buf);

/** Notification-sound prefs (the message chime itself stays on the core
 *  buzzer_quiet flag). @-mention chime is a SEPARATE enable + a distinct sound,
 *  so an operator can mute everything but still hear @-mentions. Volume is the
 *  T-Deck I2S amplitude (0..100); the V4 piezo can't vary volume. */
bool    touchPrefsGetSoundMessages();          // message chime on/off (under the master), default true
void    touchPrefsSetSoundMessages(bool on);
bool    touchPrefsGetDiscoveredAutoEvict();    // ring full -> auto-delete the oldest discovered node (default true)
void    touchPrefsSetDiscoveredAutoEvict(bool on);
uint8_t touchPrefsGetDiscoveredMaxHops();      // auto-delete discovered nodes heard via more hops than this (0 = off)
void    touchPrefsSetDiscoveredMaxHops(uint8_t hops);
bool    touchPrefsGetSoundMentions();          // default true
// Spam filter: drop incoming messages whose body is one character (#spam). Default OFF.
// Map: most contact dots drawn at once. 0 = no limit (default).
uint16_t touchPrefsGetMapMarkerCap();
void     touchPrefsSetMapMarkerCap(uint16_t n);
bool    touchPrefsGetIgnoreTinyMsgs();
void    touchPrefsSetIgnoreTinyMsgs(bool on);
// Spam filter (Settings > Blocking & spam, SpamFilter.h). The personal word
// list is stored as typed (comma or newline separated, at most TOUCH_SPAM_WORDS_MAX).
// The shared list is fetched over Wi-Fi and kept on flash; it is ON by default.
constexpr int TOUCH_SPAM_WORDS_MAX = 480;
int     touchPrefsGetSpamWords(char* out, int cap);
const char* touchPrefsSpamWordsPtr();          // the cached list itself (read-only)
bool    touchPrefsSetSpamWords(const char* list);
bool    touchPrefsGetSpamRepeats();            // default false
void    touchPrefsSetSpamRepeats(bool on);
bool    touchPrefsGetSpamFloods();             // default false
void    touchPrefsSetSpamFloods(bool on);
bool    touchPrefsGetSpamShared();             // legacy "shared list" switch: seeds the default list's on/off
// Block lists (Settings > Blocking & spam), like an ad blocker's lists: one line per list,
// "on|ts|count|id|name|url". Absent = the wadamesh list, on (or as the legacy switch says).
constexpr int TOUCH_BLK_LISTS_MAX = 8;
constexpr int TOUCH_BLK_CFG_MAX   = 1600;      // under the SD .kv 2048-byte value cap
int     touchPrefsGetBlockLists(char* out, int cap);
bool    touchPrefsSetBlockLists(const char* cfg);
uint32_t touchPrefsGetSpamSharedTs();          // epoch of the last good shared-list fetch
void    touchPrefsSetSpamSharedTs(uint32_t ts);
bool    touchPrefsGetHideTakTexts();
void    touchPrefsSetHideTakTexts(bool on);
void    touchPrefsSetSoundMentions(bool on);
bool    touchPrefsGetSoundDirect();            // direct/DM chime on/off, default true
void    touchPrefsSetSoundDirect(bool on);
uint8_t touchPrefsGetSoundVolume();            // 0..100, default 70
void    touchPrefsSetSoundVolume(uint8_t vol);
bool    touchPrefsGetVibrate();                // vibrate on notifications (boards with a motor), default false (Pager: true)
void    touchPrefsSetVibrate(bool on);
uint8_t touchPrefsGetVibratePattern();         // TOUCH_VIB_* style, default TOUCH_VIB_PULSE
void    touchPrefsSetVibratePattern(uint8_t pat);
enum { TOUCH_VIB_PULSE = 0, TOUCH_VIB_GENTLE, TOUCH_VIB_LONG, TOUCH_VIB_HEARTBEAT, TOUCH_VIB_COUNT };

/** Do Not Disturb: silences the incoming-message chime during a daily time
 *  window. Start/end are half-hour slots (0..47, slot = hour*2 + (min>=30)),
 *  so the window can be set in 30-minute steps. The window may wrap past
 *  midnight (start > end means "start..23:59 AND 00:00..end"); start == end
 *  is a zero-length "never active" window. Only gates the sound chokepoint in
 *  newMsgImpl() — chat bubbles/badges/unread counts are unaffected, and
 *  Settings-page sound previews still play while DND is on. */
bool    touchPrefsGetDndEnabled();             // default false
void    touchPrefsSetDndEnabled(bool on);
uint8_t touchPrefsGetDndStartSlot();           // 0..47, default 44 (22:00)
void    touchPrefsSetDndStartSlot(uint8_t slot);
uint8_t touchPrefsGetDndEndSlot();             // 0..47, default 12 (06:00)
void    touchPrefsSetDndEndSlot(uint8_t slot);

/** Per-event notification sound FILE (empty = built-in chime). Slot:
 *  0 = message, 1 = direct/DM, 2 = @-mention. Stored as a path pref like the
 *  lock wallpaper ("" | "/sounds/x.wav" | "sd:/x.wav"). T-Deck only. */
enum { TOUCH_SND_MSG = 0, TOUCH_SND_DM = 1, TOUCH_SND_MEN = 2 };
constexpr int TOUCH_SOUND_PATH_MAXLEN = 128;
int  touchPrefsGetSoundFile(int slot, char* out, int out_cap);
bool touchPrefsSetSoundFile(int slot, const char* path);

/** Tanmatsu keyboard backlight brightness, 0–100 %. Default 100. Separate from
 *  screen brightness (touchPrefsGet/SetBrightness) and volume (…SoundVolume). */
uint8_t touchPrefsGetKbdBacklight();
void    touchPrefsSetKbdBacklight(uint8_t pct);
bool    touchPrefsGetEnterSends();             // Enter key sends a chat message (default true)
void    touchPrefsSetEnterSends(bool on);
bool    touchPrefsGetCityOnHome();             // Home shows the city the GPS fix is in (default false)
void    touchPrefsSetCityOnHome(bool on);
bool    touchPrefsGetClock12h();               // 12-hour clock (default false = 24h)
void    touchPrefsSetClock12h(bool on);
bool    touchPrefsGetMeshClock();              // show the time two signed peers agree on (#939, default off)
void    touchPrefsSetMeshClock(bool on);
bool    touchPrefsGetNavMenubarKeys();         // show per-tab nav hotkey letters over the menubar (default false = hidden)
void    touchPrefsSetNavMenubarKeys(bool on);
bool    touchPrefsGetScrollReverse();          // invert trackball/scrollball direction (default false)
void    touchPrefsSetScrollReverse(bool on);
bool    touchPrefsGetEdgeScroll();             // push cursor past edge to scroll content (default false)
void    touchPrefsSetEdgeScroll(bool on);
bool    touchPrefsGetTrackballOn();            // T-Deck trackball in use (default true; off for a ball that rolls and clicks by itself)
void    touchPrefsSetTrackballOn(bool on);
bool    touchPrefsGetLockOnScreenOff();        // idle screen-off auto-locks (default false; forced on for Pro/Max e-paper)
void    touchPrefsSetLockOnScreenOff(bool on);
bool    touchPrefsGetLockOnBoot();             // start locked after a reset or power-on (default false; a PIN locks at boot anyway)
void    touchPrefsSetLockOnBoot(bool on);
// Optional unlock PIN: four characters, digits and letters (letters match in either
// case). Only a salted SHA-256 of it is stored. touchPrefsPinSet(nullptr) removes it.
static constexpr int TOUCH_PIN_LEN = 4;
bool    touchPrefsPinIsSet();
bool    touchPrefsPinCheck(const char* pin);
bool    touchPrefsPinSet(const char* pin);
// Wrong PIN tries in a row, kept across reboots so restarting does not reset the wait.
uint8_t touchPrefsPinFails();
void    touchPrefsSetPinFails(uint8_t n);
// Constellation screensaver. Standalone keys like lock_off, not Config fields: no
// schema bump, no migration. Both default ON -- the screensaver only runs while
// charging unless the second is turned off, so a device on battery behaves
// exactly as before.
bool    touchPrefsGetScreensaver();
void    touchPrefsSetScreensaver(bool on);
// How long the screensaver shows on battery before the screen goes dark: 0..60 s
// (0 = straight to dark), 15 s until chosen. And whether it stays on for as long as
// external power is connected (default on).
uint8_t touchPrefsGetScreensaverBatterySecs();
void    touchPrefsSetScreensaverBatterySecs(uint8_t secs);
bool    touchPrefsGetScreensaverAlwaysOnPower();
void    touchPrefsSetScreensaverAlwaysOnPower(bool on);
// Keep north up (#706): the Constellation does not turn. Standalone key, default off.
bool    touchPrefsGetScreensaverNorthUp();
void    touchPrefsSetScreensaverNorthUp(bool on);
// The Constellation's range (0 = Auto, fits the farthest node; 1..3 = 5 / 20 / 50 in
// the distance unit) and "Favorites only". Standalone keys, default Auto / off.
uint8_t touchPrefsGetScreensaverRange();
void    touchPrefsSetScreensaverRange(uint8_t idx);
bool    touchPrefsGetScreensaverFavOnly();
void    touchPrefsSetScreensaverFavOnly(bool on);
bool    touchPrefsGetScreensaverDndDark();   // dark instead of the screensaver during DND (#1046), default off
void    touchPrefsSetScreensaverDndDark(bool on);
bool    touchPrefsGetLockPreviews();           // message text on the lock screen's unread cards (default true)
void    touchPrefsSetLockPreviews(bool on);
bool    touchPrefsGetGlanceWhenLocked();       // "at a glance" also fires while manually/idle locked, not just unlocked+dimmed (default false)
void    touchPrefsSetGlanceWhenLocked(bool on);
#if defined(TLORA_PAGER)
bool    touchPrefsGetVibrateInput();          // Pager: a click per key / knob detent (default false)
void    touchPrefsSetVibrateInput(bool on);
uint8_t touchPrefsGetVibrateKeyLevel();       // 0 off, 1 light, 2 strong (the vib_in key; its old "on" = strong)
void    touchPrefsSetVibrateKeyLevel(uint8_t level);
uint8_t touchPrefsGetVibrateStrength();       // 0 light, 1 medium, 2 strong (default 2)
void    touchPrefsSetVibrateStrength(uint8_t s);
uint8_t touchPrefsGetVibratePattern(uint8_t kind);   // kind 0 message, 1 DM, 2 @mention -> PagerVibPattern
void    touchPrefsSetVibratePattern(uint8_t kind, uint8_t pattern);
// Pager charging (Settings > Battery > Charging). Deliberately not in the backup:
// a restore must never bring back a limit someone else chose to take a risk with.
uint16_t touchPrefsGetChargeMa();            // fast-charge current, mA (default 704)
void     touchPrefsSetChargeMa(uint16_t ma);
uint16_t touchPrefsGetChargeMv();            // charge voltage, mV (default 4288)
void     touchPrefsSetChargeMv(uint16_t mv);
uint8_t  touchPrefsGetChargeTmax();          // stop charging above this, deg C; 0 = guard off (default 45)
void     touchPrefsSetChargeTmax(uint8_t c);
uint8_t  touchPrefsGetChargeTmin();          // stop charging below this, deg C (default 0)
void     touchPrefsSetChargeTmin(uint8_t c);
bool     touchPrefsGetChargeCare();          // battery care: stop at 80 %, resume below 75 % (default off)
void     touchPrefsSetChargeCare(bool on);
uint32_t touchPrefsGetBattDayKey();          // local date (YYYYMMDD) the daily mAh count below belongs to
void     touchPrefsSetBattDayKey(uint32_t key);
uint32_t touchPrefsGetBattDayMah();          // mAh drawn: today in the low 16 bits, the day before in the high
void     touchPrefsSetBattDayMah(uint32_t v); // (0xFFFF = not known). Not in the backup: it is this pack's.
uint32_t touchPrefsGetBattUse();             // average draw on battery: 0.1 mA low 16 bits, minutes seen high
void     touchPrefsSetBattUse(uint32_t v);
#endif
// Low battery warning / switch-off (default on): Pager and M9 by state of charge, and
// since beta_117 the T-Deck and V4 by voltage (CAP_LOWBATT_GUARD).
bool     touchPrefsGetLowBattWarn();
void     touchPrefsSetLowBattWarn(bool on);
#if defined(TLORA_PAGER) || defined(HAS_THINKNODE_M9) || defined(HAS_M9_IMU)
bool     touchPrefsGetFaceDownQuiet();       // lying face down: screen off, no sound or vibration (default off)
void     touchPrefsSetFaceDownQuiet(bool on);
bool     touchPrefsGetPickupWake();          // lifting it off a table lights the screen (default off)
void     touchPrefsSetPickupWake(bool on);
#endif
#if defined(HAS_TDISPLAY_P4)
uint8_t  touchPrefsGetAutoRotate();          // accelerometer auto-rotate: 0 off, 1 flip only, 2 full (default 0)
void     touchPrefsSetAutoRotate(uint8_t mode);
#endif
bool    touchPrefsGetGlanceEnabled();          // master "at a glance" feature toggle (default true)
void    touchPrefsSetGlanceEnabled(bool on);

/** Per-channel mute, keyed by channel name. Bit 0 = mute messages, bit 1 =
 *  mute @-mentions. Suppresses the notification SOUND for that channel (the
 *  unread badge/divider still work). A small name-keyed NVS blob. */
constexpr int TOUCH_CHMUTE_MAX  = 24;
constexpr int TOUCH_CHMUTE_NAME = 32;
constexpr uint8_t TOUCH_CHMUTE_MSG = 0x1;
constexpr uint8_t TOUCH_CHMUTE_MEN = 0x2;
uint8_t touchPrefsGetChannelMute(const char* name);
int  touchPrefsChannelMuteCount();
bool touchPrefsChannelMuteAt(int i, char* name, size_t cap, uint8_t* flags);
void touchPrefsClearChannelMutes();
void    touchPrefsSetChannelMute(const char* name, uint8_t flags);
bool    touchPrefsGetChannelEmoji(const char* name, char* out, size_t cap);  // a conversation's avatar emoji (channel or chat); false/empty = its glyph
bool    touchPrefsSetChannelEmoji(const char* name, const char* utf8);       // empty/null clears back to the glyph; false when the table is full
/** "Dismiss" on a thread waiting for my reply (#901): remembers which message was waiting
 *  (its key, UITask::threadAwaitingReply), so the thread leaves the U | UR filter until a newer
 *  message is waiting. Name-keyed NVS blob; the oldest entry gives way when it is full. */
uint32_t touchPrefsGetReplyDismiss(const char* name);                        // 0 = none
void     touchPrefsSetReplyDismiss(const char* name, uint32_t key);          // 0 clears

/** Generic NVS blob (key/value). Used to persist the discovered-nodes list so
 *  it survives a reboot. getBlob returns the byte count copied (0 if absent). */
size_t touchPrefsGetBlob(const char* key, uint8_t* out, size_t maxlen);
bool   touchPrefsSetBlob(const char* key, const uint8_t* data, size_t len);

/** Map tile-server base URL. The device fetches missing map tiles by
 *  HTTP GET against `<base>/<z>/<x>/<y>.png`. Defaults to the meshcomod
 *  proxy. Plain HTTP only — mbedTLS doesn't fit in the ~5 KB of internal
 *  heap that survives Wi-Fi association, so the proxy does the HTTPS
 *  upstream to OSM. The default base is reasonable; expose it in
 *  Settings so the user can point at their own proxy / self-hosted
 *  tile-server if they prefer. */
constexpr int TOUCH_TILE_SERVER_MAXLEN = 80;
int  touchPrefsGetTileServer(char* out, int out_cap);
bool touchPrefsSetTileServer(const char* url);

/** Region scope (display name only). The actual flood-scope key lives in the
 *  mesh NodePrefs (default_scope_key, derived via MyMesh::setDefaultFloodScope);
 *  this just remembers the human-readable "#region" the user typed so the radio
 *  settings field can show it back. Empty = unscoped. */
constexpr int TOUCH_REGION_SCOPE_MAXLEN = 31;  // '#' + 29-byte public name + NUL
int  touchPrefsGetRegionScope(char* out, int out_cap);
bool touchPrefsSetRegionScope(const char* name);

/** Per-channel region-scope override (overrides the default flood scope for that
 *  channel's outgoing messages). Keyed by channel slot; blank = inherit default. */
int  touchPrefsGetChannelScope(int slot, char* out, int out_cap);
bool touchPrefsSetChannelScope(int slot, const char* name);

/** Remembered repeater admin passwords. Keyed by the first 6 bytes of the
 *  repeater's pubkey, value is the null-terminated password (max 15 chars
 *  to match what sendLogin truncates to). Stored as a single NVS blob of
 *  up to 16 fixed-size records; an empty/cleared entry is removed from the
 *  blob. Pure UI convenience — the firmware doesn't look at this; only
 *  the touch admin login modal reads/writes it. */
constexpr int TOUCH_REPEATER_PW_MAX     = 16;
constexpr int TOUCH_REPEATER_PW_KEY_LEN = 6;
constexpr int TOUCH_REPEATER_PW_LEN     = 16;   // 15 chars + null
int  touchPrefsGetRepeaterPassword(const uint8_t* pub_key6, char* out, int out_cap);
bool touchPrefsSetRepeaterPassword(const uint8_t* pub_key6, const char* password);

/** Lock-screen wallpaper. Either an internal SPIFFS path (e.g.
 *  "/lock/placeholder.jpg") or an SD-card path prefixed with "sd:" (e.g.
 *  "sd:/walls/x.jpg"). The lockscreen falls back to the embedded placeholder
 *  if the file is missing or won't decode. Default = the placeholder path. */
constexpr int TOUCH_LOCK_WALLPAPER_MAXLEN = 128;
int  touchPrefsGetLockWallpaper(char* out, int out_cap);
bool touchPrefsSetLockWallpaper(const char* path);
/** Back to the built-in wallpaper (#626): forgets the chosen path. */
bool touchPrefsResetLockWallpaper();
/** The path that means "no picture of your own". */
const char* touchPrefsDefaultLockWallpaper();

/** Lock-screen text colour (clock + labels) as 0xRRGGBB. Default soft white. */
uint32_t touchPrefsGetLockTextColor();
bool     touchPrefsSetLockTextColor(uint32_t rgb);

/** Colourful chat bubbles: colour every bubble + sender name by a hash of the
 *  sender's display name, so the same name always gets the same colour. Off by
 *  default. */
bool touchPrefsGetColorfulBubbles();
bool touchPrefsSetColorfulBubbles(bool on);

/** Settings > Theme (standalone keys, so no schema bump and no migration).
 *  Chat icons: 0 the glyph marks, 1 initials in a coloured ball (default 0).
 *  MORE COLORS!: on unless turned off; its style 0 Regular, 1 Neon, 2 Pastel.
 *  Taste the rainbow: off unless turned on (it implies MORE COLORS!).
 *  The colour looks apply at the next boot; chat icons apply at once. */
constexpr uint8_t TOUCH_LOOK_REGULAR = 0;
constexpr uint8_t TOUCH_LOOK_NEON    = 1;
constexpr uint8_t TOUCH_LOOK_PASTEL  = 2;
constexpr uint8_t TOUCH_LOOK_PHOSPHOR = 3;   // green-on-black terminal (Cardputer Zero builds only: LCD and GTK desktop)
#if defined(WADA_ZERO) || defined(WADA_GTK)
constexpr uint8_t TOUCH_LOOK_MAX = TOUCH_LOOK_PHOSPHOR;
#else
constexpr uint8_t TOUCH_LOOK_MAX = TOUCH_LOOK_PASTEL;
#endif
bool    touchPrefsGetFixedNavigation();
bool    touchPrefsSetFixedNavigation(bool fixed);
uint8_t touchPrefsGetChatIcons();
void    touchPrefsSetChatIcons(uint8_t style);
bool    touchPrefsGetMoreColors();
void    touchPrefsSetMoreColors(bool on);
uint8_t touchPrefsGetColorStyle();
void    touchPrefsSetColorStyle(uint8_t style);
bool    touchPrefsGetRainbow();
void    touchPrefsSetRainbow(bool on);
// Settings > Theme > Colour > Mute colours and animations (default OFF, at next boot):
// no animations or boot splash, a muted palette, no background, glass or see-through
// layers. The looks above keep their saved values and return when it is turned off.
bool    touchPrefsGetMuted();
void    touchPrefsSetMuted(bool on);
// Its tone (TOUCH_MUTE_TONE_*, default Slate), and whether the tone colours the whole
// screen (default ON) or only the accent.
enum : uint8_t { TOUCH_MUTE_TONE_SLATE = 0, TOUCH_MUTE_TONE_SEPIA, TOUCH_MUTE_TONE_GREY,
                 TOUCH_MUTE_TONE_SAGE, TOUCH_MUTE_TONE_DUSK, TOUCH_MUTE_TONE_N };
uint8_t touchPrefsGetMuteTone();
void    touchPrefsSetMuteTone(uint8_t tone);
bool    touchPrefsGetMuteTint();
void    touchPrefsSetMuteTint(bool whole);
// Settings > Theme > Glass tiles: Home widgets, cards and control panel tiles are frosted
// glass over the background (default ON, today's look); off = opaque panel-colour fills.
bool    touchPrefsGetGlassTiles();
void    touchPrefsSetGlassTiles(bool on);
// Settings > Theme > Background: what is behind every screen. A plain colour is kept dark
// (by night) or light (by day) enough for the text; 0xFFFFFFFF follows the accent.
enum : uint8_t { TOUCH_BG_AURORA = 0, TOUCH_BG_AURORA_MOVING = 1, TOUCH_BG_COLOR = 2, TOUCH_BG_IMAGE = 3,
                 TOUCH_BG_NONE = 4 };   // NONE: the plain theme (black by night, its light grey-white by day)
// Settings > GPS > Save battery: the receiver rests between position checks, this
// often (index into 2 / 5 / 15 / 30 minutes). The battery saver implies it.
// Bluetooth idle-off (beta_117, the Battery profile): minutes of dark screen with no phone
// connected before advertising stops; it resumes when the screen wakes. 0 = never.
// Touch wakes the screen (beta_117, #87): 0 = with the screen dark, touches are ignored
// and only a button or key wakes it (accidental touches in a pocket). Default on.
bool    touchPrefsGetTouchWakes();
void    touchPrefsSetTouchWakes(bool on);
// The Heltec V4 Expansion Kit's IO button (beta_117, #419): the action for a press and for
// a hold (UITask's kBtnActions; 0 = the default, Back / Home).
uint8_t touchPrefsGetIoButton(bool hold);
void    touchPrefsSetIoButton(bool hold, uint8_t action);
uint8_t touchPrefsGetBleIdleMin();
void    touchPrefsSetBleIdleMin(uint8_t min);
bool    touchPrefsGetGpsSaver();
void    touchPrefsSetGpsSaver(bool on);
uint8_t touchPrefsGetGpsSaverEvery();
void    touchPrefsSetGpsSaverEvery(uint8_t idx);
uint8_t  touchPrefsGetBackground();
void     touchPrefsSetBackground(uint8_t kind);
uint32_t touchPrefsGetBackgroundColor();
void     touchPrefsSetBackgroundColor(uint32_t rgb);
int      touchPrefsGetBackgroundImage(char* out, int out_cap);   // "sd:/path" or an internal path
bool     touchPrefsSetBackgroundImage(const char* path);
// How strongly a picture of your own is toned down behind the text: the Theme's
// background picture (darkened by night, lightened by day) and the lock-screen wallpaper
// (a black veil). TOUCH_DIM_STRONG, the default, is the look before the setting existed.
enum : uint8_t { TOUCH_DIM_OFF = 0, TOUCH_DIM_LIGHT = 1, TOUCH_DIM_MEDIUM = 2, TOUCH_DIM_STRONG = 3 };
uint8_t  touchPrefsGetBackgroundDim();
void     touchPrefsSetBackgroundDim(uint8_t level);
uint8_t  touchPrefsGetLockDim();
void     touchPrefsSetLockDim(uint8_t level);

/** Tanmatsu message-notification LED: flash the envelope-icon LED on a new message and breathe it
 *  softly while there are unread messages. Default ON. Tanmatsu-only (no such LED on T-Deck/V4). */
#if defined(HAS_TANMATSU)
bool touchPrefsGetMsgLed();
void touchPrefsSetMsgLed(bool on);
#endif

/** UI accent colour (buttons, active tab, keyboard, highlights) as 0xRRGGBB.
 *  Default = the stock neutral gray; the picker keeps it dark enough that the
 *  off-white text stays readable. */
uint32_t touchPrefsGetAccentColor();
bool     touchPrefsSetAccentColor(uint32_t rgb);

/** Manual clock correction in whole hours, applied on top of the automatic
 *  (NTP / companion / mesh) time when rendering local time. Range -23..+23,
 *  default 0. Display-only — the RTC and mesh timestamps stay UTC. */
int  touchPrefsGetTimeOffsetHours();
bool touchPrefsSetTimeOffsetHours(int hours);

/** Time-zone picker. A curated list of named zones, each carrying the correct
 *  POSIX TZ string WITH that region's DST rules, so non-European users get the
 *  right time year-round instead of being stuck on the CET base + EU DST dates.
 *  Zones are identified by a PERMANENT id (helpers/TimeZones.h: the saved value);
 *  the picker shows them in its own order, row -> id via touchPrefsTimezoneAt().
 *  Default id 0 == "Europe (CET/CEST)" (unchanged behaviour). Id 16 is
 *  "Custom (UTC offset)", which uses touchPrefsGetTimeOffsetHours() as a fixed,
 *  no-DST offset. touchPrefsBuildLocalTz() resolves the selected zone. */
int         touchPrefsTimezoneCount();           // number of picker rows
int         touchPrefsTimezoneAt(int row);       // picker row -> zone id
const char* touchPrefsTimezoneLabel(int id);     // display label of a zone id
uint8_t     touchPrefsGetTimezone();             // selected zone id (default 0)
void        touchPrefsSetTimezone(uint8_t id);

/** Build the POSIX TZ string for local-time display from the selected time zone
 *  (touchPrefsGetTimezone), or a fixed UTC offset for the "Custom" entry. Used by
 *  both the boot-time setenv and the Wi-Fi NTP sync so it's honoured everywhere.
 *  `out` is always null-terminated when out_cap > 0. */
void touchPrefsBuildLocalTz(char* out, int out_cap);

/** First-boot setup wizard completion flag. false until the user finishes (or
 *  skips) the on-device setup flow (welcome → name → region → Wi-Fi); true
 *  thereafter so the wizard never reappears on subsequent boots. */
bool touchPrefsGetSetupDone();
bool touchPrefsSetSetupDone(bool done);

/** GPS serial baud override. The T-Deck Plus GPS runs at 38400; the older
 *  T-Deck v1.0 needs 9600. The build hard-codes GPS_BAUD_RATE, so this NVS
 *  override lets the user match their hardware without a rebuild. Read at GPS
 *  init; `fallback` is the compile-time default. Applied on reboot. */
uint32_t touchPrefsGetGpsBaud(uint32_t fallback);
bool     touchPrefsSetGpsBaud(uint32_t baud);   // 0 = no choice ("Auto")
/** Whether the user picked a speed (touchPrefsSetGpsBaud with a non-zero baud). */
bool     touchPrefsGpsBaudChosen();
/** The speed the probe locked on while nothing was picked (CAP_GPS_BAUD_FIND
 *  boards). touchPrefsGetGpsBaud returns it when there is no choice, so the next
 *  start opens the UART at the right speed. Written only when it changes. */
void     touchPrefsSetGpsBaudFound(uint32_t baud);

/** Mesh signal auto-discover probe. When ON (default), the firmware sends a ZERO-HOP
 *  node-discover request (never repeated) while the screen is on and no direct neighbour
 *  has been heard for the poll interval; each neighbouring repeater answers and the reply
 *  drives the top-bar signal bars and the home-graph readout. The poll interval is in
 *  whole minutes, clamped 1..1440. "Moving" (default ON): with a GPS fix, probe only after
 *  moving ~250 m, or hourly as a keep-alive. Exposed in the home-graph "Signal & traffic"
 *  popup (tap the graph) and Radio & Mesh > Signal probe. */
bool     touchPrefsGetSigProbeEnabled();
bool     touchPrefsSetSigProbeEnabled(bool on);
uint16_t touchPrefsGetSigPollMins();
bool     touchPrefsGetSigProbeMoving();
void     touchPrefsSetSigProbeMoving(bool on);

/* Boards with a switchable LoRa antenna (CAP_ANTENNA_SELECT, the T-Display P4): "Always use the
 * external antenna". OFF by default, and then every boot comes up on the on-board antenna and the
 * Radio settings antenna choice stays session-only (see the note in the .cpp). ON is an explicit,
 * confirmed opt-in that makes boot select the external (MMCX) socket. Its own NVS key, NOT the
 * reserved cfg byte p4_antenna, and NOT in the settings backup. */
bool     touchPrefsGetAntExtAlways();
void     touchPrefsSetAntExtAlways(bool on);
bool     touchPrefsSetSigPollMins(uint16_t mins);

/** Settings backup: the screen and app preferences (display, sounds, keyboard,
 *  map, notifications, quick replies, favourites/ignores, channel mute/emoji/scope,
 *  repeater passwords, saved Wi-Fi networks...). Export writes a JSON array of
 *  ["key","type","value"] triples (type c=u8 s=u16 u=u32 t=string b=hex blob) to
 *  `out`; each import call restores one triple, accepting only keys and types
 *  this build would write itself. The packed "cfg" blob is merged field by field,
 *  keeping settings tied to this particular unit (battery calibration, GPS baud,
 *  paired BLE keyboard, boot modes, clock floor, FEM, beta-report counters). */
class Print;
void touchPrefsBackupExport(Print& out);
bool touchPrefsBackupRestore(const char* key, char type, const char* value);

#endif
