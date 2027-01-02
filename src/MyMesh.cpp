#include "MyMesh.h"
#include <esp_heap_caps.h>

#include <Arduino.h> // needed for PlatformIO
#include <Mesh.h>
#include <ArduinoJson.h>   // settings backup import (uiImportBackup)
#include <string.h>
#include <SHA256.h>   // derive a region's flood-scope key from its #hashtag name
#include <time.h>     // gmtime_r for the "clock" CLI command
#ifdef ESP32
#include <mbedtls/base64.h>   // "fadd" serial-sideload chunks
#endif
#ifdef ESP32
#include <esp_system.h>          // esp_restart for the "bootloader" CLI command
#if !defined(HAS_TANMATSU) && !defined(HAS_TDISPLAY_P4) && !defined(HAS_CROWPANEL_P4_101)
#include <soc/rtc_cntl_reg.h>    // RTC_CNTL_OPTION1_REG / FORCE_DOWNLOAD_BOOT (S3-only; both P4 boards lack it)
#endif
#endif
#include <helpers/AdvertDataHelpers.h>
#include <helpers/CoreChatRatchet.h>
#include "helpers/CompanionRetryPolicy.h"
#include "helpers/esp32/WdtHeavyGuard.h"   // eviction blob deletes are SPIFFS-GC-prone (#222)
#include <helpers/HttpOtaDisplayState.h>
#include <helpers/RepeaterTcpOtaEmit.h>
#include "WiFiConfig.h"
#if defined(ESP32) && defined(HAS_TOUCH_UI)
#include "helpers/esp32/TouchPrefsStore.h"
#elif defined(ESP32)
#include <Preferences.h>
// No touch UI, so no settings store of its own (web/node's wadamesh-node): the one value
// kept there, the AGC reset interval, goes straight to NVS.
static size_t touchPrefsGetBlob(const char* key, uint8_t* out, size_t maxlen) {
  Preferences p;
  if (!p.begin("mesh", true)) return 0;
  const size_t n = p.isKey(key) ? p.getBytes(key, out, maxlen) : 0;
  p.end();
  return n;
}
static bool touchPrefsSetBlob(const char* key, const uint8_t* data, size_t len) {
  Preferences p;
  if (!p.begin("mesh", false)) return false;
  const bool ok = p.putBytes(key, data, len) == len;
  p.end();
  return ok;
}
#endif
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
#include <WiFi.h>
#endif
#ifdef MULTI_TRANSPORT_COMPANION
// QUOTED on purpose: the vendored core lib ships a STALE copy of this header in its
// include path (no bleAllowNextRxLog); quotes force the local src/ copy we compile.
#include "helpers/esp32/MultiTransportCompanionInterface.h"
#include "helpers/esp32/MqttBridge.h"
#endif
#endif

// True while the USB Files app owns the USB serial port (ui-touch/UsbFilesSession.h).
// Defined in UITask.cpp, which every target builds.
extern volatile bool g_usb_files_owns_serial;

#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
/** While `ota url` runs, pin WS/TCP reply target so OTA progress survives yield() and checkRecvFrame. */
static int s_companion_ota_pinned_reply_target = -1;
#endif

static void persistProtocolClockBeforeReset(mesh::RTCClock* clock) {
#if defined(ESP32) && defined(HAS_TOUCH_UI)
  if (clock) touchPrefsSetClockFloor(clock->getCurrentTime());
  touchPrefsFlush();
#else
  (void)clock;
#endif
}

#define CMD_APP_START                 1
#define CMD_SEND_TXT_MSG              2
#define CMD_SEND_CHANNEL_TXT_MSG      3
#define CMD_GET_CONTACTS              4 // with optional 'since' (for efficient sync)
#define CMD_GET_DEVICE_TIME           5
#define CMD_SET_DEVICE_TIME           6
#define CMD_SEND_SELF_ADVERT          7
#define CMD_SET_ADVERT_NAME           8
#define CMD_ADD_UPDATE_CONTACT        9
#define CMD_SYNC_NEXT_MESSAGE         10
#define CMD_SET_RADIO_PARAMS          11
#define CMD_SET_RADIO_TX_POWER        12
#define CMD_RESET_PATH                13
#define CMD_SET_ADVERT_LATLON         14
#define CMD_REMOVE_CONTACT            15
#define CMD_SHARE_CONTACT             16
#define CMD_EXPORT_CONTACT            17
#define CMD_IMPORT_CONTACT            18
#define CMD_REBOOT                    19
#define CMD_GET_BATT_AND_STORAGE      20   // was CMD_GET_BATTERY_VOLTAGE
#define CMD_SET_TUNING_PARAMS         21
#define CMD_DEVICE_QUERY              22
#define CMD_EXPORT_PRIVATE_KEY        23
#define CMD_IMPORT_PRIVATE_KEY        24
#define CMD_SEND_RAW_DATA             25
#define CMD_SEND_LOGIN                26
#define CMD_SEND_STATUS_REQ           27
#define CMD_HAS_CONNECTION            28
#define CMD_LOGOUT                    29 // 'Disconnect'
#define CMD_GET_CONTACT_BY_KEY        30
#define CMD_GET_CHANNEL               31
#define CMD_SET_CHANNEL               32
#define CMD_SIGN_START                33
#define CMD_SIGN_DATA                 34
#define CMD_SIGN_FINISH               35
#define CMD_SEND_TRACE_PATH           36
#define CMD_SET_DEVICE_PIN            37
#define CMD_SET_OTHER_PARAMS          38
#define CMD_SEND_TELEMETRY_REQ        39  // can deprecate this
#define CMD_GET_CUSTOM_VARS           40
#define CMD_SET_CUSTOM_VAR            41
#define CMD_GET_ADVERT_PATH           42
#define CMD_GET_TUNING_PARAMS         43
// NOTE: CMD range 44..49 parked, potentially for WiFi operations
#define CMD_SEND_BINARY_REQ           50
#define CMD_FACTORY_RESET             51
#define CMD_SEND_PATH_DISCOVERY_REQ   52
#define CMD_SET_FLOOD_SCOPE           54   // v8+
#define CMD_SEND_CONTROL_DATA         55   // v8+
#define CMD_GET_STATS                 56   // v8+, second byte is stats type
#define CMD_SEND_ANON_REQ             57
#define CMD_SET_AUTOADD_CONFIG        58
#define CMD_GET_AUTOADD_CONFIG        59
#define CMD_GET_ALLOWED_REPEAT_FREQ   60
#define CMD_SET_PATH_HASH_MODE        61  // v10+: payload [0, mode]; mode 0..2 (1/2/3-byte path hashes when sending)
#define CMD_SYNC_SINCE                62  // client sends T (4 bytes LE Unix sec); response: stream of 7/8/16/17 then 61
#define CMD_SEND_CHANNEL_DATA         62
#define CMD_SET_DEFAULT_FLOOD_SCOPE   63
#define CMD_GET_DEFAULT_FLOOD_SCOPE   64
#define CMD_SEND_RAW_PACKET           65
#define CMD_RUN_CLI_COMMAND           66  // v14+ (MeshCore 1.18)

// Stats sub-types for CMD_GET_STATS
#define STATS_TYPE_CORE               0
#define STATS_TYPE_RADIO              1
#define STATS_TYPE_PACKETS             2

#define RESP_CODE_OK                  0
#define RESP_CODE_ERR                 1
#define RESP_CODE_CONTACTS_START      2  // first reply to CMD_GET_CONTACTS
#define RESP_CODE_CONTACT             3  // multiple of these (after CMD_GET_CONTACTS)
#define RESP_CODE_END_OF_CONTACTS     4  // last reply to CMD_GET_CONTACTS
#define RESP_CODE_SELF_INFO           5  // reply to CMD_APP_START
#define RESP_CODE_SENT                6  // reply to CMD_SEND_TXT_MSG
#define RESP_CODE_CONTACT_MSG_RECV    7  // a reply to CMD_SYNC_NEXT_MESSAGE (ver < 3)
#define RESP_CODE_CHANNEL_MSG_RECV    8  // a reply to CMD_SYNC_NEXT_MESSAGE (ver < 3)
#define RESP_CODE_CURR_TIME           9  // a reply to CMD_GET_DEVICE_TIME
#define RESP_CODE_NO_MORE_MESSAGES    10 // a reply to CMD_SYNC_NEXT_MESSAGE
#define RESP_CODE_EXPORT_CONTACT      11
#define RESP_CODE_BATT_AND_STORAGE    12 // a reply to a CMD_GET_BATT_AND_STORAGE
#define RESP_CODE_DEVICE_INFO         13 // a reply to CMD_DEVICE_QUERY
#define RESP_CODE_PRIVATE_KEY         14 // a reply to CMD_EXPORT_PRIVATE_KEY
#define RESP_CODE_DISABLED            15
#define RESP_CODE_CONTACT_MSG_RECV_V3 16 // a reply to CMD_SYNC_NEXT_MESSAGE (ver >= 3)
#define RESP_CODE_CHANNEL_MSG_RECV_V3 17 // a reply to CMD_SYNC_NEXT_MESSAGE (ver >= 3)
#define RESP_CODE_CHANNEL_INFO        18 // a reply to CMD_GET_CHANNEL
#define RESP_CODE_SIGN_START          19
#define RESP_CODE_SIGNATURE           20
#define RESP_CODE_CUSTOM_VARS         21
#define RESP_CODE_ADVERT_PATH         22
#define RESP_CODE_TUNING_PARAMS       23
#define RESP_CODE_STATS               24   // v8+, second byte is stats type
#define RESP_CODE_AUTOADD_CONFIG      25
#define RESP_ALLOWED_REPEAT_FREQ      26
#define RESP_CODE_CHANNEL_DATA_RECV   27
#define RESP_CODE_DEFAULT_FLOOD_SCOPE 28
#define RESP_CODE_CLI_REPLY           29  // v14+, a reply to CMD_RUN_CLI_COMMAND

#define MAX_CHANNEL_DATA_LENGTH       (MAX_FRAME_SIZE - 9)
#define RESP_CODE_SYNC_SINCE_DONE     61  // sent once after SyncSince delta stream; client sets last-sync to now

#define SEND_TIMEOUT_BASE_MILLIS        500
#define FLOOD_SEND_TIMEOUT_FACTOR       16.0f
#define DIRECT_SEND_PERHOP_FACTOR       6.0f
#define DIRECT_SEND_PERHOP_EXTRA_MILLIS 250
#define LAZY_CONTACTS_WRITE_DELAY       5000
// Companion sync-history persistence pacing (see serviceSyncHistory). The log append
// is a ~180 B write per message, so it lands quickly — the coalesce is the hard-cut
// loss window. Cursor rewrites (tmp + swap of a ~300 B file) happen on every synced
// or live-pushed message while an app is connected, so they coalesce longer; a stale
// cursor only costs the app a few re-delivered (already-seen) messages, never loss.
#define SYNC_HIST_LOG_COALESCE_MS       3000
#define SYNC_HIST_LOG_MAX_LATENCY_MS    10000
#define SYNC_HIST_CUR_COALESCE_MS       5000
#define SYNC_HIST_CUR_MAX_LATENCY_MS    30000
#define SYNC_HIST_RETRY_MS              30000   // storage unavailable / write failed
#define SYNC_HIST_LOG_FILE              "/synchist"
#define SYNC_HIST_LOG_TMP               "/synchist.tmp"
#define SYNC_HIST_CUR_FILE              "/synccur"
#define SYNC_HIST_CUR_TMP               "/synccur.tmp"
// On card-less (internal-flash) devices, coalesce advert-refresh contacts saves to
// at most once per this window — a full rewrite can trigger a multi-second SPIFFS GC
// that freezes the loop, and re-adverts (last-heard/path refreshes) otherwise churn
// it constantly. A change in the contact SET still saves promptly (see MyMesh::loop).
#define CONTACTS_REFRESH_SAVE_INTERVAL  300000
// Minimum gap between contacts saves that were triggered by an ADD/REMOVE (count change).
// Coalesces a burst of newly-heard nodes into one atomic rewrite instead of one per node.
#define CONTACTS_ADD_SAVE_MIN_INTERVAL   30000
// Our self-chosen room-session keep-alive interval (secs). Room servers zero the
// legacy suggested-interval field in LOGIN_OK, so the client picks. 128 is the
// value upstream itself recommended while the field was live (CLIENT_KEEP_ALIVE_SECS
// 128, disabled 2025-06 rather than tuned) — matching it stays friendly to the
// server's TODO'd "throttle keep-alives, evict fast pingers" heuristic. The core
// expires the connection at 2.5x (320 s) without an ACK; every received room push
// also counts as activity (markConnectionActive), so a busy room barely pings at
// all. One 9-byte direct REQ + 5-byte ACK per interval — negligible airtime.
#define ROOM_KEEPALIVE_SECS             128

#define PUBLIC_GROUP_PSK                "izOH6cXN6mrJ5e26oRXNcg=="

// these are _pushed_ to client app at any time
#define PUSH_CODE_ADVERT                0x80
#define PUSH_CODE_PATH_UPDATED          0x81
#define PUSH_CODE_SEND_CONFIRMED        0x82
#define PUSH_CODE_MSG_WAITING           0x83
#define PUSH_CODE_RAW_DATA              0x84
#define PUSH_CODE_LOGIN_SUCCESS         0x85
#define PUSH_CODE_LOGIN_FAIL            0x86
#define PUSH_CODE_STATUS_RESPONSE       0x87
#define PUSH_CODE_LOG_RX_DATA           0x88
#define PUSH_CODE_TRACE_DATA            0x89
#define PUSH_CODE_NEW_ADVERT            0x8A
#define PUSH_CODE_TELEMETRY_RESPONSE    0x8B
#define PUSH_CODE_BINARY_RESPONSE       0x8C
#define PUSH_CODE_PATH_DISCOVERY_RESPONSE 0x8D
#define PUSH_CODE_CONTROL_DATA          0x8E   // v8+
#define PUSH_CODE_CONTACT_DELETED       0x8F // used to notify client app of deleted contact when overwriting oldest
#define PUSH_CODE_CONTACTS_FULL         0x90 // used to notify client app that contacts storage is full

#define ERR_CODE_UNSUPPORTED_CMD        1
#define ERR_CODE_NOT_FOUND              2
#define ERR_CODE_TABLE_FULL             3
#define ERR_CODE_BAD_STATE              4
#define ERR_CODE_FILE_IO_ERROR          5
#define ERR_CODE_ILLEGAL_ARG            6

#define MAX_SIGN_DATA_LEN               (8 * 1024) // 8K

#ifndef COMPANION_SYNC_DEBUG
#define COMPANION_SYNC_DEBUG 0
#endif

#if COMPANION_SYNC_DEBUG
#define SYNC_DEBUG_PRINTLN(F, ...) Serial.printf("SYNCDBG: " F "\n", ##__VA_ARGS__)
struct SyncDebugCounters {
  uint32_t req;
  uint32_t had_frame;
  uint32_t no_more;
  uint32_t write_ok;
  uint32_t write_fail;
  uint32_t retries;
};
static SyncDebugCounters g_sync_dbg = {0, 0, 0, 0, 0, 0};
#else
#define SYNC_DEBUG_PRINTLN(...) do {} while (0)
#endif

// Auto-add config bitmask
// Bit 0: If set, overwrite oldest non-favourite contact when contacts file is full
// Bits 1-4: these indicate which contact types to auto-add when manual_contact_mode = 0x01
#define AUTO_ADD_OVERWRITE_OLDEST (1 << 0)  // 0x01 - overwrite oldest non-favourite when full
#define AUTO_ADD_CHAT             (1 << 1)  // 0x02 - auto-add Chat (Companion) (ADV_TYPE_CHAT)
#define AUTO_ADD_REPEATER         (1 << 2)  // 0x04 - auto-add Repeater (ADV_TYPE_REPEATER)
#define AUTO_ADD_ROOM_SERVER      (1 << 3)  // 0x08 - auto-add Room Server (ADV_TYPE_ROOM)
#define AUTO_ADD_SENSOR           (1 << 4)  // 0x10 - auto-add Sensor (ADV_TYPE_SENSOR)

#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
#define MESHCOMOD_WIFI_SCAN_MAX 12
static char s_meshcomod_scan_ssids[MESHCOMOD_WIFI_SCAN_MAX][WIFI_CONFIG_SSID_MAX];
static int s_meshcomod_scan_count = 0;

// Watchdog-safe Wi-Fi scan. Starts an ASYNC scan and polls to completion with
// vTaskDelay yields + a hard time cap, so the calling task never blocks long
// enough to starve an idle task / the 5 s task watchdog. Replaces the old
// pattern of two back-to-back *synchronous* scans (~8 s total) with a
// WiFi.disconnect() wedged between them — which, with no AP present (Wi-Fi on
// but no SSID connected), always ran BOTH passes and tripped the task watchdog
// -> panic reboot. Returns the AP count (0 on none/failure/timeout); read
// results with WiFi.SSID(i).
static int wifiScanWatchdogSafe(uint32_t cap_ms) {
  WiFi.scanDelete();
  if (WiFi.scanNetworks(/*async=*/true, /*show_hidden=*/true, /*passive=*/false,
                        /*max_ms_per_chan=*/300, /*channel=*/0) == WIFI_SCAN_FAILED) {
    return 0;
  }
  const uint32_t deadline = millis() + cap_ms;
  for (;;) {
    const int16_t st = WiFi.scanComplete();   // >=0 = AP count, -1 running, -2 failed
    if (st >= 0)                return st;
    if (st == WIFI_SCAN_FAILED) return 0;
    if ((int32_t)(millis() - deadline) > 0) { WiFi.scanDelete(); return 0; }
    vTaskDelay(pdMS_TO_TICKS(50));            // yield -> IDLE runs -> feeds the task watchdog
  }
}
#endif
#endif
static const char* kMeshcomodHelpMsg =
  "help / ?            this command list\n"
  "status              device status\n"
  "ver                 firmware version\n"
  "clock               RTC time (UTC)\n"
  "get                 show radio params\n"
  "advert              send a flood advert\n"
  "advert.zerohop      send a 0-hop advert\n"
  "set name <v>        set node name\n"
  "set freq <MHz>      set frequency\n"
  "set bw <kHz>        set bandwidth\n"
  "set sf <7-12>       set spreading factor\n"
  "set cr <5-8>        set coding rate\n"
  "set tx <dBm>        set TX power\n"
  "wifi status|on|off|scan\n"
  "wifi use <n> | set ssid <v> | set pwd <v> | apply | clear\n"
  "mqtt status\n"
  "tcp status|on|off\n"
  "ble status|on|off\n"
  "ota status|start|netdiag | ota url <https://...bin>\n"
  "reboot              restart the device\n"
  "bootloader / dfu    reboot to download mode";

#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
static const char* mqttResultText(int result) {
  switch (result) {
    case -4: return "connection timeout";
    case -3: return "connection lost";
    case -2: return "TCP connect failed";
    case -1: return "disconnected";
    case  0: return "connected";
    case  1: return "bad protocol";
    case  2: return "rejected client ID";
    case  3: return "broker unavailable";
    case  4: return "bad credentials";
    case  5: return "unauthorized";
    default: return "unknown";
  }
}

static void mqttFormatAge(char* out, size_t cap, uint32_t timestamp, uint32_t now) {
  if (!timestamp) { snprintf(out, cap, "never"); return; }
  const uint32_t seconds = (uint32_t)(now - timestamp) / 1000u;
  if (seconds < 60u) snprintf(out, cap, "%lus ago", (unsigned long)seconds);
  else if (seconds < 3600u) snprintf(out, cap, "%lum %lus ago",
                                    (unsigned long)(seconds / 60u),
                                    (unsigned long)(seconds % 60u));
  else snprintf(out, cap, "%luh %lum ago", (unsigned long)(seconds / 3600u),
                (unsigned long)((seconds / 60u) % 60u));
}

static void mqttFormatStatus(char* out, size_t cap) {
  MqttBridgeStatus status;
  mqtt_bridge.getStatus(status);
  if (!status.available) {
    snprintf(out, cap, "mqtt: unavailable on this build");
    return;
  }
  if (status.phase == MqttBridgePhase::Disabled) {
    snprintf(out, cap, "mqtt: disabled");
    return;
  }
  if (status.phase == MqttBridgePhase::Misconfigured) {
    snprintf(out, cap, "mqtt: misconfigured (broker host is empty)");
    return;
  }

  const uint32_t now = millis();
  char state[64];
  char timing[96] = {};
  switch (status.phase) {
    case MqttBridgePhase::WaitingForWifi:
      snprintf(state, sizeof(state), "mqtt: waiting for Wi-Fi");
      break;
    case MqttBridgePhase::Connecting: {
      char age[32];
      mqttFormatAge(age, sizeof(age), status.lastAttemptMs, now);
      snprintf(state, sizeof(state), "mqtt: connecting");
      snprintf(timing, sizeof(timing), "attempt: %s", age);
      break;
    }
    case MqttBridgePhase::Connected: {
      char age[32];
      mqttFormatAge(age, sizeof(age), status.lastConnectedMs, now);
      snprintf(state, sizeof(state), "mqtt: connected");
      snprintf(timing, sizeof(timing), "connected: %s", age);
      break;
    }
    case MqttBridgePhase::RetryWait: {
      const int32_t remaining = (int32_t)(status.retryAtMs - now);
      const uint32_t seconds = remaining > 0 ? ((uint32_t)remaining + 999u) / 1000u : 0u;
      snprintf(state, sizeof(state), "mqtt: retrying (%lus)", (unsigned long)seconds);
      if (status.lastResultMs) {
        char age[32];
        mqttFormatAge(age, sizeof(age), status.lastResultMs, now);
        snprintf(timing, sizeof(timing), "last error: %d (%s), %s",
                 (int)status.lastResult, mqttResultText(status.lastResult), age);
      }
      break;
    }
    default:
      snprintf(state, sizeof(state), "mqtt: unavailable on this build");
      break;
  }
  snprintf(out, cap, "%s\nbroker: %s:%u\npublish: channels=%s dm=%s encrypted=%s%s%s",
           state, status.host, (unsigned)status.port,
           status.publishChannel ? "on" : "off", status.publishDm ? "on" : "off",
           status.encrypted ? "yes" : "no", timing[0] ? "\n" : "", timing);
}
#endif

#define MESHCOMOD_CMD_CACHE_SIZE 6
struct MeshcomodCmdCacheEntry {
  uint32_t ts;
  uint32_t seen_ms;
  char text[128];
};
// PSRAM-first (internal fallback), zero-initialized (0.8 KB off internal .bss).
static void* msPsAlloc(size_t n) {
  void* p = heap_caps_malloc(n, MALLOC_CAP_SPIRAM);
  if (!p) p = heap_caps_malloc(n, MALLOC_CAP_8BIT);
  if (p) memset(p, 0, n);
  return p;
}
static MeshcomodCmdCacheEntry* s_meshcomod_cmd_cache =
    (MeshcomodCmdCacheEntry*)msPsAlloc(sizeof(MeshcomodCmdCacheEntry) * MESHCOMOD_CMD_CACHE_SIZE);
static int s_meshcomod_cmd_cache_next = 0;
static uint32_t s_meshcomod_last_reply_ts = 0;
static uint32_t s_last_cmd_txt_ts = 0;
static uint8_t s_last_cmd_txt_pub6[6] = {0};
static uint32_t s_last_cmd_txt_body_crc = 0;
static uint32_t s_last_cmd_txt_ack = 0;
static uint32_t s_last_cmd_txt_est_timeout = 0;
static uint32_t s_last_cmd_txt_seen_ms = 0;
static uint8_t s_last_cmd_txt_attempt = 0;
static bool s_last_cmd_txt_flood = false;   // how that frame went out, echoed to a duplicate

enum MeshcomodPendingAction {
  MESHCOMOD_PENDING_NONE = 0,
  MESHCOMOD_PENDING_TCP_OFF = 1,
  MESHCOMOD_PENDING_BLE_OFF = 2,
};
static MeshcomodPendingAction s_meshcomod_pending_action = MESHCOMOD_PENDING_NONE;
static uint32_t s_meshcomod_pending_until_ms = 0;


static char* trimWsInPlace(char* s) {
  if (!s) return s;
  while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
  int n = (int)strlen(s);
  while (n > 0) {
    char c = s[n - 1];
    if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
      s[n - 1] = '\0';
      n--;
    } else {
      break;
    }
  }
  return s;
}

static char* unquoteInPlace(char* s) {
  s = trimWsInPlace(s);
  if (!s) return s;
  int n = (int)strlen(s);
  if (n >= 2) {
    char q = s[0];
    if ((q == '"' || q == '\'') && s[n - 1] == q) {
      s[n - 1] = '\0';
      s++;
    }
  }
  return s;
}

static bool isMeshcomodDuplicate(uint32_t msg_ts, const char* text) {
  if (!text || !*text) return false;
  uint32_t now_ms = millis();
  for (int i = 0; i < MESHCOMOD_CMD_CACHE_SIZE; i++) {
    const MeshcomodCmdCacheEntry& e = s_meshcomod_cmd_cache[i];
    if (e.ts == 0 || e.text[0] == '\0') continue;
    // Primary dedupe key: app message timestamp + same text
    if (e.ts == msg_ts && strcmp(e.text, text) == 0) return true;
    // Secondary dedupe: same text repeated very quickly with a new timestamp
    if (strcmp(e.text, text) == 0 && (now_ms - e.seen_ms) < 1800UL) return true;
  }
  return false;
}

static void rememberMeshcomodCommand(uint32_t msg_ts, const char* text) {
  MeshcomodCmdCacheEntry& e = s_meshcomod_cmd_cache[s_meshcomod_cmd_cache_next];
  e.ts = msg_ts;
  e.seen_ms = millis();
  if (text)
    StrHelper::strzcpy(e.text, text, sizeof(e.text));
  else
    e.text[0] = '\0';
  s_meshcomod_cmd_cache_next = (s_meshcomod_cmd_cache_next + 1) % MESHCOMOD_CMD_CACHE_SIZE;
}

void MyMesh::writeOKFrame() {
  uint8_t buf[1];
  buf[0] = RESP_CODE_OK;
  _serial->writeFrame(buf, 1);
}
void MyMesh::writeErrFrame(uint8_t err_code) {
  uint8_t buf[2];
  buf[0] = RESP_CODE_ERR;
  buf[1] = err_code;
  _serial->writeFrame(buf, 2);
}

void MyMesh::writeDisabledFrame() {
  uint8_t buf[1];
  buf[0] = RESP_CODE_DISABLED;
  _serial->writeFrame(buf, 1);
}

size_t MyMesh::writeContactRespFrame(uint8_t code, const ContactInfo &contact, bool to_all) {
  int i = 0;
  out_frame[i++] = code;
  memcpy(&out_frame[i], contact.id.pub_key, PUB_KEY_SIZE);
  i += PUB_KEY_SIZE;
  out_frame[i++] = contact.type;
  out_frame[i++] = contact.flags;
  out_frame[i++] = contact.out_path_len;
  memcpy(&out_frame[i], contact.out_path, MAX_PATH_SIZE);
  i += MAX_PATH_SIZE;
  StrHelper::strzcpy((char *)&out_frame[i], contact.name, 32);
  i += 32;
  memcpy(&out_frame[i], &contact.last_advert_timestamp, 4);
  i += 4;
  memcpy(&out_frame[i], &contact.gps_lat, 4);
  i += 4;
  memcpy(&out_frame[i], &contact.gps_lon, 4);
  i += 4;
  memcpy(&out_frame[i], &contact.lastmod, 4);
  i += 4;
  if (to_all)
    return _serial->writeFrameToAll(out_frame, i);
  return _serial->writeFrame(out_frame, i);
}

const uint8_t MyMesh::MESHCOMOD_PUB_KEY_PREFIX[6] = { 0x4D, 0x45, 0x53, 0x48, 0x43, 0x4D }; // "MESHCM"

void MyMesh::getMeshcomodContact(ContactInfo& dest) {
  memset(&dest, 0, sizeof(dest));
  memcpy(dest.id.pub_key, MESHCOMOD_PUB_KEY_PREFIX, 6);
  StrHelper::strncpy(dest.name, MESHCOMOD_NAME, sizeof(dest.name) - 1);
  dest.type = ADV_TYPE_CHAT;
  dest.flags = 0;
  dest.out_path_len = -1;
  dest.last_advert_timestamp = 0;
  dest.lastmod = 0;
}

bool MyMesh::isMeshcomodRecipient(const uint8_t* pub_key_prefix_6) const {
  return pub_key_prefix_6 && memcmp(pub_key_prefix_6, MESHCOMOD_PUB_KEY_PREFIX, 6) == 0;
}

// On-device terminal sink: when the Terminal UI is open it registers a callback
// here so command replies (and async ones like "wifi scan") also land in the
// terminal log, not just the companion serial frames.
static void (*s_terminal_sink)(const char*) = nullptr;
void MyMesh::setTerminalSink(void (*cb)(const char*)) { s_terminal_sink = cb; }
void MyMesh::runLocalCli(const char* cmd) {
  if (cmd && *cmd) handleMeshcomodCommand(cmd, (int)strlen(cmd));
}

void MyMesh::pushMeshcomodReply(const char* text, bool immediate_current) {
  if (!text) return;
  if (s_terminal_sink) s_terminal_sink(text);
  int total_len = (int)strlen(text);
  if (total_len <= 0) return;

  // Header bytes before message text:
  // code(1), snr/reserved(3), sender_prefix(6), path_len(1), txt_type(1), timestamp(4) = 16
  const int header_len = 16;
  const int max_text_per_frame = MAX_FRAME_SIZE - header_len;
  if (max_text_per_frame <= 0) return;

  int pos = 0;
  while (pos < total_len) {
    int remaining = total_len - pos;
    int take = remaining < max_text_per_frame ? remaining : max_text_per_frame;

    // Prefer splitting on newline so command/help lines stay intact.
    if (remaining > max_text_per_frame) {
      int split = -1;
      for (int k = take - 1; k >= 0; k--) {
        char c = text[pos + k];
        if (c == '\n') {
          split = k + 1;
          break;
        }
      }
      // Always split at previous newline when available.
      // If no newline exists in this window, this is a single very long line and we must hard-split.
      if (split > 0) take = split;
    }

    int j = 0;
    out_frame[j++] = RESP_CODE_CONTACT_MSG_RECV_V3;
    out_frame[j++] = 0;
    out_frame[j++] = 0;
    out_frame[j++] = 0;
    memcpy(&out_frame[j], MESHCOMOD_PUB_KEY_PREFIX, 6);
    j += 6;
    out_frame[j++] = 0xFF;
    out_frame[j++] = TXT_TYPE_PLAIN;
    uint32_t ts = getRTCClock()->getCurrentTimeUnique();
    // Some clients coalesce messages by sender+timestamp; enforce strictly monotonic ts.
    ts = core_clock_ratchets::nextSendTs(ts, s_meshcomod_last_reply_ts);
    memcpy(&out_frame[j], &ts, 4);
    j += 4;

    memcpy(&out_frame[j], &text[pos], take);
    j += take;

    if (immediate_current && _serial->isConnected()) {
      // Immediate emit to current client connection (no waiting for sync polling).
      _serial->writeFrame(out_frame, j);
    }
    addToHistoryRing(out_frame, j);
    if (_serial->isConnected()) {
      uint8_t tickle[1] = { PUSH_CODE_MSG_WAITING };
      _serial->writeFrameToAll(tickle, 1);
    }
    pos += take;
  }
}

bool MyMesh::handleMeshcomodCommand(const char* text, int text_len) {
  if (!text || text_len <= 0) {
    pushMeshcomodReply(kMeshcomodHelpMsg);
    return true;
  }
  char buf[128];
  if ((size_t)text_len >= sizeof(buf)) text_len = (int)sizeof(buf) - 1;
  memcpy(buf, text, (size_t)text_len);
  buf[text_len] = '\0';

  const char* p = buf;
  while (*p == ' ' || *p == '\t') p++;

  // Safety confirmation flow for disruptive transport-off commands.
  if (s_meshcomod_pending_action != MESHCOMOD_PENDING_NONE) {
    uint32_t now_ms = millis();
    if ((int32_t)(s_meshcomod_pending_until_ms - now_ms) < 0) {
      s_meshcomod_pending_action = MESHCOMOD_PENDING_NONE;
      s_meshcomod_pending_until_ms = 0;
      pushMeshcomodReply("pending confirmation expired");
    } else if (strncasecmp(p, "ok", 2) == 0 && (p[2] == '\0' || p[2] == ' ' || p[2] == '\t')) {
      if (s_meshcomod_pending_action == MESHCOMOD_PENDING_TCP_OFF) {
        _serial->disableTcp();
        pushMeshcomodReply("OK tcp=off");
      } else if (s_meshcomod_pending_action == MESHCOMOD_PENDING_BLE_OFF) {
        _serial->disableBle();
        pushMeshcomodReply("OK ble=off");
      }
      s_meshcomod_pending_action = MESHCOMOD_PENDING_NONE;
      s_meshcomod_pending_until_ms = 0;
      return true;
    } else if (strncasecmp(p, "cancel", 6) == 0 && (p[6] == '\0' || p[6] == ' ' || p[6] == '\t')) {
      s_meshcomod_pending_action = MESHCOMOD_PENDING_NONE;
      s_meshcomod_pending_until_ms = 0;
      pushMeshcomodReply("cancelled");
      return true;
    } else {
      // Any other command while a confirmation is pending: block it so the
      // new command cannot silently overwrite the pending action.
      pushMeshcomodReply("pending confirmation — reply 'ok' to confirm or 'cancel' to abort");
      return true;
    }
  }

  if (strncasecmp(p, "help", 4) == 0 && (p[4] == '\0' || p[4] == ' ' || p[4] == '\t')) {
    pushMeshcomodReply(kMeshcomodHelpMsg);
    return true;
  }

  // ---- Native MeshCore CLI commands (on-device terminal) ----
  auto isCmd = [](const char* s, const char* name) -> bool {
    size_t n = strlen(name);
    return strncasecmp(s, name, n) == 0 && (s[n] == '\0' || s[n] == ' ' || s[n] == '\t');
  };

  if (isCmd(p, "ver") || isCmd(p, "version")) {
    char r[96];
    snprintf(r, sizeof r, "Meshcomod %s\nbuild %s  (code %d)",
             FIRMWARE_VERSION, FIRMWARE_BUILD_DATE, FIRMWARE_VER_CODE);
    pushMeshcomodReply(r);
    return true;
  }
  if (isCmd(p, "clock") || isCmd(p, "time")) {
    char r[192];
    int n = 0;
#if defined(ESP32)
    if (!rtc_clock.timeIsCurrent()) {
      n = snprintf(r, sizeof r, "clock: unavailable\nuptime: %lus\nbuild: %s",
                   (unsigned long)(millis() / 1000u), FIRMWARE_BUILD_DATE);
    } else
#endif
    {
      time_t tt = (time_t)getRTCClock()->getCurrentTime();
      struct tm tmv; gmtime_r(&tt, &tmv);
      n = snprintf(r, sizeof r, "clock: %04d-%02d-%02d %02d:%02d:%02d UTC",
                   tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday,
                   tmv.tm_hour, tmv.tm_min, tmv.tm_sec);
    }
#if defined(ESP32)
    // Where that value came from, and whether the board's RTC chip vouches for
    // itself (#383). A frozen clock and a live one print the same digits, so the
    // digits alone were never a diagnosis.
    n += snprintf(r + n, sizeof r - n, "\nsource: %s", rtc_clock.sourceName());
#if defined(TLORA_PAGER) || defined(HAS_THINKNODE_M9) || defined(LILYGO_TDECK)
    snprintf(r + n, sizeof r - n, "\nrtc: %s %s%s", hw_rtc.chipName(),
             HardwareRtcClock::statusName(hw_rtc.status()),
             hw_rtc.writeConfirmed() ? " (write verified)" : "");
#endif
#endif
    pushMeshcomodReply(r);
    return true;
  }
  if (isCmd(p, "advert.zerohop")) {
    pushMeshcomodReply(sendAdvert(false) ? "advert sent (zero-hop)" : "advert failed");
    return true;
  }
  if (isCmd(p, "advert")) {
    pushMeshcomodReply(sendAdvert(true) ? "advert sent (flood)" : "advert failed");
    return true;
  }
  if (isCmd(p, "reboot")) {
    pushMeshcomodReply("rebooting...");
    delay(150);
    persistProtocolClockBeforeReset(getRTCClock());
    board.reboot();
    return true;   // not reached
  }
  if (isCmd(p, "bootloader") || isCmd(p, "dfu")) {
#ifdef ESP32
    // Force the ROM into serial/USB download mode on the next reset, so the
    // board can be flashed without the (flaky) trackball+reset combo. The
    // FORCE_DOWNLOAD_BOOT bit lives in the RTC domain and survives the restart.
    pushMeshcomodReply("rebooting into download mode (screen goes dark)...");
    delay(200);
#ifdef PIN_TFT_LEDA_CTL
    if (PIN_TFT_LEDA_CTL >= 0) {        // blank the backlight = clear "in download mode" signal
      pinMode(PIN_TFT_LEDA_CTL, OUTPUT);
      digitalWrite(PIN_TFT_LEDA_CTL, LOW);
    }
#endif
    // Read-modify-write ONLY the force-download bit. A full REG_WRITE zeroes the
    // rest of RTC_CNTL_OPTION1 and wedges the RTC so esp_restart() hangs instead
    // of resetting (that was the earlier "freeze"). board.reboot() == esp_restart,
    // the proven reset path on this board; the RTC bit survives it.
#if !defined(HAS_TANMATSU) && !defined(HAS_TDISPLAY_P4) && !defined(HAS_CROWPANEL_P4_101)
    uint32_t opt1 = REG_READ(RTC_CNTL_OPTION1_REG);
    REG_WRITE(RTC_CNTL_OPTION1_REG, opt1 | RTC_CNTL_FORCE_DOWNLOAD_BOOT);
#endif
    persistProtocolClockBeforeReset(getRTCClock());
    board.reboot();   // Tanmatsu/P4: plain reboot (the launcher manages flashing)
#else
    pushMeshcomodReply("bootloader: ESP32-only");
#endif
    return true;   // not reached on ESP32
  }
  if (isCmd(p, "get")) {
    NodePrefs* pr = getNodePrefs();
    char r[256];
    snprintf(r, sizeof r,
             "name: %s\nfreq: %.3f MHz\nbw: %.1f kHz\nsf: %u\ncr: %u\ntx: %d dBm\nlat: %.5f\nlon: %.5f",
             pr->node_name, pr->freq, pr->bw, (unsigned)pr->sf, (unsigned)pr->cr,
             (int)pr->tx_power_dbm, sensors.node_lat, sensors.node_lon);
    pushMeshcomodReply(r);
    return true;
  }
  if (isCmd(p, "set")) {
    const char* q = p + 3;
    while (*q == ' ' || *q == '\t') q++;
    char param[16]; int pi = 0;
    while (*q && *q != ' ' && *q != '\t' && pi < (int)sizeof(param) - 1) param[pi++] = *q++;
    param[pi] = '\0';
    while (*q == ' ' || *q == '\t') q++;   // q -> value
    NodePrefs* pr = getNodePrefs();
    bool ok = true;
    if      (strcasecmp(param, "name") == 0) { StrHelper::strncpy(pr->node_name, q, sizeof(pr->node_name) - 1); }
    else if (strcasecmp(param, "freq") == 0) { pr->freq = (float)atof(q); }
    else if (strcasecmp(param, "bw")   == 0) { pr->bw   = (float)atof(q); }
    else if (strcasecmp(param, "sf")   == 0) { pr->sf   = (uint8_t)atoi(q); }
    else if (strcasecmp(param, "cr")   == 0) { pr->cr   = (uint8_t)atoi(q); }
    else if (strcasecmp(param, "tx")   == 0) { pr->tx_power_dbm = (int8_t)atoi(q); }
    else ok = false;
    if (ok) { savePrefs(); pushMeshcomodReply("ok (radio changes apply after reboot)"); }
    else    { pushMeshcomodReply("set <name|freq|bw|sf|cr|tx> <value>"); }
    return true;
  }

  if (strncasecmp(p, "status", 6) == 0 && (p[6] == '\0' || p[6] == ' ' || p[6] == '\t')) {
    const char* tcp = _serial->isTcpEnabled() ? "on" : "off";
    char ble[32];
    if (_serial->hasBleCapability()) {
      if (_serial->isBleEnabled()) {
        char peer[24];
        if (_serial->getBlePeerAddress(peer, sizeof(peer)))
          snprintf(ble, sizeof(ble), "on (%s)", peer);
        else
          snprintf(ble, sizeof(ble), "on");
#if defined(TLORA_PAGER)
      } else if (wifiConfigGetBleEnabled()) {
        snprintf(ble, sizeof(ble), "pending");
#endif
      } else {
        snprintf(ble, sizeof(ble), "off");
      }
    } else {
      snprintf(ble, sizeof(ble), "n/a");
    }
    char ws_line[24];
    if (_serial->isWsStarted())
      snprintf(ws_line, sizeof(ws_line), "ws: %u", (unsigned)_serial->getWsPort());
    else
      snprintf(ws_line, sizeof(ws_line), "ws: off");
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
    char wifi[120];
    if (WiFi.status() == WL_CONNECTED) {
      IPAddress ip = WiFi.localIP();
      String ssid = WiFi.SSID();
      snprintf(wifi, sizeof(wifi), "wifi: connected\nssid: %s\nip: %d.%d.%d.%d",
               ssid.length() ? ssid.c_str() : "(unknown)", ip[0], ip[1], ip[2], ip[3]);
    } else {
      snprintf(wifi, sizeof(wifi), "wifi: disconnected");
    }
    char status[280];
    snprintf(status, sizeof(status), "companion status:\nusb: on\nble: %s\ntcp: %s\n%s\n%s", ble, tcp, ws_line, wifi);
    pushMeshcomodReply(status);
    return true;
#endif
#endif
    char status_basic[180];
    snprintf(status_basic, sizeof(status_basic), "companion status:\nusb: on\nble: %s\ntcp: %s\n%s", ble, tcp, ws_line);
    pushMeshcomodReply(status_basic);
    return true;
  }

  if (isCmd(p, "mqtt")) {
    const char* q = p + 4;
    while (*q == ' ' || *q == '\t') q++;
    if (isCmd(q, "status")) {
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
      char reply[320];
      mqttFormatStatus(reply, sizeof(reply));
      pushMeshcomodReply(reply);
#else
      pushMeshcomodReply("mqtt: unavailable on this build");
#endif
      return true;
    }
    pushMeshcomodReply("usage:\n- mqtt status");
    return true;
  }

  if (strncasecmp(p, "tcp", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
    p += 3;
    while (*p == ' ' || *p == '\t') p++;
    if (strncasecmp(p, "on", 2) == 0 && (p[2] == '\0' || p[2] == ' ' || p[2] == '\t')) {
      _serial->enableTcp();
      pushMeshcomodReply("OK\ntcp: on");
      return true;
    }
    if (strncasecmp(p, "off", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
      s_meshcomod_pending_action = MESHCOMOD_PENDING_TCP_OFF;
      s_meshcomod_pending_until_ms = millis() + 30000UL;
      pushMeshcomodReply("warning: turning TCP off may remove wireless access to this companion.");
      pushMeshcomodReply("if BLE is also off, you will need physical USB access.");
      pushMeshcomodReply("reply 'ok' within 30s to confirm, or 'cancel'.");
      return true;
    }
    if (strncasecmp(p, "status", 6) == 0 && (p[6] == '\0' || p[6] == ' ' || p[6] == '\t')) {
      pushMeshcomodReply(_serial->isTcpEnabled() ? "tcp: on" : "tcp: off");
      return true;
    }
    pushMeshcomodReply("usage:\n- tcp on\n- tcp off\n- tcp status");
    return true;
  }

  if (strncasecmp(p, "ble", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
    if (!_serial->hasBleCapability()) {
      pushMeshcomodReply("ble=n/a");
      return true;
    }
    p += 3;
    while (*p == ' ' || *p == '\t') p++;
    if (strncasecmp(p, "on", 2) == 0 && (p[2] == '\0' || p[2] == ' ' || p[2] == '\t')) {
#if defined(TLORA_PAGER)
      // Record the request before asking the transport. A cold start may be
      // intentionally refused while WPA owns the Pager coexistence handoff;
      // main.cpp observes this preference and restores BLE on success/timeout.
      wifiConfigSetBleEnabled(true);
#endif
      _serial->enableBle();
      if (_serial->isBleEnabled()) {
        pushMeshcomodReply("OK\nble: on");
#if defined(TLORA_PAGER)
      } else if (wifiConfigPagerWifiBlocksBle()) {
        pushMeshcomodReply("OK\nble: pending (Wi-Fi handoff)");
      } else if (wifiConfigGetBleEnabled()) {
        pushMeshcomodReply("ble: pending (retry from Settings)");
#endif
      } else {
        pushMeshcomodReply("error: Bluetooth could not start");
      }
      return true;
    }
    if (strncasecmp(p, "off", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
      s_meshcomod_pending_action = MESHCOMOD_PENDING_BLE_OFF;
      s_meshcomod_pending_until_ms = millis() + 30000UL;
      pushMeshcomodReply("warning: turning BLE off may remove wireless access to this companion.");
      pushMeshcomodReply("if TCP is also off, you will need physical USB access.");
      pushMeshcomodReply("reply 'ok' within 30s to confirm, or 'cancel'.");
      return true;
    }
    if (strncasecmp(p, "status", 6) == 0 && (p[6] == '\0' || p[6] == ' ' || p[6] == '\t')) {
      if (_serial->isBleEnabled()) {
        char peer[24];
        if (_serial->getBlePeerAddress(peer, sizeof(peer))) {
          char msg[56];
          snprintf(msg, sizeof(msg), "ble: on\npeer: %s", peer);
          pushMeshcomodReply(msg);
        } else {
          pushMeshcomodReply("ble: on");
        }
#if defined(TLORA_PAGER)
      } else if (wifiConfigGetBleEnabled()) {
        pushMeshcomodReply("ble: pending");
#endif
      } else {
        pushMeshcomodReply("ble: off");
      }
      return true;
    }
    pushMeshcomodReply("usage:\n- ble on\n- ble off\n- ble status");
    return true;
  }

  if (strncasecmp(p, "ota", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
    p += 3;
    while (*p == ' ' || *p == '\t') p++;
    if (strncasecmp(p, "start", 5) == 0 && (p[5] == '\0' || p[5] == ' ' || p[5] == '\t')) {
      char reply[160];
      if (board.startOTAUpdate(_prefs.node_name, reply)) {
        pushMeshcomodReply(reply);
      } else {
        pushMeshcomodReply("ERR: OTA not supported in this build");
      }
      return true;
    }
    if (strncasecmp(p, "netdiag", 7) == 0 && (p[7] == '\0' || p[7] == ' ' || p[7] == '\t')) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
      board.emitHttpOtaNetDiagnosticLines();
      pushMeshcomodReply("OK ota netdiag (see binary lines)");
#else
      pushMeshcomodReply("ERR: ota netdiag n/a");
#endif
#else
      pushMeshcomodReply("ERR: ota netdiag n/a");
#endif
      return true;
    }
    if (strncasecmp(p, "url", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
      p += 3;
      while (*p == ' ' || *p == '\t') p++;
      if (*p == '\0') {
        pushMeshcomodReply("ERR: missing URL");
        return true;
      }
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
      {
        char reply[160] = {0};
#ifdef MULTI_TRANSPORT_COMPANION
        {
          int rt = _serial ? _serial->getReplyTarget() : REPLY_TARGET_USB;
          if (rt == REPLY_TARGET_USB || rt == REPLY_TARGET_BLE) {
            meshcoreRepeaterTcpOtaEmitLine("OTA: rejected need Wi-Fi TCP/WS control session");
            pushMeshcomodReply(rt == REPLY_TARGET_BLE
                                   ? "ERR: HTTP OTA must be started from Wi-Fi TCP or WebSocket (not BLE)"
                                   : "ERR: HTTP OTA must be started from Wi-Fi TCP or WebSocket (not USB)");
            return true;
          }
          s_companion_ota_pinned_reply_target = rt;
          if (_serial) _serial->prepareForHttpOta();
          bool handled = board.startHttpOtaFromUrl(p, reply);
          if (_serial && (strncmp(reply, "ERR:", 4) == 0 || !handled)) _serial->restoreAfterHttpOta();
          if (!handled) {
            StrHelper::strncpy(reply, "ERR: OTA URL not supported", sizeof(reply));
          }
          if (_serial) _serial->setReplyTarget(rt);
          pushMeshcomodReply(reply);
          pushCompanionOtaProgressLine(reply);
          s_companion_ota_pinned_reply_target = -1;
        }
#elif defined(WIFI_SSID)
        {
          if (!_serial || !_serial->isHttpOtaWifiControlSession()) {
            meshcoreRepeaterTcpOtaEmitLine("OTA: rejected need active Wi-Fi companion TCP session");
            pushMeshcomodReply(WiFi.status() != WL_CONNECTED
                                   ? "ERR: WiFi not connected"
                                   : "ERR: HTTP OTA must be started from an active Wi-Fi companion connection");
            return true;
          }
          bool handled = board.startHttpOtaFromUrl(p, reply);
          if (!handled) {
            StrHelper::strncpy(reply, "ERR: OTA URL not supported", sizeof(reply));
          }
          pushMeshcomodReply(reply);
          pushCompanionOtaProgressLine(reply);
        }
#endif
      }
#else
      char reply[160];
      if (board.startHttpOtaFromUrl(p, reply)) {
        pushMeshcomodReply(reply);
      } else {
        pushMeshcomodReply("ERR: OTA URL not supported");
      }
#endif
#else
      char reply[160];
      if (board.startHttpOtaFromUrl(p, reply)) {
        pushMeshcomodReply(reply);
      } else {
        pushMeshcomodReply("ERR: OTA URL not supported");
      }
#endif
      return true;
    }
    if (strncasecmp(p, "status", 6) == 0 && (p[6] == '\0' || p[6] == ' ' || p[6] == '\t')) {
      char line[96];
      if (g_meshcore_http_ota_display_active) {
        if (g_meshcore_http_ota_display_pct == 0xFF) {
          snprintf(line, sizeof(line), "ota: active\n%s", g_meshcore_http_ota_display_line[0] ? g_meshcore_http_ota_display_line : "working");
        } else {
          snprintf(line, sizeof(line), "ota: %u%%\n%s", (unsigned)g_meshcore_http_ota_display_pct,
                   g_meshcore_http_ota_display_line[0] ? g_meshcore_http_ota_display_line : "working");
        }
      } else {
        snprintf(line, sizeof(line), "ota: idle");
      }
      pushMeshcomodReply(line);
      return true;
    }
    pushMeshcomodReply("usage:\n- ota start\n- ota url <https://...bin>\n- ota netdiag\n- ota status");
    return true;
  }

  if (strncasecmp(p, "wifi", 4) != 0 || (p[4] != '\0' && p[4] != ' ' && p[4] != '\t')) {
    pushMeshcomodReply(kMeshcomodHelpMsg);
    return true;
  }
  p += 4;
  while (*p == ' ' || *p == '\t') p++;

#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
  if (strncasecmp(p, "on", 2) == 0 && (p[2] == '\0' || p[2] == ' ' || p[2] == '\t')) {
    wifiConfigSetRadioEnabled(true);
    pushMeshcomodReply("OK wifi radio on");
    return true;
  }
  if (strncasecmp(p, "off", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
    wifiConfigSetRadioEnabled(false);
    pushMeshcomodReply("OK wifi radio off");
    return true;
  }
  if (strncasecmp(p, "set", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
    p += 3;
    while (*p == ' ' || *p == '\t') p++;
    if (strncasecmp(p, "ssid", 4) == 0 && (p[4] == '\0' || p[4] == ' ' || p[4] == '\t')) {
      p += 4;
      while (*p == ' ' || *p == '\t') p++;
      char* ssid = unquoteInPlace((char*)p);
      if (wifiConfigSetSsid(ssid)) {
        char ok[168];
        snprintf(ok, sizeof(ok),
                 "OK ssid=\"%s\"\nnext: wifi set pwd \"<password>\" (or \"\" for open)\nthen: wifi apply",
                 ssid);
        pushMeshcomodReply(ok);
      } else {
        pushMeshcomodReply("error: ssid too long or invalid");
      }
      return true;
    }
    if (strncasecmp(p, "pwd", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
      p += 3;
      while (*p == ' ' || *p == '\t') p++;
      char* pwd = unquoteInPlace((char*)p);
      if (wifiConfigSetPwd(pwd)) {
        pushMeshcomodReply("OK\npwd set\nnext: wifi apply");
      } else {
        pushMeshcomodReply("error: password too long");
      }
      return true;
    }
    pushMeshcomodReply("error: usage wifi set ssid|pwd \"<value>\"");
    return true;
  }
  if (strncasecmp(p, "scan", 4) == 0 && (p[4] == '\0' || p[4] == ' ' || p[4] == '\t')) {
    if (!wifiConfigGetRadioEnabled()) {
      pushMeshcomodReply("error: wifi radio off — send wifi on first");
      return true;
    }
    if (wifiScanIsActive()) {
      pushMeshcomodReply("wifi: scan already in progress");
      return true;
    }
    // Ensure STA is fully up before scan; disconnected STA needs a bit more settle time.
    wifi_mode_t mode = WiFi.getMode();
#if defined(TLORA_PAGER)
    // Never cold-initialize Wi-Fi from a command handler while NimBLE is
    // resident. The main loop performs the ordered live handoff; a subsequent
    // command can scan once that short transition has completed.
    if ((mode & WIFI_MODE_STA) == 0) {
      wifiConfigRequestApply();
      pushMeshcomodReply("wifi: starting; retry scan shortly");
      return true;
    }
    if (wifiConfigPagerWifiBlocksBle()) {
      pushMeshcomodReply("wifi: association in progress; retry scan shortly");
      return true;
    }
    delay(40);
#else
    if ((mode & WIFI_MODE_STA) == 0) {
      WiFi.mode(WIFI_STA);
      delay(180);
    } else {
      delay(40);
    }
#endif
    wifiScanSetActive(true);
    s_meshcomod_scan_count = 0;
    // Watchdog-safe: one bounded, yielding async pass (see wifiScanWatchdogSafe).
    // This handler runs on the main/loop task, so the old twin synchronous scans
    // (~8 s) could starve the task watchdog with no AP present and panic-reboot.
    int found = wifiScanWatchdogSafe(8000);
    if (found <= 0) {
      pushMeshcomodReply("scan: no networks (2.4GHz only)");
      WiFi.scanDelete();
      wifiScanSetActive(false);
      return true;
    }
    String scanMsg = "scan results:";
    for (int idx = 0; idx < found && s_meshcomod_scan_count < MESHCOMOD_WIFI_SCAN_MAX; idx++) {
      String ssid = WiFi.SSID(idx);
      if (ssid.length() <= 0) continue;
      bool dup = false;
      for (int k = 0; k < s_meshcomod_scan_count; k++) {
        if (strcmp(s_meshcomod_scan_ssids[k], ssid.c_str()) == 0) {
          dup = true;
          break;
        }
      }
      if (dup) continue;
      StrHelper::strzcpy(s_meshcomod_scan_ssids[s_meshcomod_scan_count], ssid.c_str(), WIFI_CONFIG_SSID_MAX);
      int ch = WiFi.channel(idx);
      const char* band = (ch >= 1 && ch <= 14) ? "2.4GHz" : "5GHz";
      char line[96];
      snprintf(line, sizeof(line), "\n%d) %s [%s]", s_meshcomod_scan_count + 1, s_meshcomod_scan_ssids[s_meshcomod_scan_count], band);
      scanMsg += line;
      s_meshcomod_scan_count++;
    }
    // Fallback: if scan didn't surface any visible SSIDs, still show connected SSID.
    if (s_meshcomod_scan_count == 0) {
      String curr = WiFi.SSID();
      if (curr.length() > 0) {
        StrHelper::strzcpy(s_meshcomod_scan_ssids[0], curr.c_str(), WIFI_CONFIG_SSID_MAX);
        s_meshcomod_scan_count = 1;
        int ch = WiFi.channel();
        const char* band = (ch >= 1 && ch <= 14) ? "2.4GHz" : "5GHz";
        char line[96];
        snprintf(line, sizeof(line), "\n1) %s [%s] (connected)", s_meshcomod_scan_ssids[0], band);
        scanMsg += line;
      }
    }
    if (s_meshcomod_scan_count == 0) {
      pushMeshcomodReply("scan: no usable SSIDs");
      pushMeshcomodReply("tip: try wifi status or move closer to AP");
    } else {
      scanMsg += "\nselect SSID: wifi use <n>";
      scanMsg += "\nthen set password: wifi set pwd \"<password>\" and wifi apply";
      pushMeshcomodReply(scanMsg.c_str());
    }
    WiFi.scanDelete();
    wifiScanSetActive(false);
    return true;
  }
  if (strncasecmp(p, "use", 3) == 0 && (p[3] == '\0' || p[3] == ' ' || p[3] == '\t')) {
    p += 3;
    while (*p == ' ' || *p == '\t') p++;
    int n = atoi(p);
    if (s_meshcomod_scan_count <= 0) {
      pushMeshcomodReply("error: no scan results; run wifi scan");
      return true;
    }
    if (n < 1 || n > s_meshcomod_scan_count) {
      pushMeshcomodReply("error: invalid index");
      return true;
    }
    if (!wifiConfigSetSsid(s_meshcomod_scan_ssids[n - 1])) {
      pushMeshcomodReply("error: ssid too long or invalid");
      return true;
    }
    char line[192];
    snprintf(line, sizeof(line), "OK ssid=\"%s\"\nnext: wifi set pwd \"<password>\" (or \"\" for open)\nthen: wifi apply", s_meshcomod_scan_ssids[n - 1]);
    pushMeshcomodReply(line);
    return true;
  }
  if (strncasecmp(p, "status", 6) == 0 && (p[6] == '\0' || p[6] == ' ' || p[6] == '\t')) {
    char ssid[WIFI_CONFIG_SSID_MAX];
    wifiConfigGetSsid(ssid, sizeof(ssid));
    bool has_runtime = wifiConfigHasRuntime();
    int re = wifiConfigGetRadioEnabled() ? 1 : 0;
    char reply[112];
    if (!has_runtime || ssid[0] == '\0') {
      snprintf(reply, sizeof(reply), "radio_enabled=%d ssid=(none) runtime=0", re);
    } else {
      int connected = (WiFi.status() == WL_CONNECTED) ? 1 : 0;
      if (connected) {
        IPAddress ip = WiFi.localIP();
        snprintf(reply, sizeof(reply), "radio_enabled=%d ssid=%s connected=1 ip=%d.%d.%d.%d", re, ssid,
                 ip[0], ip[1], ip[2], ip[3]);
      } else {
        snprintf(reply, sizeof(reply), "radio_enabled=%d ssid=%s connected=0", re, ssid);
      }
    }
    pushMeshcomodReply(reply);
    return true;
  }
  if (strncasecmp(p, "clear", 5) == 0 && (p[5] == '\0' || p[5] == ' ' || p[5] == '\t')) {
    wifiConfigClear();
    pushMeshcomodReply("OK");
    return true;
  }
  if (strncasecmp(p, "apply", 5) == 0 && (p[5] == '\0' || p[5] == ' ' || p[5] == '\t')) {
    if (!wifiConfigGetRadioEnabled()) {
      pushMeshcomodReply("error: wifi radio off — send wifi on first");
      return true;
    }
    if (!wifiConfigHasRuntime()) {
      pushMeshcomodReply("No runtime credentials; set ssid/pwd first");
      return true;
    }
    wifiConfigApply();
    pushMeshcomodReply("OK reconnecting");
    return true;
  }
#endif
#endif
  pushMeshcomodReply(kMeshcomodHelpMsg);
  return true;
}

void MyMesh::updateContactFromFrame(ContactInfo &contact, uint32_t& last_mod, const uint8_t *frame, int len) {
  int i = 0;
  uint8_t code = frame[i++]; // eg. CMD_ADD_UPDATE_CONTACT
  memcpy(contact.id.pub_key, &frame[i], PUB_KEY_SIZE);
  i += PUB_KEY_SIZE;
  contact.type = frame[i++];
  contact.flags = frame[i++];
  contact.out_path_len = frame[i++];
  memcpy(contact.out_path, &frame[i], MAX_PATH_SIZE);
  i += MAX_PATH_SIZE;
  memcpy(contact.name, &frame[i], 32);
  contact.name[sizeof(contact.name) - 1] = 0;   // the app is not trusted to NUL-terminate (#953)
  i += 32;
  memcpy(&contact.last_advert_timestamp, &frame[i], 4);
  i += 4;
  if (len >= i + 8) { // optional fields
    memcpy(&contact.gps_lat, &frame[i], 4);
    i += 4;
    memcpy(&contact.gps_lon, &frame[i], 4);
    i += 4;
    if (len >= i + 4) {
      memcpy(&last_mod, &frame[i], 4);
    }
  }
}

bool MyMesh::Frame::isChannelMsg() const {
  return buf[0] == RESP_CODE_CHANNEL_MSG_RECV || buf[0] == RESP_CODE_CHANNEL_MSG_RECV_V3;
}

void MyMesh::addToOfflineQueue(const uint8_t frame[], int len) {
  if (offline_queue_len >= OFFLINE_QUEUE_SIZE) {
    MESH_DEBUG_PRINTLN("WARN: offline_queue is full!");
    int pos = 0;
    while (pos < offline_queue_len) {
      if (offline_queue[pos].isChannelMsg()) {
        for (int i = pos; i < offline_queue_len - 1; i++) { // delete oldest channel msg from queue
          offline_queue[i] = offline_queue[i + 1];
        }
        MESH_DEBUG_PRINTLN("INFO: removed oldest channel message from queue.");
        offline_queue[offline_queue_len - 1].len = len;
        memcpy(offline_queue[offline_queue_len - 1].buf, frame, len);
        return;
      }
      pos++;
    }
    MESH_DEBUG_PRINTLN("INFO: no channel messages to remove from queue.");
  } else {
    offline_queue[offline_queue_len].len = len;
    memcpy(offline_queue[offline_queue_len].buf, frame, len);
    offline_queue_len++;
  }
}

int MyMesh::getFromOfflineQueue(uint8_t frame[]) {
  if (offline_queue_len > 0) {         // check offline queue
    size_t len = offline_queue[0].len; // take from top of queue
    memcpy(frame, offline_queue[0].buf, len);

    offline_queue_len--;
    for (int i = 0; i < offline_queue_len; i++) { // delete top item from queue
      offline_queue[i] = offline_queue[i + 1];
    }
    return len;
  }
  return 0; // queue is empty
}

uint32_t MyMesh::addToHistoryRing(const uint8_t frame[], int len) {
  if (len <= 0 || len > MAX_FRAME_SIZE) return 0;
  HistoryEntry& e = history_ring[history_head];
  e.len = (uint8_t)len;
  memcpy(e.buf, frame, len);
  uint32_t assigned = history_next_seq;
  e.seq = history_next_seq++;
  history_head = (history_head + 1) % HISTORY_RING_SIZE;
  if (history_count < HISTORY_RING_SIZE) {
    history_count++;
  }
  // Every add counts as unflushed (appendSyncLog walks the newest N ring slots and
  // skips non-message codes itself); only message frames arm a write.
  if (_synchist_unflushed < HISTORY_RING_SIZE) _synchist_unflushed++;
  if (isSyncMessageCode(frame[0])) markSyncLogDirty();
  return assigned;
}

// ---------------------------------------------------------------------------
// Companion sync-history persistence (ring + per-client cursors). File formats:
//   /synchist : "WSH" 0x01, then records { u32 seq, u8 len, u8 buf[len] } oldest first.
//   /synccur  : "WSC" 0x01, u32 next_seq, u8 n, then n x { char id[MAX_CLIENT_ID_LEN+1], u32 last_seq }.
// Little-endian, packed by hand (no struct dumps) so the layout is explicit.
// ---------------------------------------------------------------------------
static const uint8_t kSyncHistMagic[4] = { 'W', 'S', 'H', 1 };
static const uint8_t kSyncCurMagic[4]  = { 'W', 'S', 'C', 1 };

bool MyMesh::isSyncMessageCode(uint8_t code) {
  return code == RESP_CODE_CONTACT_MSG_RECV || code == RESP_CODE_CONTACT_MSG_RECV_V3 ||
         code == RESP_CODE_CHANNEL_MSG_RECV || code == RESP_CODE_CHANNEL_MSG_RECV_V3;
}

void MyMesh::markSyncLogDirty() {
  unsigned long now = millis();
  if (!_synchist_log_dirty) _synchist_log_first = now;
  _synchist_log_dirty = true;
  _synchist_log_due = now + SYNC_HIST_LOG_COALESCE_MS;
}

void MyMesh::markSyncCursorsDirty() {
  unsigned long now = millis();
  if (!_synchist_cur_dirty) _synchist_cur_first = now;
  _synchist_cur_dirty = true;
  _synchist_cur_due = now + SYNC_HIST_CUR_COALESCE_MS;
}

static size_t syncHistWriteRecord(File& f, const uint8_t* frame, uint8_t len, uint32_t seq) {
  uint8_t hdr[5];
  memcpy(hdr, &seq, 4);
  hdr[4] = len;
  size_t n = f.write(hdr, sizeof(hdr));
  n += f.write(frame, len);
  return n;
}

// Adopt a fully-written temp when the live file is missing (swap interrupted by a
// power cut); drop a stale temp that sits beside an intact live file.
static void syncHistRecoverSwap(DataStore* store, FILESYSTEM* fs, const char* live, const char* tmp) {
  if (!store->fileExists(fs, tmp)) return;
  if (!store->fileExists(fs, live)) store->renameFile(fs, tmp, live);
  else                              store->removeRooted(fs, tmp);
}

void MyMesh::loadSyncHistory() {
  FILESYSTEM* fs = _store->getHotDataFS();
  syncHistRecoverSwap(_store, fs, SYNC_HIST_LOG_FILE, SYNC_HIST_LOG_TMP);
  syncHistRecoverSwap(_store, fs, SYNC_HIST_CUR_FILE, SYNC_HIST_CUR_TMP);

  uint32_t last_seq = 0;
  bool any = false;
  File f = _store->openRead(fs, SYNC_HIST_LOG_FILE);
  if (f) {
    uint8_t magic[4];
    if (f.read(magic, 4) == 4 && memcmp(magic, kSyncHistMagic, 4) == 0) {
      size_t pos = 4, size = f.size();
      while (pos + 5 <= size) {
        uint8_t hdr[5];
        if (f.read(hdr, 5) != 5) { _synchist_need_compact = true; break; }
        uint32_t seq; memcpy(&seq, hdr, 4);
        uint8_t len = hdr[4];
        if (len == 0 || len > MAX_FRAME_SIZE || pos + 5 + len > size) { _synchist_need_compact = true; break; }  // torn tail
        uint8_t buf[MAX_FRAME_SIZE];
        if (f.read(buf, len) != len) { _synchist_need_compact = true; break; }
        pos += 5 + len;
        _synchist_file_recs++;
        if ((any && seq <= last_seq) || !isSyncMessageCode(buf[0])) { _synchist_need_compact = true; continue; }
        HistoryEntry& e = history_ring[history_head];
        e.len = len;
        memcpy(e.buf, buf, len);
        e.seq = seq;
        history_head = (history_head + 1) % HISTORY_RING_SIZE;
        if (history_count < HISTORY_RING_SIZE) history_count++;
        last_seq = seq;
        any = true;
      }
      if (pos != size) _synchist_need_compact = true;   // trailing partial record
    } else {
      _synchist_need_compact = true;   // foreign / corrupt header: rewrite from RAM on the next flush
    }
    f.close();
  }
  if (any) history_next_seq = last_seq + 1;
  if (_synchist_file_recs > 2u * HISTORY_RING_SIZE) _synchist_need_compact = true;
  _synchist_unflushed = 0;

  File c = _store->openRead(fs, SYNC_HIST_CUR_FILE);
  if (c) {
    uint8_t magic[4];
    uint32_t next_seq = 0;
    uint8_t n = 0;
    if (c.read(magic, 4) == 4 && memcmp(magic, kSyncCurMagic, 4) == 0 &&
        c.read((uint8_t*)&next_seq, 4) == 4 && c.read(&n, 1) == 1) {
      if (next_seq > history_next_seq) history_next_seq = next_seq;
      if (n > MAX_HISTORY_CLIENTS) n = MAX_HISTORY_CLIENTS;
      for (uint8_t i = 0; i < n; i++) {
        char id[MAX_CLIENT_ID_LEN + 1];
        uint32_t last = 0;
        if (c.read((uint8_t*)id, sizeof(id)) != sizeof(id) || c.read((uint8_t*)&last, 4) != 4) break;
        id[MAX_CLIENT_ID_LEN] = '\0';
        if (history_next_seq > 0 && last > history_next_seq - 1) last = history_next_seq - 1;  // never point past the ring
        ClientHistoryState& st = history_clients[history_num_clients++];
        strncpy(st.client_id, id, MAX_CLIENT_ID_LEN);
        st.client_id[MAX_CLIENT_ID_LEN] = '\0';
        st.last_delivered_seq = last;
      }
    }
    c.close();
  }
  if (any || history_num_clients > 0) {
    MESH_DEBUG_PRINTLN("sync history restored: %d msgs, %d clients, next_seq=%lu%s",
                       history_count, history_num_clients, (unsigned long)history_next_seq,
                       _synchist_need_compact ? " (log needs compaction)" : "");
  }
}

bool MyMesh::appendSyncLog() {
  int n = _synchist_unflushed;
  if (n > history_count) n = history_count;
  FILESYSTEM* fs = _store->getHotDataFS();
  File f = _store->openAppend(fs, SYNC_HIST_LOG_FILE);
  if (!f) return false;
  bool ok = true;
  if (f.size() == 0) ok = (f.write(kSyncHistMagic, 4) == 4);
  int tail = (history_head - history_count + HISTORY_RING_SIZE) % HISTORY_RING_SIZE;
  uint32_t recs = 0;
  for (int i = history_count - n; ok && i < history_count; i++) {
    const HistoryEntry& e = history_ring[(tail + i) % HISTORY_RING_SIZE];
    if (!isSyncMessageCode(e.buf[0])) continue;
    ok = (syncHistWriteRecord(f, e.buf, e.len, e.seq) == (size_t)(5 + e.len));
    if (ok) recs++;
  }
  f.close();
  if (!ok) {
    _synchist_need_compact = true;   // a short append left a torn tail: rewrite next time
    return false;
  }
  _synchist_file_recs += recs;
  _synchist_unflushed = 0;
  return true;
}

bool MyMesh::compactSyncLog() {
  FILESYSTEM* fs = _store->getHotDataFS();
  WdtHeavyGuard idle_wdt_guard;   // up to HISTORY_RING_SIZE x ~180 B in one go; SPIFFS may GC
  File f = _store->openWrite(fs, SYNC_HIST_LOG_TMP);
  if (!f) return false;
  bool ok = (f.write(kSyncHistMagic, 4) == 4);
  int tail = (history_head - history_count + HISTORY_RING_SIZE) % HISTORY_RING_SIZE;
  uint32_t recs = 0;
  for (int i = 0; ok && i < history_count; i++) {
    const HistoryEntry& e = history_ring[(tail + i) % HISTORY_RING_SIZE];
    if (!isSyncMessageCode(e.buf[0])) continue;
    ok = (syncHistWriteRecord(f, e.buf, e.len, e.seq) == (size_t)(5 + e.len));
    if (ok) recs++;
  }
  f.close();
  if (!ok) { _store->removeRooted(fs, SYNC_HIST_LOG_TMP); return false; }   // keep the old log
  _store->removeRooted(fs, SYNC_HIST_LOG_FILE);
  if (!_store->renameFile(fs, SYNC_HIST_LOG_TMP, SYNC_HIST_LOG_FILE)) return false;  // loader adopts the tmp
  _synchist_file_recs = recs;
  _synchist_unflushed = 0;
  _synchist_need_compact = false;
  return true;
}

bool MyMesh::saveSyncCursors() {
  FILESYSTEM* fs = _store->getHotDataFS();
  File f = _store->openWrite(fs, SYNC_HIST_CUR_TMP);
  if (!f) return false;
  uint8_t n = (uint8_t)history_num_clients;
  bool ok = (f.write(kSyncCurMagic, 4) == 4) &&
            (f.write((const uint8_t*)&history_next_seq, 4) == 4) &&
            (f.write(&n, 1) == 1);
  for (int i = 0; ok && i < history_num_clients; i++) {
    const ClientHistoryState& st = history_clients[i];
    ok = (f.write((const uint8_t*)st.client_id, sizeof(st.client_id)) == sizeof(st.client_id)) &&
         (f.write((const uint8_t*)&st.last_delivered_seq, 4) == 4);
  }
  f.close();
  if (!ok) { _store->removeRooted(fs, SYNC_HIST_CUR_TMP); return false; }
  _store->removeRooted(fs, SYNC_HIST_CUR_FILE);
  return _store->renameFile(fs, SYNC_HIST_CUR_TMP, SYNC_HIST_CUR_FILE);
}

void MyMesh::serviceSyncHistory() {
  unsigned long now = millis();
  // An app disconnecting is the natural sync point: land its cursor right away so a
  // power cut before the coalesce window closes cannot make it re-receive, on the
  // next connect, the messages it just pulled.
  bool connected = _serial && _serial->isConnected();
  if (_synchist_was_connected && !connected && _synchist_cur_dirty) _synchist_cur_due = now;
  _synchist_was_connected = connected;
  if (_synchist_log_dirty &&
      (millisHasNowPassed(_synchist_log_due) || now - _synchist_log_first >= SYNC_HIST_LOG_MAX_LATENCY_MS)) {
    bool ok = (_synchist_need_compact || _synchist_file_recs > 2u * HISTORY_RING_SIZE)
                ? compactSyncLog() : appendSyncLog();
    if (ok) _synchist_log_dirty = false;
    else    _synchist_log_due = now + SYNC_HIST_RETRY_MS;   // card missing / write failed: keep in RAM, retry later
  }
  if (_synchist_cur_dirty &&
      (millisHasNowPassed(_synchist_cur_due) || now - _synchist_cur_first >= SYNC_HIST_CUR_MAX_LATENCY_MS)) {
    if (saveSyncCursors()) _synchist_cur_dirty = false;
    else                   _synchist_cur_due = now + SYNC_HIST_RETRY_MS;
  }
}

void MyMesh::persistSyncHistoryNow() {
  if (_synchist_log_dirty) {
    bool ok = (_synchist_need_compact || _synchist_file_recs > 2u * HISTORY_RING_SIZE)
                ? compactSyncLog() : appendSyncLog();
    if (ok) _synchist_log_dirty = false;
  }
  if (_synchist_cur_dirty && saveSyncCursors()) _synchist_cur_dirty = false;
}

static bool clientIdEqual(const char* a, const char* b) {
  if (!a) a = "";
  if (!b) b = "";
  return strcmp(a, b) == 0;
}

static bool containsIgnoreCaseAscii(const char* haystack, const char* needle) {
  if (!haystack || !needle || !needle[0]) return false;
  for (int i = 0; haystack[i]; i++) {
    int j = 0;
    while (needle[j]) {
      char hc = haystack[i + j];
      if (!hc) return false;
      if (hc >= 'A' && hc <= 'Z') hc = (char)(hc - 'A' + 'a');
      char nc = needle[j];
      if (nc >= 'A' && nc <= 'Z') nc = (char)(nc - 'A' + 'a');
      if (hc != nc) break;
      j++;
    }
    if (!needle[j]) return true;
  }
  return false;
}

static bool appPrefersLiveAdvance(const char* app_name) {
  if (!app_name || !app_name[0]) return false;
  // meshcomod/web clients explicitly identify as mccli / meshcomod-*
  return containsIgnoreCaseAscii(app_name, "mccli") ||
         containsIgnoreCaseAscii(app_name, "meshcomod");
}

// Extract Unix timestamp from a message frame for SyncSince filtering. Returns 0 if not V3 or too short.
static uint32_t getMessageTimestampFromFrame(const uint8_t* buf, int len) {
  if (!buf || len < 11) return 0;
  uint8_t code = buf[0];
  if (code == RESP_CODE_CONTACT_MSG_RECV_V3 && len >= 16) {
    uint32_t t;
    memcpy(&t, &buf[12], 4);
    return t;
  }
  if (code == RESP_CODE_CHANNEL_MSG_RECV_V3 && len >= 11) {
    uint32_t t;
    memcpy(&t, &buf[7], 4);
    return t;
  }
  return 0;
}

// Delivers history to client for sync. Includes channel messages (0x08, 0x11); clients without channel support should skip those frame types.
int MyMesh::getNextFromHistoryForClient(const char* client_id, uint8_t frame[], uint32_t* out_seq, bool do_advance) {
  if (history_count <= 0) return 0;
  const char* cid = (client_id && client_id[0]) ? client_id : "";

  // Find or create client state
  int slot = -1;
  for (int i = 0; i < history_num_clients; i++) {
    if (clientIdEqual(history_clients[i].client_id, cid)) {
      slot = i;
      break;
    }
  }
  if (slot < 0) {
    if (history_num_clients >= MAX_HISTORY_CLIENTS) {
      // Full (every browser that ever opened the web client keeps its own cursor): reuse
      // the cursor that is furthest behind, the client least recently synced, instead of
      // never syncing a new one again. That client just starts from the oldest kept message.
      slot = 0;
      for (int i = 1; i < history_num_clients; i++)
        if (history_clients[i].last_delivered_seq < history_clients[slot].last_delivered_seq) slot = i;
    } else {
      slot = history_num_clients++;
    }
    strncpy(history_clients[slot].client_id, cid, MAX_CLIENT_ID_LEN);
    history_clients[slot].client_id[MAX_CLIENT_ID_LEN] = '\0';
    history_clients[slot].last_delivered_seq = history_next_seq > (uint32_t)history_count
      ? history_next_seq - (uint32_t)history_count : 0;
    markSyncCursorsDirty();
  }

  uint32_t last = history_clients[slot].last_delivered_seq;
  int tail = (history_head - history_count + HISTORY_RING_SIZE) % HISTORY_RING_SIZE;
  for (int i = 0; i < history_count; i++) {
    int idx = (tail + i) % HISTORY_RING_SIZE;
    const HistoryEntry& e = history_ring[idx];
    if (e.seq > last) {
      // Sync stream should return only chat/channel message frames.
      // Other push types (e.g. RX log 0x88) are delivered live via push and can confuse client sync parsers.
      uint8_t code = e.buf[0];
      bool is_sync_message =
        code == RESP_CODE_CONTACT_MSG_RECV ||
        code == RESP_CODE_CONTACT_MSG_RECV_V3 ||
        code == RESP_CODE_CHANNEL_MSG_RECV ||
        code == RESP_CODE_CHANNEL_MSG_RECV_V3;
      if (!is_sync_message) {
        if (do_advance) history_clients[slot].last_delivered_seq = e.seq;
        last = e.seq;
        continue;
      }
      memcpy(frame, e.buf, e.len);
      if (out_seq) *out_seq = e.seq;
      if (do_advance) history_clients[slot].last_delivered_seq = e.seq;
      return e.len;
    }
  }
  return 0;
}

void MyMesh::commitHistoryForClient(const char* client_id, uint32_t seq) {
  const char* cid = (client_id && client_id[0]) ? client_id : "";
  for (int i = 0; i < history_num_clients; i++) {
    if (clientIdEqual(history_clients[i].client_id, cid)) {
      if (seq > history_clients[i].last_delivered_seq) {
        history_clients[i].last_delivered_seq = seq;
        markSyncCursorsDirty();
      }
      return;
    }
  }
}

void MyMesh::advanceHistoryClientsAfterV3Broadcast(uint32_t seq) {
  for (int i = 0; i < history_num_clients; i++) {
    if (!shouldAdvanceClientAfterV3Broadcast(history_clients[i].client_id))
      continue;
    if (seq > history_clients[i].last_delivered_seq) {
      history_clients[i].last_delivered_seq = seq;
      markSyncCursorsDirty();
    }
  }
}

// A received message, channel post or channel datagram, as it arrives. Stock companion
// firmware only queues it and sends the PUSH_CODE_MSG_WAITING tickle; the frame itself
// reaches the app as the reply to CMD_SYNC_NEXT_MESSAGE, and stock apps read every
// 0x10/0x11/0x1B as "one item taken, ask for the next". Writing it live to those apps as
// well left it in their queue, so they got it a second time on the sync the tickle starts
// (#975, KiekR). So only apps that asked for live pushes (mccli / meshcomod clients) get it
// now, and their history cursor moves past it; every other app takes it from the queue.
void MyMesh::pushLiveToLiveClients(const uint8_t frame[], int len, uint32_t hist_seq) {
#if !defined(WADA_NODE)   // wadamesh-node (web/node): one TCP transport, no multi-transport interface
  MultiTransportCompanionInterface* mt = MultiTransportCompanionInterface::instance();
  if (mt && (const void*)mt == (const void*)_serial) {
    auto wants_live = [](const char* client_id, void* ctx) {
      return static_cast<const MyMesh*>(ctx)->shouldAdvanceClientAfterV3Broadcast(client_id);
    };
    if (mt->writeFrameToClients(frame, len, wants_live, this) && hist_seq != 0 &&
        _serial->companionUnsolicitedPushesBroadcastToAll()) {
      advanceHistoryClientsAfterV3Broadcast(hist_seq);
    }
    return;
  }
#endif
  if (_serial->writeFrameToAll(frame, len) == (size_t)len && hist_seq != 0 &&
      _serial->companionUnsolicitedPushesBroadcastToAll()) {
    advanceHistoryClientsAfterV3Broadcast(hist_seq);
  }
}

void MyMesh::setClientTargetVer(const char* client_id, uint8_t target_ver) {
  const char* cid = (client_id && client_id[0]) ? client_id : "";
  for (int i = 0; i < proto_num_clients; i++) {
    if (clientIdEqual(proto_clients[i].client_id, cid)) {
      proto_clients[i].target_ver = target_ver;
      return;
    }
  }
  if (proto_num_clients < MAX_HISTORY_CLIENTS) {
    int slot = proto_num_clients++;
    strncpy(proto_clients[slot].client_id, cid, MAX_CLIENT_ID_LEN);
    proto_clients[slot].client_id[MAX_CLIENT_ID_LEN] = '\0';
    proto_clients[slot].target_ver = target_ver;
    proto_clients[slot].prefer_live_advance = false;
  }
}

uint8_t MyMesh::getClientTargetVer(const char* client_id) const {
  const char* cid = (client_id && client_id[0]) ? client_id : "";
  for (int i = 0; i < proto_num_clients; i++) {
    if (clientIdEqual(proto_clients[i].client_id, cid)) {
      return proto_clients[i].target_ver;
    }
  }
  // Unknown clients default to modern format.
  return 0xFF;
}

void MyMesh::setClientAppName(const char* client_id, const char* app_name) {
  const char* cid = (client_id && client_id[0]) ? client_id : "";
  bool prefer_live_advance = appPrefersLiveAdvance(app_name);
  for (int i = 0; i < proto_num_clients; i++) {
    if (clientIdEqual(proto_clients[i].client_id, cid)) {
      proto_clients[i].prefer_live_advance = prefer_live_advance;
      return;
    }
  }
  if (proto_num_clients < MAX_HISTORY_CLIENTS) {
    int slot = proto_num_clients++;
    strncpy(proto_clients[slot].client_id, cid, MAX_CLIENT_ID_LEN);
    proto_clients[slot].client_id[MAX_CLIENT_ID_LEN] = '\0';
    proto_clients[slot].target_ver = 0xFF;
    proto_clients[slot].prefer_live_advance = prefer_live_advance;
  }
}

bool MyMesh::shouldAdvanceClientAfterV3Broadcast(const char* client_id) const {
  const char* cid = (client_id && client_id[0]) ? client_id : "";
  for (int i = 0; i < proto_num_clients; i++) {
    if (clientIdEqual(proto_clients[i].client_id, cid)) {
      uint8_t tv = proto_clients[i].target_ver;
      if (tv < 3 && tv != 0xFF) return false; // legacy sync-adapt clients must keep replay
      return proto_clients[i].prefer_live_advance;
    }
  }
  // Unknown client app: conservative default for stock compatibility.
  return false;
}

int MyMesh::adaptHistoryFrameForClient(const char* client_id, const uint8_t src[], int src_len, uint8_t dest[]) const {
  if (!src || !dest || src_len <= 0 || src_len > MAX_FRAME_SIZE) return 0;
  uint8_t target_ver = getClientTargetVer(client_id);
  if (target_ver >= 3 || target_ver == 0xFF) {
    memcpy(dest, src, src_len);
    return src_len;
  }
  if (src[0] == RESP_CODE_CONTACT_MSG_RECV_V3 && src_len >= 4) {
    dest[0] = RESP_CODE_CONTACT_MSG_RECV;
    memcpy(&dest[1], &src[4], src_len - 4);
    return src_len - 3;
  }
  if (src[0] == RESP_CODE_CHANNEL_MSG_RECV_V3 && src_len >= 4) {
    dest[0] = RESP_CODE_CHANNEL_MSG_RECV;
    memcpy(&dest[1], &src[4], src_len - 4);
    return src_len - 3;
  }
  memcpy(dest, src, src_len);
  return src_len;
}

// SyncSince (CMD 62): send all message frames (7/8/16/17) with timestamp >= T from history ring, then SyncSinceDone (61).
// Client must use command 62 (not 60; 60 is CMD_GET_ALLOWED_REPEAT_FREQ). Response 61 = SyncSinceDone; client sets last-sync to now.
void MyMesh::sendSyncSinceDelta(uint32_t T) {
  char client_id[MAX_CLIENT_ID_LEN + 1];
  _serial->getCurrentClientId(client_id, sizeof(client_id));

  uint8_t send_buf[MAX_FRAME_SIZE];
  int tail = (history_head - history_count + HISTORY_RING_SIZE) % HISTORY_RING_SIZE;

  for (int i = 0; i < history_count; i++) {
    int idx = (tail + i) % HISTORY_RING_SIZE;
    const HistoryEntry& e = history_ring[idx];
    uint8_t code = e.buf[0];

    if (code != RESP_CODE_CONTACT_MSG_RECV && code != RESP_CODE_CONTACT_MSG_RECV_V3 &&
        code != RESP_CODE_CHANNEL_MSG_RECV && code != RESP_CODE_CHANNEL_MSG_RECV_V3)
      continue;

    bool include = false;
    if (code == RESP_CODE_CONTACT_MSG_RECV_V3 || code == RESP_CODE_CHANNEL_MSG_RECV_V3) {
      uint32_t ts = getMessageTimestampFromFrame(e.buf, e.len);
      include = (ts >= T);
    } else {
      include = (T == 0);
    }
    if (!include) continue;

    const uint8_t* ptr = e.buf;
    int len = e.len;
    int adapted = adaptHistoryFrameForClient(client_id, e.buf, e.len, send_buf);
    if (adapted > 0) {
      ptr = send_buf;
      len = adapted;
    }
    _serial->writeFrame(ptr, len);
  }

  out_frame[0] = RESP_CODE_SYNC_SINCE_DONE;
  _serial->writeFrame(out_frame, 1);
}

float MyMesh::getAirtimeBudgetFactor() const {
  return _prefs.airtime_factor;
}

int MyMesh::getInterferenceThreshold() const {
  return 0; // disabled for now, until currentRSSI() problem is resolved
}

int MyMesh::calcRxDelay(float score, uint32_t air_time) const {
  if (_prefs.rx_delay_base <= 0.0f) return 0;
  return (int)((pow(_prefs.rx_delay_base, 0.85f - score) - 1.0) * air_time);
}

uint8_t MyMesh::getExtraAckTransmitCount() const {
  return _prefs.multi_acks;
}

uint8_t MyMesh::getAutoAddMaxHops() const {
  return _prefs.autoadd_max_hops;
}

// Lightweight payload fingerprint (FNV-1a 32) for matching our own sent flood
// against its echoes heard back from repeaters (see logRxRaw / uiTrackSentFp).
// The payload is unchanged as repeaters re-flood (only the path grows), so the
// same bytes fingerprint identically at send and on every echo.
static uint32_t fnv1a32(const uint8_t* d, int n) {
  uint32_t h = 2166136261u;
  for (int i = 0; i < n; i++) { h ^= d[i]; h *= 16777619u; }
  return h ? h : 1;  // never return 0 (our "none" sentinel)
}
// Flood message types we track for "repeats heard": DM text (TXT_MSG 0x02) AND
// group/channel text (GRP_TXT 0x05). Channel posts are NOT TXT_MSG — easy to
// miss, and the reason channel sends fingerprinted to 0 at first.
static inline bool isMsgFloodType(uint8_t t) {
  return t == PAYLOAD_TYPE_TXT_MSG || t == PAYLOAD_TYPE_GRP_TXT;
}

uint8_t MyMesh::companionDetachQueuedText(mesh::Packet* packets[], uint8_t priorities[],
                                          uint32_t scheduled_for[]) {
  uint8_t count = 0;
  int queue_idx = 0;
  const uint32_t now = _ms->getMillis();
  while (queue_idx < _mgr->getOutboundTotal()
         && count < COMPANION_TEXT_QUEUE_CAPACITY) {
    mesh::Packet* packet = _mgr->getOutboundByIdx(queue_idx);
    if (!packet || packet->getPayloadType() != PAYLOAD_TYPE_TXT_MSG) {
      queue_idx++;
      continue;
    }

    packet = _mgr->removeOutboundByIdx(queue_idx);
    if (!packet) continue;

    packets[count] = packet;
    priorities[count] = packet->isRouteDirect() ? 0 : 1;
    scheduled_for[count] = now;
    for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
      const CompanionRetrySlot& slot = _companion_retries[i];
      if (slot.active && slot.queued_packet == packet) {
        priorities[count] = slot.priority;
        scheduled_for[count] = slot.retry_at;
        break;
      }
    }
    count++;
  }
  return count;
}

bool MyMesh::companionRestoreQueuedText(mesh::Packet* packets[], const uint8_t priorities[],
                                        const uint32_t scheduled_for[], uint8_t count) {
  bool restored_all = true;
  for (uint8_t i = 0; i < count; i++) {
    mesh::Packet* packet = packets[i];
    if (!packet) continue;

    _mgr->queueOutbound(packet, priorities[i], scheduled_for[i]);
    bool found = false;
    for (int j = 0; j < _mgr->getOutboundTotal(); j++) {
      if (_mgr->getOutboundByIdx(j) == packet) {
        found = true;
        break;
      }
    }
    if (found) continue;

    // queueOutbound() returned a rejected packet to the pool. Retire any
    // retry metadata that still referred to that pool object.
    restored_all = false;
    for (int j = 0; j < COMPANION_RETRY_SLOTS; j++) {
      if (_companion_retries[j].active
          && _companion_retries[j].queued_packet == packet) {
        companionRetryResetSlot(j);
      }
    }
  }
  return restored_all;
}

mesh::Packet* MyMesh::companionDetachQueuedTextByHash4(
    uint32_t packet_hash4, uint8_t retry_key[MAX_HASH_SIZE]) {
  for (int i = 0; i < _mgr->getOutboundTotal(); i++) {
    mesh::Packet* packet = _mgr->getOutboundByIdx(i);
    if (!packet || packet->getPayloadType() != PAYLOAD_TYPE_TXT_MSG) continue;

    uint8_t candidate_key[MAX_HASH_SIZE];
    uint32_t candidate_hash4 = 0;
    packet->calculatePacketHash(candidate_key);
    memcpy(&candidate_hash4, candidate_key, sizeof(candidate_hash4));
    if (candidate_hash4 != packet_hash4) continue;

    memcpy(retry_key, candidate_key, MAX_HASH_SIZE);
    return _mgr->removeOutboundByIdx(i);
  }
  return nullptr;
}

int MyMesh::sendMessage(const ContactInfo& recipient, uint32_t timestamp, uint8_t attempt,
                        const char* text, uint32_t& expected_ack, uint32_t& est_timeout,
                        uint32_t* out_packet_hash4, TxtTxDebugInfo* out_dbg) {
  if (!text) {
    expected_ack = 0;
    est_timeout = 0;
    return MSG_SEND_FAILED;
  }

  mesh::Packet* held[COMPANION_TEXT_QUEUE_CAPACITY] = {};
  uint8_t held_priorities[COMPANION_TEXT_QUEUE_CAPACITY] = {};
  uint32_t held_schedules[COMPANION_TEXT_QUEUE_CAPACITY] = {};
  const uint8_t held_count = companionDetachQueuedText(
      held, held_priorities, held_schedules);

  _last_plain_tx_meta_valid = false;
  uint32_t packet_hash4 = 0;
  int result = BaseChatMesh::sendMessage(recipient, timestamp, attempt, text,
                                         expected_ack, est_timeout,
                                         &packet_hash4, out_dbg);

  uint8_t retry_key[MAX_HASH_SIZE] = {};
  mesh::Packet* newest = result == MSG_SEND_FAILED
      ? nullptr
      : companionDetachQueuedTextByHash4(packet_hash4, retry_key);

  const bool restored_old = companionRestoreQueuedText(
      held, held_priorities, held_schedules, held_count);
  bool restored_new = newest != nullptr;
  if (newest) {
    mesh::Packet* one[] = {newest};
    const uint8_t priority[] = {static_cast<uint8_t>(newest->isRouteDirect() ? 0 : 1)};
    const uint32_t scheduled[] = {_ms->getMillis()};
    restored_new = companionRestoreQueuedText(one, priority, scheduled, 1);
  }

  if (!restored_old) {
    MESH_DEBUG_PRINTLN("%s MyMesh::sendMessage(): failed to restore queued TXT", getLogDateTime());
  }
  if (result != MSG_SEND_FAILED && !restored_new) {
    expected_ack = 0;
    est_timeout = 0;
    result = MSG_SEND_FAILED;
  }

  if (out_packet_hash4) *out_packet_hash4 = packet_hash4;
  if (result != MSG_SEND_FAILED) {
    _last_plain_tx_ack = expected_ack;
    memcpy(_last_plain_tx_retry_key, retry_key, sizeof(_last_plain_tx_retry_key));
    mesh::Utils::sha256(_last_plain_tx_fingerprint,
                        sizeof(_last_plain_tx_fingerprint),
                        recipient.id.pub_key, PUB_KEY_SIZE,
                        reinterpret_cast<const uint8_t*>(text), strlen(text));
    _last_plain_tx_meta_valid = true;
  }
  return result;
}

int MyMesh::sendCommandData(const ContactInfo& recipient, uint32_t timestamp,
                            uint8_t attempt, uint8_t txt_type, const char* text, uint32_t& est_timeout,
                            uint32_t* out_packet_hash4, TxtTxDebugInfo* out_dbg) {
  if (!text) {
    est_timeout = 0;
    return MSG_SEND_FAILED;
  }

  mesh::Packet* held[COMPANION_TEXT_QUEUE_CAPACITY] = {};
  uint8_t held_priorities[COMPANION_TEXT_QUEUE_CAPACITY] = {};
  uint32_t held_schedules[COMPANION_TEXT_QUEUE_CAPACITY] = {};
  const uint8_t held_count = companionDetachQueuedText(
      held, held_priorities, held_schedules);

  _last_plain_tx_meta_valid = false;
  uint32_t packet_hash4 = 0;
  int result = BaseChatMesh::sendCommandData(recipient, timestamp, attempt, txt_type, text,
                                             est_timeout, &packet_hash4, out_dbg);

  uint8_t retry_key[MAX_HASH_SIZE] = {};
  mesh::Packet* newest = result == MSG_SEND_FAILED
      ? nullptr
      : companionDetachQueuedTextByHash4(packet_hash4, retry_key);

  const bool restored_old = companionRestoreQueuedText(
      held, held_priorities, held_schedules, held_count);
  bool restored_new = newest != nullptr;
  if (newest) {
    mesh::Packet* one[] = {newest};
    const uint8_t priority[] = {static_cast<uint8_t>(newest->isRouteDirect() ? 0 : 1)};
    const uint32_t scheduled[] = {_ms->getMillis()};
    restored_new = companionRestoreQueuedText(one, priority, scheduled, 1);
  }

  if (!restored_old) {
    MESH_DEBUG_PRINTLN("%s MyMesh::sendCommandData(): failed to restore queued TXT", getLogDateTime());
  }
  if (result != MSG_SEND_FAILED && !restored_new) {
    est_timeout = 0;
    result = MSG_SEND_FAILED;
  }
  if (out_packet_hash4) *out_packet_hash4 = packet_hash4;
  return result;
}

uint32_t MyMesh::companionRetryDelay(const mesh::Packet* packet, bool direct,
                                     uint8_t attempt_idx) {
  if (!packet || !_radio) return 0;

  const uint32_t packet_airtime = _radio->getEstAirtimeFor(packet->getRawLength());
  if (direct) {
    return CompanionRetryPolicy::directDelay(packet_airtime, attempt_idx);
  }

  const uint32_t max_packet_airtime = _radio->getEstAirtimeFor(MAX_TRANS_UNIT);
  const uint32_t jitter_percent = getRNG()->nextInt(0, 201);
  return CompanionRetryPolicy::floodDelay(max_packet_airtime, packet_airtime,
                                           jitter_percent);
}

void MyMesh::companionRetryResetSlot(int slot_idx) {
  if (slot_idx < 0 || slot_idx >= COMPANION_RETRY_SLOTS) return;

  CompanionRetrySlot& slot = _companion_retries[slot_idx];
  if (slot.active && _active_companion_retries > 0) {
    _active_companion_retries--;
  }
  slot.queued_packet = nullptr;
  slot.retry_at = 0;
  slot.retry_delay = 0;
  slot.missing_since = 0;
  memset(slot.retry_key, 0, sizeof(slot.retry_key));
  slot.attempts_sent = 0;
  slot.max_attempts = 0;
  slot.priority = 0;
  slot.progress_marker = 0;
  slot.payload_type = 0;
  slot.direct = false;
  slot.waiting_final_echo = false;
  slot.active = false;
}

void MyMesh::companionRetryCancelSlot(int slot_idx) {
  if (slot_idx < 0 || slot_idx >= COMPANION_RETRY_SLOTS) return;

  CompanionRetrySlot& slot = _companion_retries[slot_idx];
  mesh::Packet* queued = slot.queued_packet;
  if (slot.active && queued) {
    for (int i = 0; i < _mgr->getOutboundTotal(); i++) {
      if (_mgr->getOutboundByIdx(i) != queued) continue;

      uint8_t queued_key[MAX_HASH_SIZE];
      queued->calculatePacketHash(queued_key);
      if (memcmp(queued_key, slot.retry_key, sizeof(queued_key)) == 0) {
        mesh::Packet* removed = _mgr->removeOutboundByIdx(i);
        if (removed) releasePacket(removed);
      }
      break;
    }
  }
  companionRetryResetSlot(slot_idx);
}

void MyMesh::companionRetryCancelKey(const uint8_t retry_key[MAX_HASH_SIZE]) {
  if (!CompanionRetryPolicy::keyIsSet(retry_key, MAX_HASH_SIZE)) return;

  // First retire tracked retry trains. companionRetryCancelSlot() also removes
  // their queued clone when it has not entered the radio yet.
  for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
    const CompanionRetrySlot& slot = _companion_retries[i];
    if (slot.active && CompanionRetryPolicy::keysEqual(
            slot.retry_key, retry_key, MAX_HASH_SIZE)) {
      companionRetryCancelSlot(i);
    }
  }

  // A semantic replacement can arrive before the original packet's first TX,
  // before a CompanionRetrySlot exists. Remove that exact queued packet too.
  for (int i = _mgr->getOutboundTotal() - 1; i >= 0; i--) {
    mesh::Packet* packet = _mgr->getOutboundByIdx(i);
    if (!packet || packet->getPayloadType() != PAYLOAD_TYPE_TXT_MSG) continue;

    uint8_t queued_key[MAX_HASH_SIZE];
    packet->calculatePacketHash(queued_key);
    if (!CompanionRetryPolicy::keysEqual(
            queued_key, retry_key, MAX_HASH_SIZE)) continue;

    mesh::Packet* removed = _mgr->removeOutboundByIdx(i);
    if (removed) releasePacket(removed);
  }
}

bool MyMesh::companionRetryQueueClone(int slot_idx, const mesh::Packet* packet,
                                      uint8_t attempt_idx) {
  if (slot_idx < 0 || slot_idx >= COMPANION_RETRY_SLOTS || !packet) return false;

  CompanionRetrySlot& slot = _companion_retries[slot_idx];
  mesh::Packet* retry = obtainNewPacket();
  if (!retry) return false;

  *retry = *packet;  // exact duplicate: timestamp and ciphertext stay fixed
  slot.retry_delay = companionRetryDelay(packet, slot.direct, attempt_idx);
  slot.retry_at = _ms->getMillis() + slot.retry_delay;
  _mgr->queueOutbound(retry, slot.priority, slot.retry_at);

  for (int i = 0; i < _mgr->getOutboundTotal(); i++) {
    if (_mgr->getOutboundByIdx(i) == retry) {
      slot.queued_packet = retry;
      slot.missing_since = 0;
      return true;
    }
  }

  // StaticPoolPacketManager already returned a rejected packet to its pool.
  return false;
}

void MyMesh::companionRetryStart(const mesh::Packet* packet,
                                 const uint8_t retry_key[MAX_HASH_SIZE]) {
  if (!_companion_retry_enabled) return;   // Radio & Mesh toggle (opt-in, default OFF) — no train, no retries
  if (!packet || !retry_key) return;

  const uint8_t payload_type = packet->getPayloadType();
  const uint8_t path_count = packet->getPathHashCount();
  const bool text_from_self = packet->payload_len >= 2U * PATH_HASH_SIZE
      && self_id.isHashMatch(&packet->payload[PATH_HASH_SIZE], PATH_HASH_SIZE);

  bool direct = false;
  uint8_t max_attempts = 0;
  uint8_t priority = 0;
  if (packet->isRouteDirect() && payload_type == PAYLOAD_TYPE_TXT_MSG
      && path_count > 0 && text_from_self) {
    direct = true;
    max_attempts = CompanionRetryPolicy::DIRECT_MAX_ATTEMPTS;
  } else if (packet->isRouteFlood() && path_count == 0
             && ((payload_type == PAYLOAD_TYPE_TXT_MSG && text_from_self)
                 || payload_type == PAYLOAD_TYPE_GRP_TXT)) {
    max_attempts = CompanionRetryPolicy::FLOOD_MAX_ATTEMPTS;
    priority = 1;
  } else {
    return;
  }

  for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
    const CompanionRetrySlot& slot = _companion_retries[i];
    if (slot.active && slot.direct == direct
        && memcmp(slot.retry_key, retry_key, MAX_HASH_SIZE) == 0) {
      return;
    }
  }

  int slot_idx = -1;
  for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
    if (!_companion_retries[i].active) {
      slot_idx = i;
      break;
    }
  }
  if (slot_idx < 0) return;

  CompanionRetrySlot& slot = _companion_retries[slot_idx];
  slot.queued_packet = nullptr;
  slot.missing_since = 0;
  memcpy(slot.retry_key, retry_key, MAX_HASH_SIZE);
  slot.attempts_sent = 0;
  slot.max_attempts = max_attempts;
  slot.priority = priority;
  slot.progress_marker = path_count;
  slot.payload_type = payload_type;
  slot.direct = direct;
  slot.waiting_final_echo = false;
  slot.active = true;
  _active_companion_retries++;
  if (!companionRetryQueueClone(slot_idx, packet, 0)) {
    companionRetryResetSlot(slot_idx);
  }
}

void MyMesh::logTx(mesh::Packet* packet, int len) {
  (void)len;
  if (!packet) return;

  uint8_t packet_key[MAX_HASH_SIZE];
  packet->calculatePacketHash(packet_key);

  for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
    CompanionRetrySlot& slot = _companion_retries[i];
    if (!slot.active || slot.queued_packet != packet) continue;

    // If a pool object was unexpectedly reused, do not mistake the new packet
    // for this retry.
    if (memcmp(slot.retry_key, packet_key, MAX_HASH_SIZE) != 0) {
      companionRetryResetSlot(i);
      break;
    }

    slot.queued_packet = nullptr;
    slot.missing_since = 0;
    slot.attempts_sent++;
    if (slot.attempts_sent >= slot.max_attempts) {
      // Keep the metadata for one last echo window. Dispatcher releases the
      // just-transmitted pool packet after this hook returns.
      slot.waiting_final_echo = true;
      slot.retry_at = _ms->getMillis() + slot.retry_delay;
    } else if (!companionRetryQueueClone(i, packet, slot.attempts_sent)) {
      companionRetryResetSlot(i);
    }
    return;
  }

  companionRetryStart(packet, packet_key);
}

void MyMesh::logTxFail(mesh::Packet* packet, int len) {
  (void)len;
  if (!packet) return;

  for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
    CompanionRetrySlot& slot = _companion_retries[i];
    if (!slot.active || slot.queued_packet != packet) continue;

    // Dispatcher owns and releases this in-flight packet after the hook.
    slot.queued_packet = nullptr;
    companionRetryResetSlot(i);
    return;
  }
}

void MyMesh::companionRetryObserveRaw(const uint8_t raw[], int len) {
  if (_active_companion_retries == 0 || !raw || len <= 0) return;

  const uint8_t payload_type = (raw[0] >> PH_TYPE_SHIFT) & PH_TYPE_MASK;
  if (payload_type != PAYLOAD_TYPE_TXT_MSG && payload_type != PAYLOAD_TYPE_GRP_TXT) {
    return;
  }

  mesh::Packet packet;
  if (!tryParsePacket(&packet, raw, len)) return;

  const bool direct = packet.isRouteDirect();
  if ((!direct && !packet.isRouteFlood())
      || (direct && payload_type != PAYLOAD_TYPE_TXT_MSG)) {
    return;
  }

  uint8_t retry_key[MAX_HASH_SIZE];
  packet.calculatePacketHash(retry_key);
  const uint8_t received_path_count = packet.getPathHashCount();
  for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
    const CompanionRetrySlot& slot = _companion_retries[i];
    if (!slot.active || slot.direct != direct
        || memcmp(slot.retry_key, retry_key, MAX_HASH_SIZE) != 0) {
      continue;
    }

    const bool is_echo = direct
        ? CompanionRetryPolicy::isDirectEcho(slot.progress_marker, received_path_count)
        : CompanionRetryPolicy::isFloodEcho(slot.progress_marker, received_path_count);
    if (is_echo) companionRetryCancelSlot(i);
  }
}

void MyMesh::companionRetryService() {
  if (_active_companion_retries == 0) return;

  const uint32_t now = _ms->getMillis();
  const uint32_t missing_grace = 1000UL
      + (2UL * _radio->getEstAirtimeFor(MAX_TRANS_UNIT));
  for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
    CompanionRetrySlot& slot = _companion_retries[i];
    if (!slot.active) continue;

    if (slot.waiting_final_echo) {
      if (millisHasNowPassed(slot.retry_at)) companionRetryResetSlot(i);
      continue;
    }

    if (slot.queued_packet) {
      bool found = false;
      bool hash_matches = false;
      for (int j = 0; j < _mgr->getOutboundTotal(); j++) {
        mesh::Packet* queued = _mgr->getOutboundByIdx(j);
        if (queued != slot.queued_packet) continue;

        uint8_t queued_key[MAX_HASH_SIZE];
        queued->calculatePacketHash(queued_key);
        found = true;
        hash_matches = memcmp(queued_key, slot.retry_key, MAX_HASH_SIZE) == 0;
        break;
      }

      if (found) {
        if (!hash_matches) {
          // The pool object was reused after another send removed our retry.
          companionRetryResetSlot(i);
        } else {
          slot.missing_since = 0;
        }
      } else if (slot.missing_since == 0) {
        // Usually this means Dispatcher moved the packet from the queue to the
        // radio. Allow enough time for its normal TX-complete/fail callback.
        slot.missing_since = now == 0 ? 1 : now;
      } else if ((uint32_t)(now - slot.missing_since) > missing_grace) {
        // The pool object is no longer ours, so only retire the metadata here.
        companionRetryResetSlot(i);
      }
      continue;
    }

    // A non-final active slot always owns one queued or in-flight clone.
    companionRetryResetSlot(i);
  }
}

void MyMesh::logRxRaw(float snr, float rssi, const uint8_t raw[], int len) {
  companionRetryObserveRaw(raw, len);

  const int8_t   snr_q4 = (int8_t)(snr * 4.0f);
  const uint32_t now_ms = millis();
  bool rx_alt_new = false;   // #1042: a known message heard again by a new path
  // Parse route + path length (hop count). Header byte layout is
  //   [version:2][payload_type:4][route_type:2]
  // with 4 transport-code bytes following iff route is a TRANSPORT_* one; the
  // next byte's low 6 bits are the path length. hops == 0 = heard DIRECTLY.
  uint8_t rt = 0, hops = 0;
  // What the frame says about WHO sent it. Only an advert carries a real
  // identity (its payload opens with the sender's 32-byte public key); the
  // addressed types open with a one-byte destination hash then a one-byte
  // source hash. Anything else is anonymous on the wire and stays that way
  // here -- see UiRxRec::org_kind.
  uint8_t org_kind = 0, org[4] = {0, 0, 0, 0};
  const uint8_t* flood_path = nullptr;   // repeaters this flood passed through
  uint8_t flood_path_bytes = 0, flood_path_sz = 1;
  if (len > 0) {
    rt = raw[0] & 0x03;
    const bool xp = (rt == ROUTE_TYPE_TRANSPORT_FLOOD || rt == ROUTE_TYPE_TRANSPORT_DIRECT);
    const int  ps = 1 + (xp ? 4 : 0);
    // The path-length byte packs BOTH counts: low 6 bits = number of hops, top
    // 2 bits = bytes per hop hash minus one (Packet::getPathHashSize). So the
    // path occupies count * size bytes on the wire, not count -- assuming one
    // byte each reads the payload at the wrong offset the moment a mesh uses
    // wider hashes, and a mis-offset "public key" is worse than none.
    const uint8_t plb = (ps < len) ? raw[ps] : 0;
    hops = (uint8_t)(plb & 0x3F);
    const int payload = ps + 1 + (int)hops * (int)(((plb >> 6) & 0x03) + 1);
    if ((rt == ROUTE_TYPE_FLOOD || rt == ROUTE_TYPE_TRANSPORT_FLOOD) && payload <= len) {
      flood_path = &raw[ps + 1];
      flood_path_bytes = (uint8_t)(payload - ps - 1);
      flood_path_sz = (uint8_t)(((plb >> 6) & 0x03) + 1);
    }
    switch ((raw[0] >> 2) & 0x0F) {
      case PAYLOAD_TYPE_ADVERT:
        if (payload + 32 <= len) { org_kind = 1; memcpy(org, &raw[payload], 4); }
        break;
      case PAYLOAD_TYPE_REQ:
      case PAYLOAD_TYPE_RESPONSE:
      case PAYLOAD_TYPE_TXT_MSG:
      case PAYLOAD_TYPE_PATH:
        if (payload + 2 <= len) { org_kind = 2; org[0] = raw[payload]; org[1] = raw[payload + 1]; }
        break;
      default: break;
    }
  }
  // Live signal for the top-bar icon: ONLY from packets heard DIRECTLY (0-hop), so
  // the reading reflects a real direct-neighbour RF link, not the SNR of a repeater
  // relaying multi-hop traffic. The signal probe sends a zero-hop advert (it never
  // floods), so this is fed passively by directly-heard neighbours.
  if (len > 0 && hops == 0) {
    _ui_sig_snr_q4 = snr_q4;
    _ui_sig_rssi   = (int8_t)rssi;
    _ui_sig_ms     = now_ms;
  }
  // Recent-RX ring for the Monitor app (see UiRxRec): log THIS packet's actual
  // SNR/RSSI regardless of hop count, newest-first.
  if (len > 0) {
    // The MeshCore packet hash, computed as Packet::calculatePacketHash does: the
    // payload type, the raw path-length byte for a TRACE, then the payload.
    uint8_t phash[8];
    const uint8_t* ph = nullptr;
    {
      const bool xp = (rt == ROUTE_TYPE_TRANSPORT_FLOOD || rt == ROUTE_TYPE_TRANSPORT_DIRECT);
      const int  ps = 1 + (xp ? 4 : 0);
      if (ps < len) {
        const uint8_t plb = raw[ps];
        const int pay = ps + 1 + (int)(plb & 0x3F) * (int)(((plb >> 6) & 0x03) + 1);
        if (pay <= len) {
          SHA256 sha;
          const uint8_t t = (uint8_t)((raw[0] >> 2) & 0x0F);
          sha.update(&t, 1);
          if (t == PAYLOAD_TYPE_TRACE) sha.update(&plb, 1);
          sha.update(&raw[pay], len - pay);
          sha.finalize(phash, sizeof phash);
          ph = phash;
        }
      }
    }
    uiRxLogPush(now_ms, (int8_t)rssi, snr_q4,
                (uint8_t)((raw[0] >> 2) & 0x0F), rt, hops,
                (uint8_t)(len > 255 ? 255 : len), org_kind, org,
                flood_path, flood_path_bytes, flood_path_sz, ph);
#if CAP_RX_ALT_PATHS
    // #1042: this frame's SNR for uiStashRxMeta (first copy), and later copies of a
    // message we already took join its entry when they came by another path.
    _last_rx_snr_q4 = snr_q4;
    if (ph && flood_path) {
      uint32_t fp; memcpy(&fp, ph, 4);
      if (!fp) fp = 1;
      const int e = rxAltFind(fp);
      if (e >= 0) rx_alt_new = rxAltAdd(e, flood_path, flood_path_bytes, flood_path_sz, hops, snr_q4);
    }
#endif
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
    // Observer upload (beta_117, MqttBridge::publishRaw): the frame as heard, with its signal.
    if (mqtt_bridge.observerOn()) {
      char hx[17] = "";
      if (ph) for (int b = 0; b < 8; ++b) snprintf(hx + b * 2, 3, "%02x", ph[b]);
      const bool xp = (rt == ROUTE_TYPE_TRANSPORT_FLOOD || rt == ROUTE_TYPE_TRANSPORT_DIRECT);
      const int ps = 1 + (xp ? 4 : 0);
      const uint8_t plb = ps < len ? raw[ps] : 0;
      const int pay = ps + 1 + (int)(plb & 0x3F) * (int)(((plb >> 6) & 0x03) + 1);
      const bool direct = (rt == ROUTE_TYPE_DIRECT || rt == ROUTE_TYPE_TRANSPORT_DIRECT);
      mqtt_bridge.publishRaw(raw, len, (float)snr_q4 / 4.0f, (int)rssi, ph ? hx : nullptr,
                             (uint8_t)((raw[0] >> 2) & 0x0F), direct ? 'D' : 'F', pay <= len ? len - pay : 0);
    }
#endif
  }
#if defined(DISPLAY_CLASS)
  // Diagnostic: log EVERY received frame so we can prove what reaches the
  // radio. Header byte layout is
  //   [version:2][payload_type:4][route_type:2]   (bits 7..0)
  // so payload_type = (raw[0]>>2)&0x0F and route_type = raw[0]&0x03. The 4
  // transport-code bytes follow the header iff route_type is a TRANSPORT_* one
  // (there is NO "hasXportCodes" bit at 0x80 — that's the top of the version field).
  if (_ui && len > 0) {
    const uint8_t ptype = (raw[0] >> 2) & 0x0F;
    const uint8_t route = raw[0] & 0x03;
    const char* tname = "???";
    switch (ptype) {
      case 0x00: tname = "REQ"; break;
      case 0x01: tname = "RSP"; break;
      case 0x02: tname = "TXT"; break;
      case 0x03: tname = "ACK"; break;
      case 0x04: tname = "ADV"; break;
      case 0x05: tname = "GTX"; break;
      case 0x06: tname = "GDT"; break;
      case 0x07: tname = "ANR"; break;
      case 0x08: tname = "PTH"; break;
      case 0x09: tname = "TRC"; break;
      case 0x0A: tname = "MUL"; break;
      case 0x0B: tname = "CTL"; break;
      case 0x0F: tname = "RAW"; break;
    }
    // Show dest_hash byte (first payload byte after the path) so we can
    // see whether the packet is addressed to us. self_id.pub_key[0] is
    // what isHashMatch compares against — if dest doesn't equal that,
    // the dispatcher silently drops the packet at the "is this for us?"
    // gate without ever calling onPeerDataRecv.
    const uint8_t self_b0 = self_id.pub_key[0];
    uint8_t dest = 0xFF;
    // Header is byte 0; transport codes (if present) are 1-4; path_len is
    // next; then path bytes; then payload. We just want the first byte of
    // the payload as dest_hash for TXT/RSP/ACK style packets.
    const uint8_t rt0 = raw[0] & 0x03;
    const bool has_xport = (rt0 == ROUTE_TYPE_TRANSPORT_FLOOD || rt0 == ROUTE_TYPE_TRANSPORT_DIRECT);
    int payload_start = 1 + (has_xport ? 4 : 0);
    if (payload_start < len) {
      uint8_t path_byte = raw[payload_start];
      uint8_t path_count = path_byte & 0x3F;
      uint8_t hash_size = ((path_byte >> 6) & 0x03) + 1;
      int payload_off = payload_start + 1 + path_count * hash_size;
      if (payload_off < len) dest = raw[payload_off];
    }
    char dbg[80];
    // ADV/GTX/GDT/ACK don't have a dest_hash — show "--" instead so the
    // operator isn't tricked into reading the first ack_crc byte as if
    // it were addressing.
    bool has_dest_hash = (ptype == 0x00 || ptype == 0x01 || ptype == 0x02 ||
                          ptype == 0x07 || ptype == 0x08);
    if (has_dest_hash) {
      snprintf(dbg, sizeof(dbg), "RX %s r=%u dst=%02x me=%02x L=%d s=%d",
               tname, (unsigned)route, (unsigned)dest, (unsigned)self_b0,
               len, (int)rssi);
    } else {
      snprintf(dbg, sizeof(dbg), "RX %s r=%u me=%02x L=%d s=%d",
               tname, (unsigned)route, (unsigned)self_b0,
               len, (int)rssi);
    }
    _ui->appendDiag(dbg);
  }
  // "Repeats heard": our originated flood TXT comes back when repeaters
  // re-broadcast it (identical payload, longer path). Fingerprint the payload
  // and bump the matching sent message's count. The fp ring only holds our own
  // recent sends, so other nodes' traffic can't false-match.
  if (len > 0 && isMsgFloodType((raw[0] >> 2) & 0x0F)) {
    const uint8_t rt  = raw[0] & 0x03;                      // route_type (PH_ROUTE_MASK)
    const bool has_xp = (rt == ROUTE_TYPE_TRANSPORT_FLOOD || // 4 transport-code bytes follow the
                         rt == ROUTE_TYPE_TRANSPORT_DIRECT); // header iff route is a TRANSPORT_* one
    const int  ps     = 1 + (has_xp ? 4 : 0);
    if (ps < len) {
      const uint8_t pb    = raw[ps];
      const uint8_t cnt_p = pb & 0x3F;
      const uint8_t hsz_p = (uint8_t)(((pb >> 6) & 0x03) + 1);
      const int     poff  = ps + 1 + cnt_p * hsz_p;
      if (poff < len) {
        // last path hop = the repeater whose re-flood our radio just heard
        const uint8_t* lasthop = (cnt_p >= 1) ? (raw + poff - hsz_p) : nullptr;
        if (uiCountEcho(fnv1a32(raw + poff, len - poff), lasthop, lasthop ? hsz_p : 0)) {
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
          // Echo of OUR OWN send: let this one RX-log frame through to BLE too.
          // The app's "Repeats heard" is computed exactly from these (issue #94)
          // and a few frames per send can't re-create the #46/#54 BLE flood.
          MultiTransportCompanionInterface::bleAllowNextRxLog();
#endif
        }
      }
    }
  }
#endif
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
  // Stock companion firmware pushes EVERY frame's RX log to the app, and phone apps
  // (MeshCore One) take a received message's path from it: without it they show
  // "flood". The full stream floods BLE on a busy mesh (#46/#54), so BLE keeps its
  // filter, but the first reception of each message this node can read now passes:
  // a DM addressed to us, or a channel post on one of our channels. Echoes of that
  // message, and everything else, still stay off BLE unless the app opts into all
  // of it ("ble.rxlog:1"). USB, TCP and WebSocket clients get every frame as before.
  if (len > 0 && _serial->isConnected() && !MultiTransportCompanionInterface::bleRxLogFirehose()) {
    const uint8_t rt2 = raw[0] & 0x03;
    const bool    xp2 = (rt2 == ROUTE_TYPE_TRANSPORT_FLOOD || rt2 == ROUTE_TYPE_TRANSPORT_DIRECT);
    const int     ps2 = 1 + (xp2 ? 4 : 0);
    if (ps2 < len) {
      const uint8_t plb2 = raw[ps2];
      const int     pay  = ps2 + 1 + (int)(plb2 & 0x3F) * (int)(((plb2 >> 6) & 0x03) + 1);
      const uint8_t pt2  = (raw[0] >> 2) & 0x0F;
      bool ours = false;
      if (pt2 == PAYLOAD_TYPE_TXT_MSG && pay + 2 <= len) {
        ours = raw[pay] == self_id.pub_key[0];                 // destination hash = us
      } else if (pt2 == PAYLOAD_TYPE_GRP_TXT && pay + 1 <= len) {
        mesh::GroupChannel ch[1];
        ours = searchChannelsByHash(&raw[pay], ch, 1) > 0;   // one of our channels
      }
      if (ours) {
        // Repeaters re-flood the same payload with a longer path: pass only the first.
        static uint32_t s_ble_msg_fp[8] = {0};
        static uint8_t  s_ble_msg_fp_next = 0;
        const uint32_t fp = fnv1a32(raw + pay, len - pay);
        bool seen = false;
        for (uint32_t f : s_ble_msg_fp) if (f == fp) { seen = true; break; }
        // #1042: a copy that came by a new path also reaches the app (at most
        // RX_ALT_PATHS per message), so it can list every path as stock firmware's
        // apps do; identical repeats stay off Bluetooth.
        if (seen && rx_alt_new) MultiTransportCompanionInterface::bleAllowNextRxLog();
        if (!seen) {
          s_ble_msg_fp[s_ble_msg_fp_next] = fp;
          s_ble_msg_fp_next = (uint8_t)((s_ble_msg_fp_next + 1) % 8);
          MultiTransportCompanionInterface::bleAllowNextRxLog();
        }
      }
    }
  }
#endif
  if (len + 3 <= MAX_FRAME_SIZE) {
    int i = 0;
    out_frame[i++] = PUSH_CODE_LOG_RX_DATA;
    out_frame[i++] = (int8_t)(snr * 4);
    out_frame[i++] = (int8_t)(rssi);
    memcpy(&out_frame[i], raw, len);
    i += len;

    // Do not add RX log to the sync history ring — it would evict chat/channel messages
    // (e.g. overnight traffic causes late-connecting BLE client to miss messages). Push live only.
    if (_serial->isConnected()) {
      _serial->writeFrameToAll(out_frame, i);
    }
  }
}

// ---- Advertised-position displacement (#399) --------------------------------
// Broadcast a position that is near where you are without being where you live.
// Applied ONLY to our own adverts: the map, the GPS page and anything local keep
// the true fix, because the point is to tell other people less, not to lie to
// yourself.
//
// The displacement is DERIVED FROM THE NODE IDENTITY, so it is the same offset
// every time rather than a fresh random one per advert. That distinction is the
// whole feature: re-rolling per advert would scatter points around the true
// position, and anyone averaging a night of them would recover the centre
// exactly. A fixed displacement instead looks like a node that simply sits
// somewhere else, which is what a manually-set location already looks like.
void MyMesh::advertPosition(double& lat, double& lon) const {
#if defined(ESP32) && !defined(WADA_NODE)   // wadamesh-node has no touch prefs (no location fuzz)
  const uint16_t r = touchPrefsGetGpsFuzzM();
  if (r == 0 || (lat == 0 && lon == 0)) return;
  // Bearing and distance are derived from the public key AND the chosen radius,
  // so each setting gets its own unrelated direction.
  //
  // Keying on the identity alone was a real weakness, spotted by jesshampshire
  // on #399: the bearing was then the same at every radius, so switching from
  // 100 m to 1 km moved the reported point further along the SAME ray from the
  // true position. Anyone who saw both could intersect them and recover the
  // exact location, which is precisely what this setting exists to prevent.
  // Folding the radius in means changing it lands somewhere unrelated instead.
  //
  // Still deterministic rather than random per advert, which is the other half
  // of the design: a fresh offset each time would scatter points around the true
  // position and averaging a night of them would recover the centre.
  uint32_t h = 2166136261u;                       // FNV-1a over the key + radius
  for (int i = 0; i < PUB_KEY_SIZE; ++i) { h ^= self_id.pub_key[i]; h *= 16777619u; }
  h ^= (uint32_t)r;         h *= 16777619u;
  h ^= (uint32_t)(r >> 8);  h *= 16777619u;
  const double bearing = ((double)(h & 0xFFFFu) / 65536.0) * 2.0 * 3.14159265358979;
  // Distance kept in the upper half of the radius: an offset that can land near
  // zero would sometimes publish a position barely displaced at all.
  const double dist    = (0.5 + ((double)((h >> 16) & 0xFFFFu) / 131072.0)) * (double)r;
  const double dlat    = (dist * cos(bearing)) / 111320.0;
  double coslat = cos(lat * 3.14159265358979 / 180.0);
  if (coslat < 0.01) coslat = 0.01;                             // near the poles
  const double dlon    = (dist * sin(bearing)) / (111320.0 * coslat);
  lat += dlat;
  lon += dlon;
#else
  (void)lat; (void)lon;
#endif
}

void MyMesh::uiExportBackup(Print& out, double node_lat, double node_lon) {
  static const char* HX = "0123456789abcdef";
  auto hex = [&](const uint8_t* d, int n) {
    for (int i = 0; i < n; ++i) { out.write(HX[d[i] >> 4]); out.write(HX[d[i] & 0xF]); }
  };
  auto esc = [&](const char* s) {
    for (; s && *s; ++s) {
      char c = *s;
      if (c == '"' || c == '\\') { out.write('\\'); out.write((uint8_t)c); }
      else if (c == '\n') out.print("\\n");
      else if (c == '\r') out.print("\\r");
      else if (c == '\t') out.print("\\t");
      else if ((uint8_t)c < 0x20) { char b[8]; snprintf(b, sizeof b, "\\u%04x", (unsigned)(uint8_t)c); out.print(b); }
      else out.write((uint8_t)c);
    }
  };
  NodePrefs* p = getNodePrefs();
  uint8_t prv[64]; self_id.writeTo(prv, 64);

  out.print("{\n  \"name\": \""); esc(p ? p->node_name : ""); out.print("\",\n");
  out.print("  \"public_key\": \""); hex(self_id.pub_key, 32); out.print("\",\n");
  out.print("  \"private_key\": \""); hex(prv, 64); out.print("\",\n");
  if (p) {
    char l[176];
    snprintf(l, sizeof l,
      "  \"radio_settings\": {\"frequency\": %.4f, \"bandwidth\": %.1f, \"spreading_factor\": %u, \"coding_rate\": %u, \"tx_power\": %d},\n",
      (double)p->freq, (double)p->bw, (unsigned)p->sf, (unsigned)p->cr, (int)p->tx_power_dbm);
    out.print(l);
  }
  {
    char l[96];
    snprintf(l, sizeof l,
      "  \"position_settings\": {\"latitude\": %.6f, \"longitude\": %.6f},\n",
      node_lat, node_lon);
    out.print(l);
  }
  // Match the stock app's shape exactly (it always emits these two as null).
  out.print("  \"other_settings\": null,\n");
  out.print("  \"auto_add_settings\": null,\n");
  // Everything else a restore needs, in a block of our own so the fields the stock
  // app reads keep exactly its shape. Without this, the radio's duty-cycle limit
  // (airtime factor), the region scope, the auto-add rules, advert/telemetry
  // policy and GPS settings were silently dropped: a restored node came back on
  // the right frequency but transmitting on an unlimited duty cycle, unscoped, and
  // auto-adding everything. Also carried: RX delay, buzzer quiet, client repeat, the
  // BLE pairing PIN and the location-privacy radius.
  if (p) {
    char l[256];
    snprintf(l, sizeof l,
      "  \"wadamesh_settings\": {\"version\": 1, \"airtime_factor\": %.3f, \"rx_boosted_gain\": %u, "
      "\"multi_acks\": %u, \"manual_add_contacts\": %u, \"autoadd_config\": %u, \"autoadd_max_hops\": %u, ",
      (double)p->airtime_factor, (unsigned)p->rx_boosted_gain, (unsigned)p->multi_acks,
      (unsigned)p->manual_add_contacts, (unsigned)p->autoadd_config, (unsigned)p->autoadd_max_hops);
    out.print(l);
    snprintf(l, sizeof l,
      "\"advert_loc_policy\": %u, \"telemetry_mode_base\": %u, \"telemetry_mode_loc\": %u, "
      "\"telemetry_mode_env\": %u, \"gps_enabled\": %u, \"gps_interval\": %lu, \"path_hash_mode\": %u, ",
      (unsigned)p->advert_loc_policy, (unsigned)p->telemetry_mode_base, (unsigned)p->telemetry_mode_loc,
      (unsigned)p->telemetry_mode_env, (unsigned)p->gps_enabled, (unsigned long)p->gps_interval,
      (unsigned)p->path_hash_mode);
    out.print(l);
    snprintf(l, sizeof l,
      "\"rx_delay_base\": %.3f, \"buzzer_quiet\": %u, \"client_repeat\": %u, \"ble_pin\": %lu, ",
      (double)p->rx_delay_base, (unsigned)p->buzzer_quiet, (unsigned)p->client_repeat,
      (unsigned long)p->ble_pin);
    out.print(l);
#if defined(ESP32) && defined(HAS_TOUCH_UI)
    // Location privacy radius: the shifted position others see (Settings > GPS).
    snprintf(l, sizeof l, "\"gps_fuzz_m\": %u, ", (unsigned)touchPrefsGetGpsFuzzM());
    out.print(l);
#endif
    // region_scope is the block's LAST field: it is the one string, opened here and
    // closed with the block. (Anything printed between its opening quote and the
    // closing one lands inside the string and breaks the file's JSON.)
    out.print("\"region_scope\": \"");
#if defined(ESP32) && defined(HAS_TOUCH_UI)
    char region[TOUCH_REGION_SCOPE_MAXLEN] = {0};
    touchPrefsGetRegionScope(region, sizeof(region));
    esc(region);
#endif
    out.print("\"},\n");
  }
#if defined(ESP32) && defined(HAS_TOUCH_UI)
  // Screen and app preferences (display, sounds, keyboard, map, notifications, quick
  // replies, favourites/ignores, channel mute/emoji/scope, repeater passwords, saved
  // Wi-Fi networks) plus the active Wi-Fi connection. See touchPrefsBackupExport for
  // what is deliberately left on the unit.
  out.print("  \"app_settings\": {\"version\": 1,\n");
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
  {
    char ssid[65] = {0}, pwd[65] = {0};
    wifiConfigGetSsid(ssid, sizeof ssid);
    wifiConfigGetPwd(pwd, sizeof pwd);
    out.print("    \"wifi\": {\"ssid\": \""); esc(ssid);
    out.print("\", \"password\": \""); esc(pwd);
    char l[96];
    snprintf(l, sizeof l, "\", \"radio\": %u, \"ble\": %u, \"chosen\": %u},\n",
             (unsigned)wifiConfigGetRadioEnabled(), (unsigned)wifiConfigGetBleEnabled(),
             (unsigned)wifiConfigGetWifiChosen());
    out.print(l);
  }
#endif
  out.print("    \"prefs\": ");
  touchPrefsBackupExport(out);
  out.print("\n  },\n");
#endif
  out.print("  \"channels\": [");
  bool first = true;
#ifdef MAX_GROUP_CHANNELS
  for (int i = 0; i < MAX_GROUP_CHANNELS; ++i) {
    ChannelDetails cd{};
    if (!getChannel(i, cd) || cd.name[0] == '\0') continue;
    out.print(first ? "\n    {\"name\": \"" : ",\n    {\"name\": \"");
    first = false;
    esc(cd.name);
    out.print("\", \"secret\": \""); hex(cd.channel.secret, 16); out.print("\"}");
  }
#endif
  out.print(first ? "],\n" : "\n  ],\n");
  out.print("  \"contacts\": [");
  first = true;
  uint32_t nc = getNumContacts();
  for (uint32_t i = 0; i < nc; ++i) {
    ContactInfo c;
    if (!getContactByIdx(i, c)) continue;
    char l[224];
    out.print(first ? "\n    {\"type\": " : ",\n    {\"type\": ");
    first = false;
    snprintf(l, sizeof l, "%u, \"name\": \"", (unsigned)c.type); out.print(l);
    esc(c.name);
    out.print("\", \"custom_name\": null, \"public_key\": \""); hex(c.id.pub_key, 32);
    snprintf(l, sizeof l,
      "\", \"flags\": %u, \"latitude\": \"%.6f\", \"longitude\": \"%.6f\", \"last_advert\": %lu, \"last_modified\": %lu, \"out_path\": null}",
      (unsigned)c.flags, (double)c.gps_lat / 1e6, (double)c.gps_lon / 1e6,
      (unsigned long)c.last_advert_timestamp, (unsigned long)c.lastmod);
    out.print(l);
  }
  out.print(first ? "]\n}\n" : "\n  ]\n}\n");
}

static uint8_t mc_hexNib(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return 0;
}
static int mc_hexToBytes(const char* hex, uint8_t* out, int max_bytes) {
  int n = 0;
  while (hex && hex[0] && hex[1] && n < max_bytes) { out[n++] = (mc_hexNib(hex[0]) << 4) | mc_hexNib(hex[1]); hex += 2; }
  return n;
}

bool MyMesh::uiImportBackup(Stream& in, uint8_t sections,
                            bool replace_channels, bool replace_contacts,
                            int* out_channels, int* out_contacts, bool* out_saved) {
  (void)replace_channels;
  if (out_channels) *out_channels = 0;
  if (out_contacts) *out_contacts = 0;
  if (out_saved) *out_saved = true;
  // PSRAM-backed doc so a big backup (60 KB+) doesn't exhaust internal RAM.
  struct PsAlloc : ArduinoJson::Allocator {
    void* allocate(size_t n) override { void* p = heap_caps_malloc(n, MALLOC_CAP_SPIRAM); return p ? p : malloc(n); }
    void deallocate(void* p) override { heap_caps_free(p); }
    void* reallocate(void* p, size_t n) override { void* q = heap_caps_realloc(p, n, MALLOC_CAP_SPIRAM); return q ? q : realloc(p, n); }
  } alloc;
  JsonDocument doc(&alloc);
  // The serial line says why, for a report: a file that parses on a computer but not here (#822).
  const DeserializationError parse_err = deserializeJson(doc, in);
  if (parse_err) { Serial.printf("[BACKUP] import failed: %s\n", parse_err.c_str()); return false; }
  JsonObjectConst root = doc.as<JsonObjectConst>();
  if (root.isNull()) { Serial.println("[BACKUP] import failed: not a JSON object"); return false; }

  bool prefs_dirty = false;
  if (sections & 0x01) {  // identity: name + private key
    const char* nm = root["name"].as<const char*>();
    if (nm && nm[0]) { strncpy(_prefs.node_name, nm, sizeof(_prefs.node_name) - 1); _prefs.node_name[sizeof(_prefs.node_name) - 1] = 0; prefs_dirty = true; }
    const char* pk = root["private_key"].as<const char*>();
    if (pk && strlen(pk) >= 128) {
      uint8_t prv[64]; mc_hexToBytes(pk, prv, 64);
      // A valid key that fails to save means the store is unwritable; channels and contacts
      // live on the same filesystem and are lost with it.
      if (!uiImportPrivKey(prv) && mesh::LocalIdentity::validatePrivateKey(prv) && out_saved) *out_saved = false;
    }
  }
  if (sections & 0x02) {  // radio
    JsonObjectConst r = root["radio_settings"].as<JsonObjectConst>();
    if (!r.isNull()) {
      if (!r["frequency"].isNull())        { _prefs.freq = r["frequency"].as<float>(); prefs_dirty = true; }
      if (!r["bandwidth"].isNull())        { _prefs.bw = r["bandwidth"].as<float>(); prefs_dirty = true; }
      if (!r["spreading_factor"].isNull()) { _prefs.sf = (uint8_t)r["spreading_factor"].as<int>(); prefs_dirty = true; }
      if (!r["coding_rate"].isNull())      { _prefs.cr = (uint8_t)r["coding_rate"].as<int>(); prefs_dirty = true; }
      if (!r["tx_power"].isNull())         { _prefs.tx_power_dbm = (int8_t)r["tx_power"].as<int>(); prefs_dirty = true; }
    }
  }
  if (sections & 0x02) {  // radio + mesh behaviour exported by wadamesh (absent in stock-app files)
    JsonObjectConst w = root["wadamesh_settings"].as<JsonObjectConst>();
    if (!w.isNull()) {
      auto u8 = [&](const char* k, uint8_t& dst, int max_v) {
        if (w[k].isNull()) return;
        const int v = w[k].as<int>();
        if (v >= 0 && v <= max_v) { dst = (uint8_t)v; prefs_dirty = true; }
      };
      if (!w["airtime_factor"].isNull()) {
        const float af = w["airtime_factor"].as<float>();
        if (af >= 0.0f && af <= 9.0f) { _prefs.airtime_factor = af; prefs_dirty = true; }
      }
      u8("rx_boosted_gain", _prefs.rx_boosted_gain, 1);
      u8("multi_acks", _prefs.multi_acks, 255);
      u8("manual_add_contacts", _prefs.manual_add_contacts, 255);
      u8("autoadd_config", _prefs.autoadd_config, 255);
      u8("autoadd_max_hops", _prefs.autoadd_max_hops, 64);
      u8("advert_loc_policy", _prefs.advert_loc_policy, 255);
      u8("telemetry_mode_base", _prefs.telemetry_mode_base, 255);
      u8("telemetry_mode_loc", _prefs.telemetry_mode_loc, 255);
      u8("telemetry_mode_env", _prefs.telemetry_mode_env, 255);
      u8("gps_enabled", _prefs.gps_enabled, 1);
      u8("path_hash_mode", _prefs.path_hash_mode, 255);
      if (!w["gps_interval"].isNull()) { _prefs.gps_interval = w["gps_interval"].as<uint32_t>(); prefs_dirty = true; }
      u8("buzzer_quiet", _prefs.buzzer_quiet, 1);
      u8("client_repeat", _prefs.client_repeat, 255);
      if (!w["rx_delay_base"].isNull()) {
        const float rd = w["rx_delay_base"].as<float>();
        if (rd >= 0.0f && rd <= 20.0f) { _prefs.rx_delay_base = rd; prefs_dirty = true; }
      }
      if (!w["ble_pin"].isNull()) {
        // Any six-digit code the Bluetooth page accepts (a leading 0 stores below 100000).
        const uint32_t pin = w["ble_pin"].as<uint32_t>();
        if (pin <= 999999) { _prefs.ble_pin = pin; prefs_dirty = true; }
      }
#if defined(ESP32) && defined(HAS_TOUCH_UI)
      if (!w["gps_fuzz_m"].isNull()) {
        const uint32_t fz = w["gps_fuzz_m"].as<uint32_t>();
        // Only the radii the Location privacy row offers (Exact / 100 m / 250 m / 1 km).
        if (fz == 0 || fz == 100 || fz == 250 || fz == 1000) touchPrefsSetGpsFuzzM((uint16_t)fz);
      }
#endif
      const char* region = w["region_scope"].as<const char*>();
      if (region) {
        // setDefaultFloodScope saves prefs itself; the flag below covers the rest.
        setDefaultFloodScope(region);
#if defined(ESP32) && defined(HAS_TOUCH_UI)
        touchPrefsSetRegionScope(region);
#endif
        if (region[0]) _region_reg.ensureRegion(region);
      }
    }
  }
  if (sections & 0x04) {  // position
    JsonObjectConst ps = root["position_settings"].as<JsonObjectConst>();
    if (!ps.isNull()) {
      if (!ps["latitude"].isNull())  { sensors.node_lat = ps["latitude"].as<double>(); prefs_dirty = true; }
      if (!ps["longitude"].isNull()) { sensors.node_lon = ps["longitude"].as<double>(); prefs_dirty = true; }
    }
  }
  if (prefs_dirty && !savePrefsOk() && out_saved) *out_saved = false;

  int nch = 0;
  if (sections & 0x08) {  // channels (overwrite from slot 0)
    JsonArrayConst ch = root["channels"].as<JsonArrayConst>();
    if (!ch.isNull()) {
      int idx = 0;
      for (JsonVariantConst ev : ch) {
        JsonObjectConst e = ev.as<JsonObjectConst>();
        const char* nm = e["name"].as<const char*>();
        const char* sec = e["secret"].as<const char*>();
        if (!nm || !sec || strlen(sec) < 32) { idx++; continue; }
#ifdef MAX_GROUP_CHANNELS
        if (idx >= MAX_GROUP_CHANNELS) break;
#endif
        ChannelDetails cd{};
        strncpy(cd.name, nm, sizeof(cd.name) - 1);
        mc_hexToBytes(sec, cd.channel.secret, 16);
        if (setChannel((uint8_t)idx, cd)) nch++;
        idx++;
      }
      saveChannels();
    }
  }
  int nco = 0;
  if (sections & 0x10) {  // contacts
    JsonArrayConst co = root["contacts"].as<JsonArrayConst>();
    if (!co.isNull()) {
      if (replace_contacts) resetContacts();
      for (JsonVariantConst ev : co) {
        JsonObjectConst e = ev.as<JsonObjectConst>();
        const char* pk = e["public_key"].as<const char*>();
        if (!pk || strlen(pk) < 64) continue;
        uint8_t pub[32]; mc_hexToBytes(pk, pub, 32);
        const char* cn = e["custom_name"].as<const char*>();
        const char* nm = (cn && cn[0]) ? cn : e["name"].as<const char*>();
        double lat = 0, lon = 0;
        const char* la = e["latitude"].as<const char*>(); if (la) lat = atof(la);
        const char* lo = e["longitude"].as<const char*>(); if (lo) lon = atof(lo);
        if (uiAddContactFromBackup(pub, nm, e["type"].as<uint8_t>(), e["flags"].as<uint8_t>(),
                                   (int32_t)(lat * 1e6), (int32_t)(lon * 1e6),
                                   e["last_advert"].as<uint32_t>(), e["last_modified"].as<uint32_t>())) nco++;
      }
      saveContacts();
    }
  }
#if defined(ESP32) && defined(HAS_TOUCH_UI)
  if (sections & 0x20) {  // screen and app preferences (absent in stock-app files)
    JsonObjectConst app = root["app_settings"].as<JsonObjectConst>();
    if (!app.isNull()) {
      for (JsonVariantConst ev : app["prefs"].as<JsonArrayConst>()) {
        JsonArrayConst e = ev.as<JsonArrayConst>();
        const char* key = e[0].as<const char*>();
        const char* type = e[1].as<const char*>();
        const char* val = e[2].as<const char*>();
        if (key && type && type[0] && !type[1] && val) touchPrefsBackupRestore(key, type[0], val);
      }
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
      JsonObjectConst wf = app["wifi"].as<JsonObjectConst>();
      if (!wf.isNull()) {
        const char* ssid = wf["ssid"].as<const char*>();
        const char* pwd = wf["password"].as<const char*>();
        if (ssid) wifiConfigSetSsid(ssid);
        if (pwd) wifiConfigSetPwd(pwd);
        if (!wf["radio"].isNull())  wifiConfigSetRadioEnabled(wf["radio"].as<int>() != 0);
        if (!wf["ble"].isNull())    wifiConfigSetBleEnabled(wf["ble"].as<int>() != 0);
        if (!wf["chosen"].isNull()) wifiConfigSetWifiChosen(wf["chosen"].as<int>() != 0);
      }
#endif
    }
  }
#endif
  if (out_channels) *out_channels = nch;
  if (out_contacts) *out_contacts = nco;
  return true;
}

bool MyMesh::isAutoAddEnabled() const {
  return (_prefs.manual_add_contacts & 1) == 0;
}

bool MyMesh::shouldAutoAddContactType(uint8_t contact_type) const {
  // Manual-add OFF: auto-add every type.
  if ((_prefs.manual_add_contacts & 1) == 0) {
    return true;
  }

  // Manual-add ON: honor each type's autoadd_config bit. Chat/person peers are
  // included now — they used to be force-added here unconditionally, which made
  // the UI's "auto-add chats" toggle a no-op and surprised users who'd turned
  // auto-add off (person adverts still landed straight in Contacts). With the
  // chat bit off they now go to the Discovered/"Found" list to be added by hand.
  //
  // Trade-off: decoding a sender's DM needs their pub key, which only arrives in
  // their advert — so a brand-new sender's *first* DM can't be decoded until
  // they're added. Add them from Found first, or turn the "auto-add chats"
  // toggle back on if you want strangers' messages to land automatically.
  // (A future enhancement can auto-add a sender the moment a DM from them
  // actually decodes, keeping Found clean while not dropping cold DMs.)
  uint8_t type_bit = 0;
  switch (contact_type) {
    case ADV_TYPE_CHAT:
      type_bit = AUTO_ADD_CHAT;
      break;
    case ADV_TYPE_REPEATER:
      type_bit = AUTO_ADD_REPEATER;
      break;
    case ADV_TYPE_ROOM:
      type_bit = AUTO_ADD_ROOM_SERVER;
      break;
    case ADV_TYPE_SENSOR:
      type_bit = AUTO_ADD_SENSOR;
      break;
    default:
      return false;  // Unknown type, don't auto-add
  }

  return (_prefs.autoadd_config & type_bit) != 0;
}

bool MyMesh::shouldOverwriteWhenFull() const {
  return (_prefs.autoadd_config & AUTO_ADD_OVERWRITE_OLDEST) != 0;
}

// Drained from loop(), one blob per tick and never faster than every 500 ms, so a
// burst of evictions (a busy mesh against a full contact table is a steady stream
// of them) cannot chain garbage-collection passes back to back. The guard is the
// same one saveContacts uses: a GC pass here starves the idle task, and without it
// the watchdog turns a stall into a reboot.
void MyMesh::drainPendingBlobDeletes() {
  if (_pending_del_n == 0) return;
  uint32_t now = millis();
  if (_next_pending_del_at != 0 && (int32_t)(now - _next_pending_del_at) < 0) return;
  _next_pending_del_at = now + 500;

  uint8_t key[PUB_KEY_SIZE];
  memcpy(key, _pending_del[0], PUB_KEY_SIZE);
  if (--_pending_del_n > 0) {
    memmove(_pending_del[0], _pending_del[1], (size_t)_pending_del_n * PUB_KEY_SIZE);
  }
  WdtHeavyGuard _wdt;
  _store->deleteBlobByKey(key, PUB_KEY_SIZE);
}

void MyMesh::onContactOverwrite(const uint8_t* pub_key) {
  // QUEUE the blob delete, never do it here (#222). This runs from the
  // advert-receive path when the contact table is full, and on a Heltec V4 the
  // store is internal SPIFFS: an unlink can trigger garbage collection, and
  // SPIFFS GC suspends the flash cache, which stalls BOTH cores. The device
  // froze solid for the duration — Bluetooth and TCP dropped, the screen would
  // not wake — every single time a new contact evicted the oldest, and it got
  // worse the fuller the volume (reports at ~350, ~600 and ~2000 contacts).
  // Draining from loop() instead keeps it out of packet handling and rate-caps
  // it, so a burst of evictions cannot chain GC passes back to back.
  if (_pending_del_n < PENDING_DEL_MAX) {
    memcpy(_pending_del[_pending_del_n++], pub_key, PUB_KEY_SIZE);
  } else {
    // Overflow orphans the blob for good — no other path deletes it — so it is not the
    // "harmless" case the first cut of this assumed. Count it so a device that is
    // actually hitting the wall can say so instead of silently leaking flash.
    if (_orphaned_blobs < 0xFFFF) _orphaned_blobs++;
  }
  if (_serial && _serial->isConnected()) {
    out_frame[0] = PUSH_CODE_CONTACT_DELETED;
    memcpy(&out_frame[1], pub_key, PUB_KEY_SIZE);
    _serial->writeFrameToAll(out_frame, 1 + PUB_KEY_SIZE);
  }
}

void MyMesh::onContactsFull() {
  if (_serial && _serial->isConnected()) {
    out_frame[0] = PUSH_CODE_CONTACTS_FULL;
    _serial->writeFrameToAll(out_frame, 1);
  }
}

#if defined(ESP32)
static uint32_t peerClockQuorumIdFromPubKey(const uint8_t* pub_key) {
  if (!pub_key) return 0;
  uint32_t id = (uint32_t)pub_key[0] |
                ((uint32_t)pub_key[1] << 8) |
                ((uint32_t)pub_key[2] << 16) |
                ((uint32_t)pub_key[3] << 24);
  return id == 0 ? 1u : id;
}

#endif

void MyMesh::onDiscoveredContact(ContactInfo &contact, bool is_new, uint8_t path_len, const uint8_t* path) {
  // An unsynced clock (Seed, or a stale Floor) may follow a signed advert's timestamp, but
  // only once a second, different key agrees (ClockFloorRTC::adoptMeshPeerTime, #835).
#if defined(ESP32)
  rtc_clock.adoptMeshPeerTime(contact.last_advert_timestamp,
                              peerClockQuorumIdFromPubKey(contact.id.pub_key));
#endif
  if (_serial->isConnected()) {
    if (is_new) {
      writeContactRespFrame(PUSH_CODE_NEW_ADVERT, contact, true);
    } else {
      out_frame[0] = PUSH_CODE_ADVERT;
      memcpy(&out_frame[1], contact.id.pub_key, PUB_KEY_SIZE);
      _serial->writeFrameToAll(out_frame, 1 + PUB_KEY_SIZE);
    }
  }
  // Add the accepted named advert to the session-local recent-heard cache.
  // A monotonic sequence, not the remote advert timestamp or local RTC, defines
  // order so an unset/adjusted clock cannot make a fresh node look stale.
  // path_len is the packed byte (hop count in the low 6 bits, hash size above),
  // not a byte count. Comparing it to the buffer size rejected every advert that
  // came over 2- or 3-byte path hashes (0x41 and up), so those nodes never made
  // the recently-heard table at all.
  if (mesh::Packet::isValidPathLen(path_len) && (path_len == 0 || path)) {
    const uint32_t recv_timestamp = getRTCClock()->getCurrentTime();
#if defined(ESP32)
    portENTER_CRITICAL(&advert_paths_mux);
#endif
    int found = -1, free_slot = -1, oldest_slot = 0;
    uint32_t oldest_seq = UINT32_MAX;
    for (int i = 0; i < ADVERT_PATH_TABLE_SIZE; i++) {
      if (advert_paths[i].used &&
          memcmp(advert_paths[i].pubkey_prefix, contact.id.pub_key,
                 sizeof(AdvertPath::pubkey_prefix)) == 0) {
        found = i;
        break;
      }
      if (!advert_paths[i].used && free_slot < 0) free_slot = i;
      if (advert_paths[i].used && advert_paths[i].recv_seq < oldest_seq) {
        oldest_seq = advert_paths[i].recv_seq;
        oldest_slot = i;
      }
    }
    AdvertPath* p = &advert_paths[found >= 0 ? found : (free_slot >= 0 ? free_slot : oldest_slot)];
    memcpy(p->pubkey_prefix, contact.id.pub_key, sizeof(p->pubkey_prefix));
    // contact.name is from an over-the-air advert and may fill its 32-byte field
    // with no NUL terminator; an unbounded strcpy would then run past p->name and
    // corrupt the advert_paths table (garbled "Found"/recently-heard entries).
    strncpy(p->name, contact.name, sizeof(p->name) - 1);
    p->name[sizeof(p->name) - 1] = '\0';
    p->recv_timestamp = recv_timestamp;
    if (++advert_recv_seq == 0) ++advert_recv_seq;
    p->recv_seq = advert_recv_seq;
    p->type = contact.type;
    p->used = true;
    p->path_len = path_len;
    if (path_len) mesh::Packet::writePath(p->path, path, path_len);
#if defined(ESP32)
    portEXIT_CRITICAL(&advert_paths_mux);
#endif
  }

#ifdef DISPLAY_CLASS
  // Notify the touch UI whether or not a companion app is connected. This used to
  // fire only in the standalone (else) branch, so a contact discovered while the
  // phone app was attached over BLE gave the device's OWN screen no indication and
  // never refreshed its Contacts list (issue #73). notify() flags the list dirty so
  // UITask::loop rebuilds it when the Contacts tab is showing.
  if (_ui) _ui->notify(UIEventType::newContactMessage);
  // Mirror to the touch UI's Discovered store so the user can browse pending
  // adverts and manually add nodes to contacts[] (used when auto-add is off
  // or contacts[] is full). `is_new=true` here means the contact is NOT yet
  // in contacts[]; `is_new=false` means it's a refresh of an existing one.
  if (_ui) _ui->discoveredContact(contact, is_new, path_len);
#endif

  if (!is_new) dirty_contacts_expiry = futureMillis(LAZY_CONTACTS_WRITE_DELAY); // only schedule lazy write for contacts that are in contacts[]
}

static int sort_by_recent(const void *a, const void *b) {
  const RecentlyHeardName* x = static_cast<const RecentlyHeardName*>(a);
  const RecentlyHeardName* y = static_cast<const RecentlyHeardName*>(b);
  if (x->recv_seq == y->recv_seq) return memcmp(x->pubkey_prefix, y->pubkey_prefix, sizeof(x->pubkey_prefix));
  return (int32_t)(x->recv_seq - y->recv_seq) > 0 ? -1 : 1;
}

int MyMesh::getRecentlyHeard(RecentlyHeardName dest[], int max_num) {
  if (!dest || max_num <= 0) return 0;
  RecentlyHeardName snapshot[ADVERT_PATH_TABLE_SIZE];
  int count = 0;
#if defined(ESP32)
  portENTER_CRITICAL(&advert_paths_mux);
#endif
  for (int i = 0; i < ADVERT_PATH_TABLE_SIZE; i++) {
    const AdvertPath& p = advert_paths[i];
    if (!p.used || !p.name[0]) continue;
    RecentlyHeardName& out = snapshot[count++];
    memcpy(out.pubkey_prefix, p.pubkey_prefix, sizeof(out.pubkey_prefix));
    memcpy(out.name, p.name, sizeof(out.name));
    out.name[sizeof(out.name) - 1] = '\0';
    out.recv_seq = p.recv_seq;
    out.type = p.type;
  }
#if defined(ESP32)
  portEXIT_CRITICAL(&advert_paths_mux);
#endif
  qsort(snapshot, count, sizeof(snapshot[0]), sort_by_recent);
  if (max_num > count) max_num = count;
  memcpy(dest, snapshot, (size_t)max_num * sizeof(dest[0]));
  return max_num;
}

bool MyMesh::getAdvertPath(const uint8_t* pubkey_prefix, int prefix_len, uint8_t& path_len,
                           uint8_t* path, size_t path_cap) {
  if (!pubkey_prefix || prefix_len <= 0) return false;
  if (prefix_len > (int)sizeof(AdvertPath::pubkey_prefix)) prefix_len = sizeof(AdvertPath::pubkey_prefix);
  bool found = false;
#if defined(ESP32)
  portENTER_CRITICAL(&advert_paths_mux);
#endif
  for (int i = 0; i < ADVERT_PATH_TABLE_SIZE; i++) {
    const AdvertPath& p = advert_paths[i];
    if (!p.used || memcmp(p.pubkey_prefix, pubkey_prefix, (size_t)prefix_len) != 0) continue;
    const size_t bytes = (size_t)(p.path_len & 63) * (size_t)((p.path_len >> 6) + 1);
    if (bytes > path_cap || bytes > sizeof(p.path) || (bytes && !path)) break;
    path_len = p.path_len;
    if (bytes) memcpy(path, p.path, bytes);
    found = true;
    break;
  }
#if defined(ESP32)
  portEXIT_CRITICAL(&advert_paths_mux);
#endif
  return found;
}

void MyMesh::onContactPathUpdated(const ContactInfo &contact) {
  out_frame[0] = PUSH_CODE_PATH_UPDATED;
  memcpy(&out_frame[1], contact.id.pub_key, PUB_KEY_SIZE);
  _serial->writeFrameToAll(out_frame, 1 + PUB_KEY_SIZE); // NOTE: app may not be connected

  dirty_contacts_expiry = futureMillis(LAZY_CONTACTS_WRITE_DELAY);
}

void MyMesh::clearExpectedAck(AckTableEntry& entry, bool cancel_retry) {
  if (cancel_retry) companionRetryCancelKey(entry.retry_key);
  memset(&entry, 0, sizeof(entry));
}

MyMesh::AckTableEntry* MyMesh::findPendingTextMessage(
    const uint8_t text_fingerprint[MAX_HASH_SIZE]) {
  if (!text_fingerprint) return nullptr;
  for (int i = 0; i < EXPECTED_ACK_TABLE_SIZE; i++) {
    AckTableEntry& entry = expected_ack_table[i];
    if (CompanionRetryPolicy::shouldReplacePendingText(
            entry.ack, entry.text_fingerprint, text_fingerprint, MAX_HASH_SIZE)) {
      return &entry;
    }
  }
  return nullptr;
}

void MyMesh::uiRegisterExpectedAck(uint32_t expected_ack, const uint8_t pub_key[32]) {
  if (expected_ack == 0 || !pub_key) return;

  // Transport retries of the same command frame reuse the ACK. Do not create
  // another table entry or disturb the packet's existing retry ownership.
  for (int i = 0; i < EXPECTED_ACK_TABLE_SIZE; i++) {
    if (expected_ack_table[i].ack == expected_ack) {
      _last_plain_tx_meta_valid = false;
      return;
    }
  }

  ContactInfo* contact = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
  if (!contact) {
    _last_plain_tx_meta_valid = false;
    return;
  }

  const bool has_send_meta = _last_plain_tx_meta_valid
      && _last_plain_tx_ack == expected_ack;
  AckTableEntry* replacement = has_send_meta
      ? findPendingTextMessage(_last_plain_tx_fingerprint)
      : nullptr;

  AckTableEntry* entry;
  if (replacement) {
    // Only the same recipient+text supersedes an older pending message.
    // Unrelated messages retain both their ACK record and retry train.
    clearExpectedAck(*replacement, true);
    entry = replacement;
  } else {
    entry = &expected_ack_table[next_ack_idx];
    // Circular-table eviction is bookkeeping only: do not cancel an unrelated
    // message's lower-level retries merely because its ACK slot is reused.
    clearExpectedAck(*entry, false);
    next_ack_idx = (next_ack_idx + 1) % EXPECTED_ACK_TABLE_SIZE;
  }

  entry->msg_sent = _ms->getMillis();
  entry->ack = expected_ack;
  entry->contact = contact;
  if (has_send_meta) {
    memcpy(entry->text_fingerprint, _last_plain_tx_fingerprint,
           sizeof(entry->text_fingerprint));
    memcpy(entry->retry_key, _last_plain_tx_retry_key,
           sizeof(entry->retry_key));
  }
  _last_plain_tx_meta_valid = false;
}

ContactInfo*  MyMesh::processAck(const uint8_t *data) {
#if defined(DISPLAY_CLASS)
  // Diag: log every processAck call so we can see whether the ACK matching
  // pipeline gets reached after the radio surface dispatches an ACK frame.
  if (_ui) {
    uint32_t in_ack = 0;
    memcpy(&in_ack, data, 4);
    char dbg[64];
    snprintf(dbg, sizeof(dbg), "procACK %08lx", (unsigned long)in_ack);
    _ui->appendDiag(dbg);
  }
#endif
  // see if matches any in a table
  for (int i = 0; i < EXPECTED_ACK_TABLE_SIZE; i++) {
    if (CompanionRetryPolicy::ackMatches(expected_ack_table[i].ack, data)) {
      out_frame[0] = PUSH_CODE_SEND_CONFIRMED;
      memcpy(&out_frame[1], data, 4);
      uint32_t trip_time = _ms->getMillis() - expected_ack_table[i].msg_sent;
      memcpy(&out_frame[5], &trip_time, 4);
      _serial->writeFrameToAll(out_frame, 9);

#ifdef DISPLAY_CLASS
      // Tell the touch UI so the outgoing bubble flips to DELIVERED.
      if (_ui) {
        uint32_t ack4 = 0;
        memcpy(&ack4, data, 4);
        _ui->onMessageAcked(ack4);
      }
#endif

      // An ACK is stronger delivery evidence than a local repeater echo. Stop
      // the exact retry train before clearing its bookkeeping entry.
      ContactInfo* contact = expected_ack_table[i].contact;
      clearExpectedAck(expected_ack_table[i], true);
      return contact;
    }
  }
  return checkConnectionsAck(data);
}

void MyMesh::queueMessage(const ContactInfo &from, uint8_t txt_type, mesh::Packet *pkt,
                          uint32_t sender_timestamp, const uint8_t *extra, int extra_len, const char *text) {
  // Clock bootstrap from a peer's send-time when we have no real clock of our own (Wi-Fi
  // and GPS off, or not yet synced): a decrypted DM names its key, so it can count toward
  // the two-key quorum in ClockFloorRTC::adoptMeshPeerTime (#835).
#if defined(ESP32)
  if (!_queue_local) rtc_clock.adoptMeshPeerTime(sender_timestamp, peerClockQuorumIdFromPubKey(from.id.pub_key));
#else
  if (sender_timestamp > 1700000000UL && sender_timestamp < 2000000000UL &&
      getRTCClock()->getCurrentTime() < 1700000000UL) {
    getRTCClock()->setCurrentTime(sender_timestamp);
  }
#endif
  int i = 0;
  out_frame[i++] = RESP_CODE_CONTACT_MSG_RECV_V3;
  out_frame[i++] = (int8_t)(pkt->getSNR() * 4);
  out_frame[i++] = 0; // reserved1
  out_frame[i++] = 0; // reserved2
  memcpy(&out_frame[i], from.id.pub_key, 6);
  i += 6; // just 6-byte prefix
  uint8_t path_len = out_frame[i++] = pkt->isRouteFlood() ? pkt->path_len : 0xFF;
  out_frame[i++] = txt_type;
  memcpy(&out_frame[i], &sender_timestamp, 4);
  i += 4;
  if (extra_len > 0) {
    memcpy(&out_frame[i], extra, extra_len);
    i += extra_len;
  }
  int tlen = strlen(text); // TODO: UTF-8 ??
  if (i + tlen > MAX_FRAME_SIZE) {
    tlen = MAX_FRAME_SIZE - i;
  }
  memcpy(&out_frame[i], text, tlen);
  i += tlen;
  uint32_t hist_seq = addToHistoryRing(out_frame, i);

  if (_serial->isConnected()) {
    pushLiveToLiveClients(out_frame, i, hist_seq);
    uint8_t frame[1];
    frame[0] = PUSH_CODE_MSG_WAITING; // send push 'tickle'
    _serial->writeFrameToAll(frame, 1);
  }

#ifdef DISPLAY_CLASS
  // we only want to show text messages on display, not cli data
  bool should_display = txt_type == TXT_TYPE_PLAIN || txt_type == TXT_TYPE_SIGNED_PLAIN;
  if (txt_type == TXT_TYPE_PLAIN && _ui && _ui->hidesIncomingText(text, false)) should_display = false;
  if (should_display && _ui) {
    /* notify BEFORE newMsgFromPub: UITask::newMsg keys on g_last_event to
     * decide channel-thread vs DM-thread. Previously this fired only when
     * serial was disconnected, which meant after a channel message arrived
     * over TCP/BLE g_last_event stayed at `channelMessage` and the next DM
     * was routed into the channel thread (or vice versa). */
    // A TXT_TYPE_SIGNED_PLAIN with a 4-byte sender_prefix is a room-server
    // post: `from` is the room (the thread) and the author is identified only
    // by the prefix — the text is the bare body. Plain DMs/channel msgs are
    // unchanged.
    const bool is_room_post =
        (txt_type == TXT_TYPE_SIGNED_PLAIN) && extra && extra_len >= 4;
    _ui->notify(is_room_post ? UIEventType::roomMessage
                             : UIEventType::contactMessage);
    // Pass RX metadata so the touch UI can surface it via the bubble's
    // long-press Info sheet. SNR comes off the packet itself (most accurate
    // per-message); RSSI is the radio's last-RSSI, which is current since
    // the packet handler runs inline with reception.
    const int8_t snr_q4 = (int8_t)(pkt->getSNR() * 4);
    const int8_t rssi   = (int8_t)(_radio->getLastRSSI());
    const bool   is_flood = pkt->isRouteFlood();
    uiStashRxMeta(pkt);   // capture route + scope for the per-message Info popup
    _last_sender_ts = sender_timestamp;   // embedded send-time -> UI bubble ts (room history replay)
    if (is_room_post) {
      // Resolve the post's author from the signed message's sender_prefix.
      // Prefer a saved contact's name; fall back to our own node name for
      // posts we authored (replayed during sync), else a short hex of the
      // prefix so the bubble never just shows the room's own name.
      char author_buf[16];
      const char* author_name;
      ContactInfo* author = lookupContactByPubKey(extra, 4);
      if (author && author->name[0]) {
        author_name = author->name;
      } else if (memcmp(extra, self_id.pub_key, 4) == 0) {
        author_name = _prefs.node_name;
      } else {
        mesh::Utils::toHex(author_buf, (uint8_t*)extra, 4);
        author_name = author_buf;
      }
      _ui->newRoomMsgFromPubWithMeta(path_len, is_flood, from.id.pub_key,
                                     from.name, author_name, text,
                                     history_count, snr_q4, rssi);
    } else {
      _ui->newMsgFromPubWithMeta(path_len, is_flood, from.id.pub_key, from.name,
                                 text, history_count, snr_q4, rssi);
    }
  }
  // CLI command replies don't belong in the chat thread but the touch UI
  // *does* want them — they're the response to whatever was typed into the
  // admin console. Surfaces via a dedicated hook so the console can append
  // the line without polluting the chat history.
  if (txt_type == TXT_TYPE_CLI_DATA && _ui) {
    _ui->onAdminCommandReply(from, text);
  }
#endif
}

bool MyMesh::filterRecvFloodPacket(mesh::Packet* packet) {
  // REVISIT: try to determine which Region (from transport_codes[1]) that Sender is indicating for replies/responses
  //    if unknown, fallback to finding Region from transport_codes[0], the 'scope' used by Sender
  return false;
}

bool MyMesh::allowPacketForward(const mesh::Packet* packet) {
  return _prefs.client_repeat != 0;
}

// Fingerprint + track an originated flood, but only for chat messages — DM text
// and group/channel text (the things the UI shows "repeats heard" for);
// adverts/acks/traces are ignored. fnv1a32/isMsgFloodType are defined above.
static inline uint32_t txtFloodFp(mesh::Packet* pkt) {
  if (!pkt || !isMsgFloodType(pkt->getPayloadType())) return 0;
  return fnv1a32(pkt->payload, pkt->payload_len);
}

void MyMesh::sendFloodScoped(const TransportKey& scope, mesh::Packet* pkt, uint32_t delay_millis) {
  uiTrackSentFp(txtFloodFp(pkt));
  if (pkt && isMsgFloodType(pkt->getPayloadType())) uiNoteSentHash(pkt);   // CoreScope key (beta_117)
  const uint8_t phs = floodPathHashSize();
  if (scope.isNull()) {
    sendFlood(pkt, delay_millis, phs);
  } else {
    uint16_t codes[2];
    codes[0] = scope.calcTransportCode(pkt);
    codes[1] = 0;  // REVISIT: set to 'home' Region, for sender/return region?
    sendFlood(pkt, codes, delay_millis, phs);
  }
}

void MyMesh::sendFloodScoped(const ContactInfo& recipient, mesh::Packet* pkt, uint32_t delay_millis) {
  uiTrackSentFp(txtFloodFp(pkt));
  if (pkt && isMsgFloodType(pkt->getPayloadType())) uiNoteSentHash(pkt);   // CoreScope key (beta_117)
  // UNICAST floods (login, DM when out_path is unknown, status/telemetry reqs,
  // acks, path-returns) must be able to reach their specific target regardless of
  // our 'home' Region, so they are NOT tagged with the default region scope —
  // doing so region-locked logins/DMs and broke cross-region repeater/room login
  // (the old "TODO: dynamic send_scope depending on recipient/Region"). Only an
  // EXPLICIT per-send override (send_scope, set by the app's CMD_SET_FLOOD_SCOPE)
  // is honoured here; otherwise unscoped. Channel/group floods keep default_scope
  // — see the GroupChannel overload below — so public-channel containment is intact.
  if (send_unscoped) {
    sendFlood(pkt, delay_millis, floodPathHashSize());
  } else if (!send_scope.isNull()) {
    sendFloodScoped(send_scope, pkt, delay_millis);   // explicit per-send override (app CMD_SET_FLOOD_SCOPE)
  } else if (scope_direct_floods) {
    // Opt-in "single-region" mode (default OFF): tag these unicast floods with the node's
    // default region scope so a region-scoped repeater that is the ONLY path will re-flood
    // them (issue #64). sendFloodScoped() falls back to a plain unscoped flood when no region
    // is configured. With the flag OFF this whole branch is skipped and behaviour is unchanged.
    TransportKey default_scope;
    memcpy(&default_scope.key, _prefs.default_scope_key, sizeof(default_scope.key));
    sendFloodScoped(default_scope, pkt, delay_millis);
  } else {
    sendFlood(pkt, delay_millis, floodPathHashSize());   // default: unscoped (cross-region safe)
  }
}
void MyMesh::sendFloodScoped(const mesh::GroupChannel& channel, mesh::Packet* pkt, uint32_t delay_millis) {
  uiTrackSentFp(txtFloodFp(pkt));
  if (pkt && isMsgFloodType(pkt->getPayloadType())) uiNoteSentHash(pkt, channel.secret);   // CoreScope key (beta_117)
  // TODO: have per-channel send_scope
  if (send_unscoped) {
    sendFlood(pkt, delay_millis, floodPathHashSize());  // app has explicitly requested un-scoped
  } else {
    TransportKey default_scope;
    memcpy(&default_scope.key, _prefs.default_scope_key, sizeof(default_scope.key));

    auto scope = send_scope.isNull() ? &default_scope : &send_scope;
    sendFloodScoped(*scope, pkt, delay_millis);   // the lower overload applies path_hash_mode
  }
}

void MyMesh::onMessageRecv(const ContactInfo &from, mesh::Packet *pkt, uint32_t sender_timestamp,
                           const char *text) {
  markConnectionActive(from); // in case this is from a server, and we have a connection
  queueMessage(from, TXT_TYPE_PLAIN, pkt, sender_timestamp, NULL, 0, text);
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
  mqtt_bridge.publishDM(from.name, from.id.pub_key, pkt->getSNR(), pkt->path_len, sender_timestamp, text);
#endif
}

void MyMesh::onCommandDataRecv(const ContactInfo &from, mesh::Packet *pkt, uint32_t sender_timestamp,
                               const char *text) {
  markConnectionActive(from); // in case this is from a server, and we have a connection
  queueMessage(from, TXT_TYPE_CLI_DATA, pkt, sender_timestamp, NULL, 0, text);
}

// MeshCore 1.18: a contact's remote CLI command (TXT_TYPE_CLI_COMMAND). Contacts the
// user granted remote CLI run it here and get the reply; everyone else's lands in the
// chat as a CLI message, as upstream does.
void MyMesh::onCLICommandRecv(const ContactInfo &from, mesh::Packet *pkt, uint32_t sender_timestamp,
                              const char *text, char* reply) {
  markConnectionActive(from); // in case this is from a server, and we have a connection
  if (from.isRemoteCLIAllowed()) {
    if (!handleCommand(text, sender_timestamp, reply)) {
      strcat(reply, "Unknown command");   // reply may have cmd prefix from 'text'
    }
  } else {
    queueMessage(from, TXT_TYPE_CLI_COMMAND, pkt, sender_timestamp, NULL, 0, text);
  }
}

void MyMesh::onSignedMessageRecv(const ContactInfo &from, mesh::Packet *pkt, uint32_t sender_timestamp,
                                 const uint8_t *sender_prefix, const char *text) {
  markConnectionActive(from);
  // from.sync_since change needs to be persisted
  dirty_contacts_expiry = futureMillis(LAZY_CONTACTS_WRITE_DELAY);
  queueMessage(from, TXT_TYPE_SIGNED_PLAIN, pkt, sender_timestamp, sender_prefix, 4, text);
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
  mqtt_bridge.publishDM(from.name, from.id.pub_key, pkt->getSNR(), pkt->path_len, sender_timestamp, text);
#endif
}

int MyMesh::findConfiguredChannelIdx(const mesh::GroupChannel& ch) const {
  for (int i = 0; i < MAX_GROUP_CHANNELS; i++) {
    ChannelDetails cd;
    if (!const_cast<MyMesh*>(this)->getChannel(i, cd)) continue;
    if (!channelSlotConfigured(cd)) continue;            // never match an empty slot
    if (memcmp(ch.secret, cd.channel.secret, sizeof(ch.secret)) == 0) return i;
  }
  return -1;
}

int MyMesh::searchChannelsByHash(const uint8_t* hash, mesh::GroupChannel dest[], int max_matches) {
  int n = 0;
  for (int i = 0; i < MAX_GROUP_CHANNELS && n < max_matches; i++) {
    ChannelDetails cd;
    if (!getChannel(i, cd)) continue;
    if (!channelSlotConfigured(cd)) continue;   // an all-zero slot is not a channel
    if (cd.channel.hash[0] == hash[0]) dest[n++] = cd.channel;
  }
  return n;
}

void MyMesh::onChannelMessageRecv(const mesh::GroupChannel &channel, mesh::Packet *pkt, uint32_t timestamp,
                                  const char *text) {
  // No clock bootstrap from channel posts on ESP32 (#835): the sender is only a name in the
  // text, so one node could pose as the two peers the quorum needs.
#if !defined(ESP32)
  if (timestamp > 1700000000UL && timestamp < 2000000000UL &&
      getRTCClock()->getCurrentTime() < 1700000000UL) {
    getRTCClock()->setCurrentTime(timestamp);
  }
#endif
  int i = 0;
  out_frame[i++] = RESP_CODE_CHANNEL_MSG_RECV_V3;
  out_frame[i++] = (int8_t)(pkt->getSNR() * 4);
  out_frame[i++] = 0; // reserved1
  out_frame[i++] = 0; // reserved2

  // Configured slots only: an all-zero slot must never be reported as the
  // channel a message arrived on (#260).
  const int resolved_idx = findConfiguredChannelIdx(channel);
  // Keep the on-wire index inside 0..MAX_GROUP_CHANNELS-1 for clients that
  // assume it, but remember whether it was actually resolved — an unresolved
  // channel must not borrow slot 0's identity on screen.
  int channel_idx_i = (resolved_idx >= 0 && resolved_idx < MAX_GROUP_CHANNELS) ? resolved_idx : 0;
  uint8_t channel_idx = (uint8_t)channel_idx_i;
  out_frame[i++] = channel_idx;
  uint8_t path_len = out_frame[i++] = pkt->isRouteFlood() ? pkt->path_len : 0xFF;

  out_frame[i++] = TXT_TYPE_PLAIN;
  memcpy(&out_frame[i], &timestamp, 4);
  i += 4;
  int tlen = strlen(text); // TODO: UTF-8 ??
  if (i + tlen > MAX_FRAME_SIZE) {
    tlen = MAX_FRAME_SIZE - i;
  }
  memcpy(&out_frame[i], text, tlen);
  i += tlen;
  uint32_t hist_seq = addToHistoryRing(out_frame, i);
  if (_serial->isConnected()) {
    pushLiveToLiveClients(out_frame, i, hist_seq);
    uint8_t frame[1];
    frame[0] = PUSH_CODE_MSG_WAITING; // send push 'tickle'
    _serial->writeFrameToAll(frame, 1);
  }
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
  {
    const char* _ch_name = "";
    ChannelDetails _cd{};
    if (getChannel(channel_idx, _cd)) _ch_name = _cd.name;
    mqtt_bridge.publishChannel(channel_idx, _ch_name, pkt->getSNR(),
                               pkt->isRouteFlood() ? pkt->path_len : 0,
                               timestamp, text);
  }
#endif
#ifdef DISPLAY_CLASS
  // Get the channel name from the channel index
  // Never hand the UI an empty name: it renders one as a "#unknown" thread, which
  // is what users saw. Only a RESOLVED, configured, actually-named slot names the
  // thread; anything else is honestly labelled instead of borrowing slot 0.
  const char *channel_name = "Unknown channel";
  ChannelDetails channel_details;
  if (resolved_idx >= 0 && getChannel(channel_idx, channel_details) && channel_details.name[0]) {
    channel_name = channel_details.name;
  }
  /* notify BEFORE newMsgFromPub: UITask::newMsg keys on the last UIEventType
   * to decide whether the message lands in a channel thread or a DM thread.
   * Used to only fire when the serial client was disconnected, which meant
   * channel messages got appended as DMs whenever TCP/BLE was up. */
  const bool ui_shows = _ui && !_ui->hidesIncomingText(text, true);
  if (ui_shows) _ui->notify(UIEventType::channelMessage);
  if (ui_shows) {
    const int8_t snr_q4 = (int8_t)(pkt->getSNR() * 4);
    const int8_t rssi   = (int8_t)(_radio->getLastRSSI());
    const bool   is_flood = pkt->isRouteFlood();
    uiStashRxMeta(pkt);   // capture route + scope for the per-message Info popup
    _ui->newMsgFromPubWithMeta(path_len, is_flood, nullptr, channel_name,
                               text, history_count, snr_q4, rssi);
  }
#endif
}

void MyMesh::onChannelDataRecv(const mesh::GroupChannel &channel, mesh::Packet *pkt, uint16_t data_type,
                               const uint8_t *data, size_t data_len) {
  if (data_len > MAX_CHANNEL_DATA_LENGTH) {
    MESH_DEBUG_PRINTLN("onChannelDataRecv: dropping payload_len=%d exceeds frame limit=%d",
                       (uint32_t)data_len, (uint32_t)MAX_CHANNEL_DATA_LENGTH);
    return;
  }
#if defined(DISPLAY_CLASS) && defined(HAS_TOUCH_UI)
  // An app's channel datagram (beta_117, wada.mesh.send_data): the developer namespace
  // with wadamesh's "wA" marker. The running app gets its own; the phone app still gets
  // every datagram below, as before.
  if (data_type == DATA_TYPE_DEV && data_len >= 4 && data[0] == 'w' && data[1] == 'A') {
    extern void uiAppChannelData(const char* chan, const uint8_t* d, size_t n, int8_t snr_q4, uint8_t hops);
    ChannelDetails cd;
    const uint8_t idx = findChannelIdx(channel);
    if (getChannel(idx, cd) && cd.name[0])
      uiAppChannelData(cd.name, data, data_len, (int8_t)(pkt->getSNR() * 4),
                       pkt->isRouteFlood() ? (uint8_t)(pkt->path_len & 63) : 0);
  }
#endif

  int i = 0;
  out_frame[i++] = RESP_CODE_CHANNEL_DATA_RECV;
  out_frame[i++] = (int8_t)(pkt->getSNR() * 4);
  out_frame[i++] = 0; // reserved1
  out_frame[i++] = 0; // reserved2

  uint8_t channel_idx = findChannelIdx(channel);
  out_frame[i++] = channel_idx;
  out_frame[i++] = pkt->isRouteFlood() ? pkt->path_len : 0xFF;
  out_frame[i++] = (uint8_t)(data_type & 0xFF);
  out_frame[i++] = (uint8_t)(data_type >> 8);
  out_frame[i++] = (uint8_t)data_len;

  int copy_len = (int)data_len;
  if (copy_len > 0) {
    memcpy(&out_frame[i], data, copy_len);
    i += copy_len;
  }
  // Deliver through meshcomod's per-client history ring, as onChannelMessageRecv does.
  // Upstream queues this with addToOfflineQueue(), but meshcomod's CMD_SYNC_NEXT_MESSAGE
  // reads getNextFromHistoryForClient() and never the offline queue, so channel data
  // queued there would never reach any client.
  uint32_t hist_seq = addToHistoryRing(out_frame, i);
  if (_serial->isConnected()) {
    pushLiveToLiveClients(out_frame, i, hist_seq);
    uint8_t frame[1];
    frame[0] = PUSH_CODE_MSG_WAITING; // send push 'tickle'
    _serial->writeFrameToAll(frame, 1);
  }
}


uint8_t MyMesh::onContactRequest(const ContactInfo &contact, uint32_t sender_timestamp, const uint8_t *data,
                                 uint8_t len, uint8_t *reply) {
  if (data[0] == REQ_TYPE_GET_TELEMETRY_DATA) {
    uint8_t permissions = 0;
    uint8_t cp = contact.flags >> 1; // LSB used as 'favourite' bit (so only use upper bits)

    if (_prefs.telemetry_mode_base == TELEM_MODE_ALLOW_ALL) {
      permissions = TELEM_PERM_BASE;
    } else if (_prefs.telemetry_mode_base == TELEM_MODE_ALLOW_FLAGS) {
      permissions = cp & TELEM_PERM_BASE;
    }

    if (_prefs.telemetry_mode_loc == TELEM_MODE_ALLOW_ALL) {
      permissions |= TELEM_PERM_LOCATION;
    } else if (_prefs.telemetry_mode_loc == TELEM_MODE_ALLOW_FLAGS) {
      permissions |= cp & TELEM_PERM_LOCATION;
    }

    if (_prefs.telemetry_mode_env == TELEM_MODE_ALLOW_ALL) {
      permissions |= TELEM_PERM_ENVIRONMENT;
    } else if (_prefs.telemetry_mode_env == TELEM_MODE_ALLOW_FLAGS) {
      permissions |= cp & TELEM_PERM_ENVIRONMENT;
    }

    uint8_t perm_mask = ~(data[1]);    // NEW: first reserved byte (of 4), is now inverse mask to apply to permissions
    permissions &= perm_mask;

    if (permissions & TELEM_PERM_BASE) { // only respond if base permission bit is set
      telemetry.reset();
      telemetry.addVoltage(TELEM_CHANNEL_SELF, (float)board.getBattMilliVolts() / 1000.0f);
      // query other sensors -- target specific.
      //
      // Telemetry answers with a position too, and it has to honour the same
      // displacement as adverts or the privacy setting is a hole rather than a
      // feature: someone who turns it on would reasonably believe their exact
      // position is not going out, while a telemetry request returned it
      // (spotted by honza_87628). querySensors() reads these members directly,
      // so displace them across the call and put the true values back straight
      // after, which keeps the local map and GPS page accurate.
      //
      // v59: an answer is not a broadcast, so the operator can choose to give the
      // contacts they already picked the true fix (honza_87628). Off by default,
      // and the advert stays displaced either way.
      const double telem_true_lat = sensors.node_lat;
      const double telem_true_lon = sensors.node_lon;
#if defined(ESP32) && defined(HAS_TOUCH_UI)
      const bool telem_exact = touchPrefsGetTelemLocExact();
#else
      const bool telem_exact = false;   // no touch prefs here: keep the displacement
#endif
      if (!telem_exact) advertPosition(sensors.node_lat, sensors.node_lon);
      sensors.querySensors(permissions, telemetry);
      if (!telem_exact) {
        sensors.node_lat = telem_true_lat;
        sensors.node_lon = telem_true_lon;
      }

      memcpy(reply, &sender_timestamp,
             4); // reflect sender_timestamp back in response packet (kind of like a 'tag')

      uint8_t tlen = telemetry.getSize();
      memcpy(&reply[4], telemetry.getBuffer(), tlen);
      return 4 + tlen;
    }
  }
  return 0; // unknown
}

void MyMesh::onContactResponse(const ContactInfo &contact, const uint8_t *data, uint8_t len) {
  if (!data || len < 4) return;
  // The largest frame built below is an 8-byte header plus (len - 4) bytes (MeshCore #3839).
  if (len > MAX_FRAME_SIZE - 4) len = MAX_FRAME_SIZE - 4;
  uint32_t tag;
  memcpy(&tag, data, 4);

  /* Touch-UI ping match: when the touch UI fired a status request via
   * sendStatusPingForUI, deliver the reply payload to it. Done before the
   * companion-serial pending_status branch so a UI-only ping doesn't write
   * a STATUS_RESPONSE frame to a serial client that didn't ask for it. */
#ifdef DISPLAY_CLASS
  // Match by *tag* (the 4-byte timestamp the responder echoes from our
  // request), not just by pubkey. The chained guest-login response uses
  // the repeater's own clock at data[0..3], so without a tag check it
  // would race ahead of the real STATUS/TELEMETRY reply and get
  // misrouted as if it were the answer. Tag is set when we send the REQ.
  if (_ui && _ui_pending_status && _ui_pending_tag != 0 && len > 4 &&
      memcmp(&_ui_pending_status, contact.id.pub_key, 4) == 0 &&
      tag == _ui_pending_tag) {
    UiReqKind kind = _ui_pending_kind;
    // A DM "ping" chain (uiSendRepeaterDmPing): read before cancelUIDeferredLogin clears it.
    const bool dm_ping = kind == UiReqKind::Status && uiDmPingLive(contact.id.pub_key);
    _ui_pending_status = 0;
    _ui_pending_kind = UiReqKind::None;
    _ui_pending_tag = 0;
    cancelUIDeferredLogin();   // answered: no login fallback, no late deferred REQ
    if (kind == UiReqKind::Telemetry) {
      // CayenneLPP payload — let the UI decode the LPP channels.
      _ui->onTelemetryReply(contact, &data[4], (size_t)(len - 4));
    } else if (kind == UiReqKind::Regions) {
      _ui->onRegionListReply(contact, data, len);
    } else if (kind == UiReqKind::Binary) {
      _ui->onBinaryReply(contact, &data[4], (size_t)(len - 4));
    } else {
      // If this status ping was triggered by sending "ping" in a repeater's DM thread,
      // confirm the outgoing "ping" bubble and post the formatted PONG reply in the DM thread.
      if (dm_ping) {
        const uint32_t ack4 = _ui_dm_ping_ack ? _ui_dm_ping_ack : tag;
        uint32_t trip_time = millis() - _ui_dm_ping_sent_ms;
        out_frame[0] = PUSH_CODE_SEND_CONFIRMED;
        memcpy(&out_frame[1], &ack4, 4);
        memcpy(&out_frame[5], &trip_time, 4);
        _serial->writeFrameToAll(out_frame, 9);
        _ui->onMessageAcked(ack4);

        char pong_text[140];
        RepeaterAdminProto::formatPongStatus(&data[4], (size_t)(len - 4), contact.out_path_len,
                                             pong_text, sizeof(pong_text));
        mesh::Packet rx_pkt{};
        rx_pkt.header   = (uint8_t)((PAYLOAD_TYPE_TXT_MSG << PH_TYPE_SHIFT) | ROUTE_TYPE_FLOOD);
        rx_pkt.path_len = (contact.out_path_len >= 0) ? (uint8_t)contact.out_path_len : 0;
        rx_pkt._snr     = (int8_t)(_radio->getLastSNR() * 4.0f);
        _queue_local = true;   // our own time, not the repeater's: keep it out of the clock quorum
        queueMessage(contact, TXT_TYPE_PLAIN, &rx_pkt, getRTCClock()->getCurrentTimeUnique(),
                     nullptr, 0, pong_text);
        _queue_local = false;
      }
      // STATUS or unknown — let the UI fall through its RepeaterStats /
      // JSON parser path.
      _ui->onPingReply(contact, &data[4], (size_t)(len - 4));
    }
    return;
  }

  // Deferred guest-login-then-request (uiSendRequestAfterGuestLogin): the touch
  // UI sent only a blank-password LOGIN and is waiting on the LOGIN-OK before
  // issuing the STATUS/TELEMETRY REQ. While armed we have sent no REQ to this
  // contact, so any RESPONSE from it here is the login reply. On OK, fire the
  // deferred REQ now — we're in the repeater's ACL and a direct path has been
  // learned, so it lands first try. On a non-OK (fail) reply, just disarm and
  // let the UI's reply deadline flip the window to "failed".
  if (_ui_login_then && len > 4 && memcmp(&_ui_login_then, contact.id.pub_key, 4) == 0) {
    const bool login_ok = (data[4] == RESP_SERVER_LOGIN_OK)
                          || (len > 5 && memcmp(&data[4], "OK", 2) == 0);
    // The comment above assumes ANY response arriving while armed must be our login reply.
    // That holds for the UI, but the COMPANION APP can have its own STATUS / TELEMETRY /
    // BINARY request in flight to this same node, and there is no distinct "login failed"
    // code on the wire (a failure is merely "not RESP_SERVER_LOGIN_OK"), so a non-OK frame
    // is indistinguishable from the app's reply. Swallowing it here ate the app's response
    // and returned, leaving the phone waiting forever — a contributor to the "no ping or
    // telemetry response, from the device AND the app" reports (#124).
    // A LOGIN_OK is unambiguously ours, so always take it. Otherwise, if the app is waiting
    // on this same contact, fall through and let its matcher have the frame; our own reply
    // deadline still disarms us, which is all the early disarm here ever bought.
    const bool app_waiting =
        (pending_status    && memcmp(&pending_status,    contact.id.pub_key, 4) == 0) ||
        (pending_telemetry && memcmp(&pending_telemetry, contact.id.pub_key, 4) == 0) ||
        (pending_req       && memcmp(&pending_req,       contact.id.pub_key, 4) == 0);
    if (login_ok || !app_waiting) {
      const UiReqKind k = _ui_login_then_kind;
      cancelUIDeferredLogin();
      if (login_ok) {
        // Not from inside this callback: the login reply is still being re-flooded
        // by the neighbours, and a REQ sent now mostly collided with it (#683).
        memcpy(_ui_deferred_key, contact.id.pub_key, PUB_KEY_SIZE);
        _ui_deferred_kind = k;
        _ui_deferred_at = millis() + 2000;
        if (!_ui_deferred_at) _ui_deferred_at = 1;
      }
      return;   // login frame consumed (OK fired the REQ; fail disarmed)
    }
  }
#endif

  if (pending_login && memcmp(&pending_login, contact.id.pub_key, 4) == 0) { // check for login response
    // yes, is response to pending sendLogin()
    pending_login = 0;

    int i = 0;
    bool ok = false;
    uint8_t perms = 0;
    if (len >= 6 && memcmp(&data[4], "OK", 2) == 0) { // legacy Repeater login OK response
      out_frame[i++] = PUSH_CODE_LOGIN_SUCCESS;
      out_frame[i++] = 0; // legacy: is_admin = false
      memcpy(&out_frame[i], contact.id.pub_key, 6);
      i += 6;                                     // pub_key_prefix
      ok = true;
    } else if (len >= 8 && data[4] == RESP_SERVER_LOGIN_OK) { // new login response (MeshCore #3839: bounds)
      uint16_t keep_alive_secs = ((uint16_t)data[5]) * 16;
      if (keep_alive_secs > 0) {
        startConnection(contact, keep_alive_secs);
      } else if (contact.type == ADV_TYPE_ROOM) {
        // Modern room servers zero the legacy keep-alive field (simple_room_server:
        // `reply_data[5] = 0; // Legacy`), so no connection was ever armed and we
        // never pinged. The server still NEEDS to hear from us: its push loop
        // abandons a client after 3 unACKed pushes (`push_failures < 3`) and only a
        // received transmission — a post, or exactly this REQ_TYPE_KEEP_ALIVE —
        // resets the counter (issue #89: rooms went one-way-dead). Arm our own
        // interval; checkConnections() in loop() does the rest (9-byte direct REQ,
        // its ACK also refreshes the server's last_activity for us).
        startConnection(contact, ROOM_KEEPALIVE_SECS);
      }
      out_frame[i++] = PUSH_CODE_LOGIN_SUCCESS;
      out_frame[i++] = data[6]; // permissions (eg. is_admin)
      memcpy(&out_frame[i], contact.id.pub_key, 6);
      i += 6; // pub_key_prefix
      memcpy(&out_frame[i], &tag, 4);
      i += 4; // NEW: include server timestamp
      out_frame[i++] = data[7]; // NEW (v7): ACL permissions
      out_frame[i++] = (len >= 13) ? data[12] : 0; // FIRMWARE_VER_LEVEL
      ok = true;
      perms = data[6];
#ifdef DISPLAY_CLASS
      memcpy(_ui_last_login.pub4, contact.id.pub_key, 4);
      _ui_last_login.acl      = data[7];
      _ui_last_login.fw_level = (len >= 13) ? data[12] : 0;
      _ui_last_login.valid    = true;
#endif
    } else {
      out_frame[i++] = PUSH_CODE_LOGIN_FAIL;
      out_frame[i++] = 0; // reserved
      memcpy(&out_frame[i], contact.id.pub_key, 6);
      i += 6; // pub_key_prefix
    }
    _serial->writeFrame(out_frame, i);
    // Diagnostic (room-server login trace): the login response we matched +
    // whether we accepted it. resp byte: 0x4F 'O' = legacy "OK"; otherwise a
    // RESP_SERVER_LOGIN_OK / fail code. Pair with "[ROOM] login send".
    WIRE_DBG("[ROOM] login resp '%s' resp=0x%02x ok=%d perms=%d\n",
                  contact.name, data[4], (int)ok, (int)perms);
#ifdef DISPLAY_CLASS
    // Notify the touch UI so the admin console can flip from "logging in…"
    // to the prompt (success) or show "wrong password" (fail). Same data
    // the companion app sees via PUSH_CODE_LOGIN_SUCCESS/_FAIL.
    // On LOGIN_OK also hand it the server's clock (`tag` = the timestamp prefix
    // of every server response) so it can warn about device-vs-server skew —
    // skew is what makes the server's replay guard silently eat us (#89).
    if (_ui && ok) _ui->onServerClock(contact, tag);
    if (_ui) _ui->onAdminLoginResult(contact, ok, perms);
#endif
  } else if (len > 4 && // check for status response
             pending_status &&
             memcmp(&pending_status, contact.id.pub_key, 4) == 0 // legacy matching scheme
                                                                 // FUTURE: tag == pending_status
  ) {
    pending_status = 0;

    int i = 0;
    out_frame[i++] = PUSH_CODE_STATUS_RESPONSE;
    out_frame[i++] = 0; // reserved
    memcpy(&out_frame[i], contact.id.pub_key, 6);
    i += 6; // pub_key_prefix
    memcpy(&out_frame[i], &data[4], len - 4);
    i += (len - 4);
    _serial->writeFrame(out_frame, i);
  } else if (len > 4 && tag == pending_telemetry) {  // check for matching response tag
    pending_telemetry = 0;

    int i = 0;
    out_frame[i++] = PUSH_CODE_TELEMETRY_RESPONSE;
    out_frame[i++] = 0; // reserved
    memcpy(&out_frame[i], contact.id.pub_key, 6);
    i += 6; // pub_key_prefix
    memcpy(&out_frame[i], &data[4], len - 4);
    i += (len - 4);
    _serial->writeFrame(out_frame, i);
  } else if (len > 4 && tag == pending_req) {  // check for matching response tag
    pending_req = 0;

    int i = 0;
    out_frame[i++] = PUSH_CODE_BINARY_RESPONSE;
    out_frame[i++] = 0; // reserved
    memcpy(&out_frame[i], &tag, 4);   // app needs to match this to RESP_CODE_SENT.tag
    i += 4;
    memcpy(&out_frame[i], &data[4], len - 4);
    i += (len - 4);
    _serial->writeFrame(out_frame, i);
  } else {
    // MeshCore 1.18: let the app see unknown/unsolicited responses (eg. pushed telemetry)
    int i = 0;
    out_frame[i++] = PUSH_CODE_BINARY_RESPONSE;
    out_frame[i++] = 0; // reserved
    int n = len;
    if (n > MAX_FRAME_SIZE - i) n = MAX_FRAME_SIZE - i;   // a max-size response would overrun out_frame
    memcpy(&out_frame[i], data, n);
    i += n;
    _serial->writeFrame(out_frame, i);
  }
}

bool MyMesh::onContactPathRecv(ContactInfo& contact, uint8_t* in_path, uint8_t in_path_len, uint8_t* out_path, uint8_t out_path_len, uint8_t extra_type, uint8_t* extra, uint8_t extra_len) {
  if (extra_type == PAYLOAD_TYPE_RESPONSE && extra_len > 4) {
    uint32_t tag;
    memcpy(&tag, extra, 4);

    if (tag == pending_discovery) {  // check for matching response tag)
      pending_discovery = 0;

      if (in_path_len > MAX_PATH_SIZE || out_path_len > MAX_PATH_SIZE) {
        MESH_DEBUG_PRINTLN("onContactPathRecv, invalid path sizes: %d, %d", in_path_len, out_path_len);
      } else {
        int i = 0;
        out_frame[i++] = PUSH_CODE_PATH_DISCOVERY_RESPONSE;
        out_frame[i++] = 0; // reserved
        memcpy(&out_frame[i], contact.id.pub_key, 6);
        i += 6; // pub_key_prefix
        out_frame[i++] = out_path_len;
        memcpy(&out_frame[i], out_path, out_path_len);
        i += out_path_len;
        out_frame[i++] = in_path_len;
        memcpy(&out_frame[i], in_path, in_path_len);
        i += in_path_len;
        // NOTE: telemetry data in 'extra' is discarded at present

        _serial->writeFrame(out_frame, i);
      }
      return false;  // DON'T send reciprocal path!
    }
  }
  // let base class handle received path and data
  return BaseChatMesh::onContactPathRecv(contact, in_path, in_path_len, out_path, out_path_len, extra_type, extra, extra_len);
}

void MyMesh::onControlDataRecv(mesh::Packet *packet) {
  // Signal probe: a neighbouring repeater answered our zero-hop NODE_DISCOVER_REQ with a
  // NODE_DISCOVER_RESP. Capture OUR reception of that reply (SNR + RSSI) as the live
  // signal, matched by tag. This is the standard MeshCore node-discovery, the same packet
  // the Ultra / KiekR GUIs use (a TRACE gets no reply). Additive: the control data is still
  // relayed to a connected companion app below. The tag is kept, not cleared, so a slower
  // repeater's reply still registers (a random 32-bit tag makes a stale match negligible).
  if (packet->payload_len >= 6 && (packet->payload[0] & 0xF0) == CTL_TYPE_NODE_DISCOVER_RESP
      && _ui_sig_probe_tag != 0) {
    uint32_t rtag; memcpy(&rtag, &packet->payload[2], 4);
    if (rtag == _ui_sig_probe_tag) {
      _ui_sig_snr_q4 = (int8_t)(packet->getSNR() * 4.0f);
      _ui_sig_rssi   = (int8_t)_radio->getLastRSSI();
      _ui_sig_ms     = millis();
    }
  }
  // Discover scan (Discover app): collect EVERY NODE_DISCOVER_RESP matching the active discover
  // sweep tag into _discover[], keyed by responder pubkey. Additive to the single-scalar probe
  // capture above (they use different tags). RESP payload (MeshCore docs/payloads.md):
  //   [0]=0x9<<4|node_type  [1]=their SNR*4 (reverse link)  [2..5]=tag  [6..]=pubkey (8 or 32 bytes).
  if (packet->payload_len >= 6 + 8 && (packet->payload[0] & 0xF0) == CTL_TYPE_NODE_DISCOVER_RESP
      && _discover_tag != 0) {
    uint32_t rtag; memcpy(&rtag, &packet->payload[2], 4);
    if (rtag == _discover_tag) {
      uint8_t node_type    = packet->payload[0] & 0x0F;
      int8_t  their_snr_q4 = (int8_t)packet->payload[1];
      uint8_t pklen        = (packet->payload_len >= 6 + 32) ? 32 : 8;
      int8_t  our_snr_q4   = (int8_t)(packet->getSNR() * 4.0f);
      int8_t  our_rssi     = (int8_t)_radio->getLastRSSI();
      discoverUpsert(&packet->payload[6], pklen, node_type, our_snr_q4, our_rssi, their_snr_q4, packet->path_len);
    }
  }
  if (packet->payload_len + 4 > sizeof(out_frame)) {
    MESH_DEBUG_PRINTLN("onControlDataRecv(), payload_len too long: %d", packet->payload_len);
    return;
  }
  int i = 0;
  out_frame[i++] = PUSH_CODE_CONTROL_DATA;
  out_frame[i++] = (int8_t)(_radio->getLastSNR() * 4);
  out_frame[i++] = (int8_t)(_radio->getLastRSSI());
  out_frame[i++] = packet->path_len;
  memcpy(&out_frame[i], packet->payload, packet->payload_len);
  i += packet->payload_len;

  if (_serial->isConnected()) {
    _serial->writeFrame(out_frame, i);
  } else {
    MESH_DEBUG_PRINTLN("onControlDataRecv(), data received while app offline");
  }
}

// Upsert a discover responder into _discover[] (keyed by the 8-byte pubkey prefix). New nodes
// append; a full table evicts the least-recently-heard. Both link directions + hop count are
// refreshed on every reply. See DiscoverHit / uiStartDiscoverScan in MyMesh.h.
void MyMesh::discoverUpsert(const uint8_t* pk, uint8_t pklen, uint8_t node_type,
                            int8_t our_snr_q4, int8_t our_rssi, int8_t their_snr_q4, uint8_t path_len) {
  uint32_t now = millis();
  int slot = -1;
  for (uint8_t i = 0; i < _discover_cnt; i++) {
    if (memcmp(_discover[i].pubkey, pk, 8) == 0) { slot = i; break; }
  }
  if (slot < 0) {
    if (_discover_cnt < DISCOVER_MAX) {
      slot = _discover_cnt++;
    } else {                                    // table full -> evict the least-recently-heard
      uint32_t oldest = 0xFFFFFFFFu; slot = 0;
      for (uint8_t i = 0; i < _discover_cnt; i++)
        if (_discover[i].last_ms < oldest) { oldest = _discover[i].last_ms; slot = i; }
    }
    memset(&_discover[slot], 0, sizeof(DiscoverHit));
    memcpy(_discover[slot].pubkey, pk, pklen > 32 ? 32 : pklen);
    _discover[slot].first_ms = now;
  }
  DiscoverHit& h = _discover[slot];
  h.node_type    = node_type;
  h.our_snr_q4   = our_snr_q4;
  h.our_rssi     = our_rssi;
  h.their_snr_q4 = their_snr_q4;
  h.path_len     = path_len;
  h.last_ms      = now;
  if (h.heard < 0xFFFF) h.heard++;
}

void MyMesh::onRawDataRecv(mesh::Packet *packet) {
  if (packet->payload_len + 4 > sizeof(out_frame)) {
    MESH_DEBUG_PRINTLN("onRawDataRecv(), payload_len too long: %d", packet->payload_len);
    return;
  }
  int i = 0;
  out_frame[i++] = PUSH_CODE_RAW_DATA;
  out_frame[i++] = (int8_t)(_radio->getLastSNR() * 4);
  out_frame[i++] = (int8_t)(_radio->getLastRSSI());
  out_frame[i++] = 0xFF; // reserved (possibly path_len in future)
  memcpy(&out_frame[i], packet->payload, packet->payload_len);
  i += packet->payload_len;

  if (_serial->isConnected()) {
    _serial->writeFrame(out_frame, i);
  } else {
    MESH_DEBUG_PRINTLN("onRawDataRecv(), data received while app offline");
  }
}

void MyMesh::onTraceRecv(mesh::Packet *packet, uint32_t tag, uint32_t auth_code, uint8_t flags,
                         const uint8_t *path_snrs, const uint8_t *path_hashes, uint8_t path_len) {
  uint8_t path_sz = flags & 0x03;  // NEW v1.11+
  // (The signal probe used to be captured here as a directed trace; it is now the
  // standard node-discovery control packet, captured in onControlDataRecv instead.)
#if defined(DISPLAY_CLASS)
  // If this trace's tag matches the most recent UI-initiated ping, surface
  // the bidirectional SNRs directly to the touch UI instead of (or in
  // addition to) sending the companion-protocol push frame. path_len is
  // the *byte* length of path_hashes; the number of SNR readings is
  // (path_len >> path_sz). For a 0-hop ping the path has a single entry
  // (the neighbor's hash) and we get a single SNR: their RX of us. Our RX
  // of their retransmission comes from packet->getSNR().
  if (_ui && tag != 0 && tag == _ui_trace_ping_tag) {
    _ui_trace_ping_tag = 0;
    const uint8_t snr_count = (path_sz >= 4) ? 0 : (uint8_t)(path_len >> path_sz);
    int8_t their_snr = (snr_count > 0) ? (int8_t)path_snrs[0] : (int8_t)0;
    int8_t our_snr = (int8_t)(packet->getSNR() * 4);
    const int8_t* extra = (snr_count > 1) ? (const int8_t*)&path_snrs[1] : nullptr;
    uint8_t extra_hops = (snr_count > 1) ? (uint8_t)(snr_count - 1) : 0;
    _ui->onTracePingResult(tag, their_snr, our_snr, extra_hops, extra);
    // Don't also push to companion: a UI ping shouldn't leak as if the
    // companion app asked for it. (Companion-initiated traces use a tag
    // that won't collide because we generate _ui_trace_ping_tag with the
    // RNG and clear it after one match.)
    return;
  }
#endif
  if (12 + path_len + (path_len >> path_sz) + 1 > sizeof(out_frame)) {
    MESH_DEBUG_PRINTLN("onTraceRecv(), path_len is too long: %d", (uint32_t)path_len);
    return;
  }
  int i = 0;
  out_frame[i++] = PUSH_CODE_TRACE_DATA;
  out_frame[i++] = 0; // reserved
  out_frame[i++] = path_len;
  out_frame[i++] = flags;
  memcpy(&out_frame[i], &tag, 4);
  i += 4;
  memcpy(&out_frame[i], &auth_code, 4);
  i += 4;
  memcpy(&out_frame[i], path_hashes, path_len);
  i += path_len;

  memcpy(&out_frame[i], path_snrs, path_len >> path_sz);
  i += path_len >> path_sz;
  out_frame[i++] = (int8_t)(packet->getSNR() * 4); // extra/final SNR (to this node)

  if (_serial->isConnected()) {
    _serial->writeFrame(out_frame, i);
  } else {
    MESH_DEBUG_PRINTLN("onTraceRecv(), data received while app offline");
  }
}

uint32_t MyMesh::calcFloodTimeoutMillisFor(uint32_t pkt_airtime_millis) const {
  return SEND_TIMEOUT_BASE_MILLIS + (FLOOD_SEND_TIMEOUT_FACTOR * pkt_airtime_millis);
}
uint32_t MyMesh::calcDirectTimeoutMillisFor(uint32_t pkt_airtime_millis, uint8_t path_len) const {
  // path_len is packed: the hash size sits in the top two bits, the hop count in the rest.
  // Read raw, 12 hops of 2-byte hashes counted as 76 and the app waited six times too long.
  const uint8_t hops = path_len & 0x3F;
  return SEND_TIMEOUT_BASE_MILLIS +
         ((pkt_airtime_millis * DIRECT_SEND_PERHOP_FACTOR + DIRECT_SEND_PERHOP_EXTRA_MILLIS) *
          (hops + 1));
}

void MyMesh::onSendTimeout() {}

MyMesh::MyMesh(mesh::Radio &radio, mesh::RNG &rng, mesh::RTCClock &rtc, SimpleMeshTables &tables, DataStore& store, AbstractUITask* ui)
    : BaseChatMesh(radio, *new ArduinoMillis(), rng, rtc, *new StaticPoolPacketManager(16), tables),
      _serial(NULL), telemetry(MAX_PACKET_PAYLOAD - 4), _store(&store), _ui(ui) {
  _iter_started = false;
  _contact_send_index = 0;
  _contact_list_reply_target = -1;
  _cli_rescue = false;
  offline_queue_len = 0;
  history_count = 0;
  history_head = 0;
  history_next_seq = 0;
  history_num_clients = 0;
  proto_num_clients = 0;
  app_target_ver = 0;
  clearPendingReqs();
  _ui_pending_status = 0;
  memset(expected_ack_table, 0, sizeof(expected_ack_table));
  next_ack_idx = 0;
  sign_data = NULL;
  dirty_contacts_expiry = 0;
  memset(advert_paths, 0, sizeof(advert_paths));
  memset(send_scope.key, 0, sizeof(send_scope.key));
  send_unscoped = false;

  // defaults
  memset(&_prefs, 0, sizeof(_prefs));
  _prefs.airtime_factor = 1.0;
  strcpy(_prefs.node_name, "NONAME");
  _prefs.freq = LORA_FREQ;
  _prefs.sf = LORA_SF;
  _prefs.bw = LORA_BW;
  _prefs.cr = LORA_CR;
  _prefs.tx_power_dbm = LORA_TX_POWER;
  _prefs.gps_enabled = 0;       // GPS disabled by default
  _prefs.gps_interval = 0;      // No automatic GPS updates by default
  //_prefs.rx_delay_base = 10.0f;  enable once new algo fixed
#if defined(USE_SX1262) || defined(USE_SX1268) || defined(USE_LR1110) || defined(USE_LR1121) || defined(USE_LR2021) || defined(RX_BOOSTED_GAIN)
#if defined(SX126X_RX_BOOSTED_GAIN)
  _prefs.rx_boosted_gain = SX126X_RX_BOOSTED_GAIN ? 1 : 0;
#elif defined(RX_BOOSTED_GAIN)
  _prefs.rx_boosted_gain = RX_BOOSTED_GAIN ? 1 : 0;
#else
  _prefs.rx_boosted_gain = 1; // enabled by default
#endif
#endif
}

void MyMesh::applyRadioFromPrefs() {
  // setParams is a multi-step SPI sequence; hold the radio against the buffered-
  // receive drain task so it can't re-arm RX between the steps (no-op when off).
  radio_driver.radioAcquire();
  radio_driver.setParams(_prefs.freq, _prefs.bw, _prefs.sf, _prefs.cr);
  radio_driver.radioRelease();
  radio_driver.setTxPower(_prefs.tx_power_dbm);
#if defined(USE_SX1262) || defined(USE_SX1268) || defined(USE_LR1110) || defined(USE_LR1121) || defined(USE_LR2021) || defined(RX_BOOSTED_GAIN)
  _prefs.rx_boosted_gain = _prefs.rx_boosted_gain ? 1 : 0;
  radio_driver.setRxBoostedGainMode(_prefs.rx_boosted_gain != 0);
  MESH_DEBUG_PRINTLN("RX Boosted Gain Mode: %s",
                     radio_driver.getRxBoostedGainMode() ? "Enabled" : "Disabled");
#endif
}

void MyMesh::setDefaultFloodScope(const char* region_name) {
  // Trim leading/trailing whitespace — a stray space changes the hash and would
  // derive the wrong scope key (the node would never match the region).
  char tag[40] = {0};
  if (region_name) {
    while (*region_name == ' ' || *region_name == '\t') region_name++;
    size_t n = strlen(region_name);
    while (n && (region_name[n-1] == ' '  || region_name[n-1] == '\t' ||
                 region_name[n-1] == '\n' || region_name[n-1] == '\r')) n--;
    // Normalise to a leading '#': a public hashtag region's key is SHA256("#name").
    size_t o = 0;
    if (n && region_name[0] != '#' && o < sizeof(tag)-1) tag[o++] = '#';
    for (size_t i = 0; i < n && o < sizeof(tag)-1; ++i) tag[o++] = region_name[i];
    tag[o] = '\0';
  }
  if (tag[0] == '\0' || (tag[0] == '#' && tag[1] == '\0')) {
    memset(_prefs.default_scope_key, 0, sizeof(_prefs.default_scope_key));   // unscoped
  } else {
    SHA256 sha;
    sha.update(tag, strlen(tag));
    sha.finalize(_prefs.default_scope_key, sizeof(_prefs.default_scope_key));
    send_unscoped = false;   // make sure the scope is actually applied on send
  }
  savePrefs();
}

bool MyMesh::pushChannelScope(const char* region_name) {
  // Mirror setDefaultFloodScope's trim + "#name" normalisation, but derive into
  // the transient send_scope so it applies only to the next channel send.
  char tag[40] = {0};
  if (region_name) {
    while (*region_name == ' ' || *region_name == '\t') region_name++;
    size_t n = strlen(region_name);
    while (n && (region_name[n-1] == ' '  || region_name[n-1] == '\t' ||
                 region_name[n-1] == '\n' || region_name[n-1] == '\r')) n--;
    size_t o = 0;
    if (n && region_name[0] != '#' && o < sizeof(tag)-1) tag[o++] = '#';
    for (size_t i = 0; i < n && o < sizeof(tag)-1; ++i) tag[o++] = region_name[i];
    tag[o] = '\0';
  }
  if (tag[0] == '\0' || (tag[0] == '#' && tag[1] == '\0')) return false;   // no override
  memcpy(&_chan_scope_saved, &send_scope, sizeof(send_scope));
  _chan_scope_saved_unscoped = send_unscoped;
  _chan_scope_pushed = true;
  if (strcmp(tag, "#*") == 0) {   // "*": this channel is unscoped even with a default region (#1020)
    send_unscoped = true;
    return true;
  }
  SHA256 sha;
  sha.update(tag, strlen(tag));
  sha.finalize(send_scope.key, sizeof(send_scope.key));
  send_unscoped = false;
  return true;
}

void MyMesh::popChannelScope() {
  if (!_chan_scope_pushed) return;
  memcpy(&send_scope, &_chan_scope_saved, sizeof(send_scope));
  send_unscoped = _chan_scope_saved_unscoped;
  _chan_scope_pushed = false;
}

void MyMesh::begin(bool has_display) {
  BaseChatMesh::begin();

  if (!_store->loadMainIdentity(self_id)) {
    self_id = radio_new_identity(); // create new random identity
    int count = 0;
    while (count < 10 && (self_id.pub_key[0] == 0x00 || self_id.pub_key[0] == 0xFF)) { // reserved id hashes
      self_id = radio_new_identity();
      count++;
    }
    _store->saveMainIdentity(self_id);
  }

// if name is provided as a build flag, use that as default node name instead
#ifdef ADVERT_NAME
  strcpy(_prefs.node_name, ADVERT_NAME);
#else
  // use hex of first 4 bytes of identity public key as default node name
  char pub_key_hex[10];
  mesh::Utils::toHex(pub_key_hex, self_id.pub_key, 4);
  strcpy(_prefs.node_name, pub_key_hex);
#endif

  // load persisted prefs
  _store->loadPrefs(_prefs, sensors.node_lat, sensors.node_lon);

  // sanitise bad pref values
  _prefs.rx_delay_base = constrain(_prefs.rx_delay_base, 0, 20.0f);
  _prefs.airtime_factor = constrain(_prefs.airtime_factor, 0, 9.0f);
#if defined(USE_LR1110)
  _prefs.freq = constrain(_prefs.freq, 150.0f, 960.0f);
#else
  _prefs.freq = constrain(_prefs.freq, 400.0f, 2500.0f);
#endif
  _prefs.bw = constrain(_prefs.bw, 7.8f, 500.0f);
  _prefs.sf = constrain(_prefs.sf, 5, 12);
  _prefs.cr = constrain(_prefs.cr, 5, 8);
  _prefs.tx_power_dbm = constrain(_prefs.tx_power_dbm, -9, MAX_LORA_TX_POWER);
  _prefs.gps_enabled = constrain(_prefs.gps_enabled, 0, 1);  // Ensure boolean 0 or 1
  _prefs.gps_interval = constrain(_prefs.gps_interval, 0, 86400);  // Max 24 hours
  _prefs.path_hash_mode = constrain(_prefs.path_hash_mode, 0, 2);
  if (_prefs.autoadd_max_hops > 64) {
    _prefs.autoadd_max_hops = 64;
  }

  // #271: bring up the region registry and seed it from what this node is
  // already configured for, so scope naming works out of the box with no list to
  // fill in first. Our own default region is the one we can always name; the UI
  // adds any per-channel scope overrides once those prefs are readable.
  // ensureRegion() is idempotent, so re-running this every boot is a no-op after
  // the first, and a slot once assigned is never renumbered.
  _region_reg.begin(_store->getPrimaryFS());
  if (_prefs.default_scope_name[0]) _region_reg.ensureRegion(_prefs.default_scope_name);

#ifdef BLE_PIN_CODE // 123456 by default
  if (_prefs.ble_pin == 0) {
#ifdef DISPLAY_CLASS
    if (has_display && BLE_PIN_CODE == 123456) {
      StdRNG rng;
      _active_ble_pin = rng.nextInt(100000, 999999); // random pin, generated ONCE
      // Persist it so it stays the SAME across reboots — it used to be re-rolled
      // every boot (ble_pin stayed 0), so a paired phone's saved PIN stopped
      // matching and pairing broke (user report: "BT pin resets sometimes").
      _prefs.ble_pin = _active_ble_pin;
      savePrefs();
    } else {
      _active_ble_pin = BLE_PIN_CODE; // otherwise static pin
    }
#else
    _active_ble_pin = BLE_PIN_CODE; // otherwise static pin
#endif
  } else {
    _active_ble_pin = _prefs.ble_pin;
  }
#else
  _active_ble_pin = 0;
#endif

  resetContacts();
  _store->loadContacts(this);
#if defined(ESP32)
  // The core's bootstrapRTCfromContacts() SETS the clock to the newest contact's lastmod:
  // that claims an external sync, moves a good RTC chip back to it, and pulls the floor
  // down when the chip is ahead (#840). lastmod is only our own earlier clock reading, so
  // treat it like any other own record: it may lift a stale floor a little (a power cut
  // between floor saves), never set the clock.
  if (ensureContacts()) {
    uint32_t latest = 0;
    ContactInfo c;
    ContactsIterator it = startContactsIterator();
    while (it.hasNext(this, c)) if (c.lastmod > latest) latest = c.lastmod;
    rtc_clock.getCurrentTime();   // brings the floor up to now before the window check
    if (latest && rtc_clock.raiseFloorFromLocalRecord(latest)) rtc_clock.seedSystemClock();
  }
#else
  bootstrapRTCfromContacts();
#endif
  addChannel("Public", PUBLIC_GROUP_PSK); // pre-configure Andy's public channel
  _store->loadChannels(this);
  loadSyncHistory();   // app-sync replay ring + client cursors survive a reboot/power cut

  applyRadioFromPrefs();   // freq/bw/sf/cr + TX power + RX-boost (shared with the live UI apply)
#if defined(DISPLAY_CLASS)
  // Boot diag: identity prefix + radio config so we can confirm the touch
  // firmware's pubkey is stable across flashes (replies are addressed to
  // the first byte of our pub_key, so any drift = no inbound) and that
  // freq/SF/BW match the stock firmware we're comparing against.
  if (_ui) {
    char dbg[80];
    snprintf(dbg, sizeof(dbg),
             "ID %02x%02x%02x%02x %.3fMHz sf%u bw%.1f",
             (unsigned)self_id.pub_key[0], (unsigned)self_id.pub_key[1],
             (unsigned)self_id.pub_key[2], (unsigned)self_id.pub_key[3],
             (double)_prefs.freq, (unsigned)_prefs.sf, (double)_prefs.bw);
    _ui->appendDiag(dbg);
  }
#endif

#if defined(ENABLE_ADVERT_ON_BOOT) && ENABLE_ADVERT_ON_BOOT == 1
  // Schedule a flood advert ~6s after boot so peers with auto-add ON learn
  // our current pubkey. Critical for touch firmware where SPIFFS may have
  // been wiped during a flash, leaving prior contacts with a stale pubkey
  // and silently dropping our DMs.
  _boot_advert_due_ms = _ms->getMillis() + 6000UL;
  _boot_advert_done   = false;
#endif
}

const char *MyMesh::getNodeName() {
  return _prefs.node_name;
}
NodePrefs *MyMesh::getNodePrefs() {
  return &_prefs;
}
uint32_t MyMesh::getBLEPin() {
  return _active_ble_pin;
}
// User-chosen pairing code from the touch BLE settings page. Validated to a
// 6-digit value, persisted to _prefs.ble_pin, and applied at the next boot
// (begin() seeds _active_ble_pin from it) — same contract as the companion
// CMD_SET_DEVICE_PIN. Returns false on an out-of-range PIN.
bool MyMesh::setBLEPin(uint32_t pin) {
  // Any 6-digit BLE passkey is valid, INCLUDING ones that start with 0 (e.g.
  // "012345" == 12345) — the UI validates the 6-digit string and displays it
  // zero-padded. Only reject 0 (the "use default/random" sentinel) and values
  // that don't fit in 6 digits.
  if (pin == 0 || pin > 999999) return false;
  _prefs.ble_pin = pin;
  savePrefs();
  return true;
}

struct FreqRange {
  uint32_t lower_freq, upper_freq;
};

static FreqRange repeat_freq_ranges[] = {
  #ifdef ALLOWED_REPEAT_FREQ_RANGE
  ALLOWED_REPEAT_FREQ_RANGE
  #else
  { 433000, 433000 },
  { 869495, 869495 },
  { 918000, 918000 }
  #endif
};

bool MyMesh::isValidClientRepeatFreq(uint32_t f) const {
  for (int i = 0; i < sizeof(repeat_freq_ranges)/sizeof(repeat_freq_ranges[0]); i++) {
    auto r = &repeat_freq_ranges[i];
    if (f >= r->lower_freq && f <= r->upper_freq) return true;
  }
  return false;
}

void MyMesh::startInterface(BaseSerialInterface &serial) {
  _serial = &serial;
  serial.enable();
}

void MyMesh::handleCmdFrame(size_t len) {
  if (cmd_frame[0] == CMD_DEVICE_QUERY && len >= 2) { // sent when app establishes connection
    app_target_ver = cmd_frame[1];                    // which version of protocol does app understand
    char client_id[MAX_CLIENT_ID_LEN + 1];
    _serial->getCurrentClientId(client_id, sizeof(client_id));
    setClientTargetVer(client_id, cmd_frame[1]);      // version per connected client

    int i = 0;
    out_frame[i++] = RESP_CODE_DEVICE_INFO;
    out_frame[i++] = FIRMWARE_VER_CODE;
    // v3+: the contact limit in units of 2, in one byte. The touch boards hold 2000, which
    // wrapped (1000 -> 232, so apps were told 464); 255 (510) is the most the byte can say.
    out_frame[i++] = (uint8_t)(MAX_CONTACTS / 2 > 255 ? 255 : MAX_CONTACTS / 2);
    out_frame[i++] = MAX_GROUP_CHANNELS; // v3+
    memcpy(&out_frame[i], &_prefs.ble_pin, 4);
    i += 4;
    memset(&out_frame[i], 0, 12);
    StrHelper::strzcpy((char *)&out_frame[i], FIRMWARE_BUILD_DATE, 12);
    i += 12;
    StrHelper::strzcpy((char *)&out_frame[i], board.getManufacturerName(), 40);
    i += 40;
    StrHelper::strzcpy((char *)&out_frame[i], FIRMWARE_VERSION, 20);
    i += 20;
    out_frame[i++] = _prefs.client_repeat;   // v9+
    out_frame[i++] = _prefs.path_hash_mode;  // v10+ (matches upstream 1.14 companion protocol)
    _serial->writeFrame(out_frame, i);
  } else if (cmd_frame[0] == CMD_APP_START &&
             len >= 8) { // sent when app establishes connection, respond with node ID
    // Optional client_id: byte 1 = length (0 = none), bytes 2..1+len = client_id. Then app_name.
    char* app_name;
    if (len >= 2 && cmd_frame[1] > 0 && len >= 2 + (size_t)cmd_frame[1]) {
      uint8_t cid_len = cmd_frame[1];
      if (cid_len > MAX_CLIENT_ID_LEN) cid_len = MAX_CLIENT_ID_LEN;
      char cid_buf[MAX_CLIENT_ID_LEN + 1];
      memcpy(cid_buf, &cmd_frame[2], cid_len);
      cid_buf[cid_len] = '\0';
      _serial->setCurrentClientId(cid_buf);
      app_name = (char*)&cmd_frame[2 + cmd_frame[1]];
    } else {
      app_name = (char*)&cmd_frame[8];
    }
    cmd_frame[len] = 0; // make app_name null terminated
    MESH_DEBUG_PRINTLN("App %s connected", app_name);
    char client_id[MAX_CLIENT_ID_LEN + 1];
    _serial->getCurrentClientId(client_id, sizeof(client_id));
    setClientAppName(client_id, app_name);

    _iter_started = false; // stop any left-over ContactsIterator
    int i = 0;
    out_frame[i++] = RESP_CODE_SELF_INFO;
    out_frame[i++] = ADV_TYPE_CHAT; // what this node Advert identifies as (maybe node's pronouns too?? :-)
    out_frame[i++] = _prefs.tx_power_dbm;
    out_frame[i++] = MAX_LORA_TX_POWER;
    memcpy(&out_frame[i], self_id.pub_key, PUB_KEY_SIZE);
    i += PUB_KEY_SIZE;

    int32_t lat, lon;
    lat = (sensors.node_lat * 1000000.0);
    lon = (sensors.node_lon * 1000000.0);
    memcpy(&out_frame[i], &lat, 4);
    i += 4;
    memcpy(&out_frame[i], &lon, 4);
    i += 4;
    out_frame[i++] = _prefs.multi_acks; // new v7+
    out_frame[i++] = _prefs.advert_loc_policy;
    out_frame[i++] = (_prefs.telemetry_mode_env << 4) | (_prefs.telemetry_mode_loc << 2) |
                     (_prefs.telemetry_mode_base); // v5+
    out_frame[i++] = _prefs.manual_add_contacts;

    uint32_t freq = _prefs.freq * 1000;
    memcpy(&out_frame[i], &freq, 4);
    i += 4;
    uint32_t bw = _prefs.bw * 1000;
    memcpy(&out_frame[i], &bw, 4);
    i += 4;
    out_frame[i++] = _prefs.sf;
    out_frame[i++] = _prefs.cr;

    int tlen = strlen(_prefs.node_name); // revisit: UTF_8 ??
    memcpy(&out_frame[i], _prefs.node_name, tlen);
    i += tlen;
    _serial->writeFrame(out_frame, i);
  } else if (cmd_frame[0] == CMD_RUN_CLI_COMMAND && len >= 3) { // V14+ (MeshCore 1.18)
    int i = 1;
    char *text = (char *)&cmd_frame[i];
    int tlen = len - i;
    text[tlen] = 0; // ensure null

    reply_buf[0] = 0;
    if (!handleCommand(text, 0, reply_buf)) {
      strcat(reply_buf, "Unknown command");   // reply_buf may have cmd prefix from 'text'
    }
    out_frame[0] = RESP_CODE_CLI_REPLY;
    int rlen = strlen(reply_buf);
    memcpy(&out_frame[1], reply_buf, rlen);
    _serial->writeFrame(out_frame, 1 + rlen);
  } else if (cmd_frame[0] == CMD_SEND_TXT_MSG && len >= 14) {
    int i = 1;
    uint8_t txt_type = cmd_frame[i++];
    uint8_t attempt = cmd_frame[i++];
    uint32_t msg_timestamp;
    memcpy(&msg_timestamp, &cmd_frame[i], 4);
    i += 4;
    uint8_t *pub_key_prefix = &cmd_frame[i];
    i += 6;
    if (isMeshcomodRecipient(pub_key_prefix)) {
      char *text = (char *)&cmd_frame[i];
      int tlen = len - i;
      uint32_t expected_ack = msg_timestamp ? msg_timestamp : getRTCClock()->getCurrentTimeUnique();
      uint32_t est_timeout = 1;
      out_frame[0] = RESP_CODE_SENT;
      out_frame[1] = 0; // local handling, not flood
      memcpy(&out_frame[2], &expected_ack, 4);
      memcpy(&out_frame[6], &est_timeout, 4);
      _serial->writeFrame(out_frame, 10);
      // Immediately confirm local command "delivery" so companion UI doesn't keep retrying.
      uint8_t confirmed[9];
      confirmed[0] = PUSH_CODE_SEND_CONFIRMED;
      uint32_t trip_time = 0;
      memcpy(&confirmed[1], &expected_ack, 4);
      memcpy(&confirmed[5], &trip_time, 4);
      _serial->writeFrame(confirmed, sizeof(confirmed));
      if (tlen > 0) {
        text[tlen] = 0;
        if (!isMeshcomodDuplicate(msg_timestamp, text)) {
          rememberMeshcomodCommand(msg_timestamp, text);
          handleMeshcomodCommand(text, tlen);
        }
      } else {
        pushMeshcomodReply("usage: wifi help");
      }
    } else {
    ContactInfo *recipient = lookupContactByPubKey(pub_key_prefix, 6);
    if (recipient && (txt_type == TXT_TYPE_PLAIN || txt_type == TXT_TYPE_CLI_DATA || txt_type == TXT_TYPE_CLI_COMMAND)) {
      char *text = (char *)&cmd_frame[i];
      int tlen = len - i;
      uint32_t est_timeout;
      text[tlen] = 0; // ensure null
      int result;
      uint32_t expected_ack;
      bool skip_radio_send = false;
      if (txt_type == TXT_TYPE_PLAIN) {
        uint32_t body_crc = 0;
        mesh::Utils::sha256((uint8_t*)&body_crc, 4, (const uint8_t*)text, tlen);
        uint32_t now_ms = millis();
        // The same frame again (same attempt number) is a transport duplicate: answer it
        // locally and do not transmit. An app RETRY keeps the timestamp and text but bumps
        // the attempt (MeshCore-One does), and must go out: matching without the attempt
        // swallowed a whole retry ladder, flood fallback included, while the app was told
        // the message had been flooded (#636).
        if (msg_timestamp != 0 &&
            msg_timestamp == s_last_cmd_txt_ts &&
            attempt == s_last_cmd_txt_attempt &&
            memcmp(pub_key_prefix, s_last_cmd_txt_pub6, sizeof(s_last_cmd_txt_pub6)) == 0 &&
            body_crc == s_last_cmd_txt_body_crc &&
            (uint32_t)(now_ms - s_last_cmd_txt_seen_ms) < 30000UL) {
          skip_radio_send = true;
          expected_ack = s_last_cmd_txt_ack;
          est_timeout = s_last_cmd_txt_est_timeout;
          result = s_last_cmd_txt_flood ? MSG_SEND_SENT_FLOOD : MSG_SEND_SENT_DIRECT;
        } else {
          s_last_cmd_txt_ts = msg_timestamp;
          s_last_cmd_txt_attempt = attempt;
          memcpy(s_last_cmd_txt_pub6, pub_key_prefix, sizeof(s_last_cmd_txt_pub6));
          s_last_cmd_txt_body_crc = body_crc;
          s_last_cmd_txt_seen_ms = now_ms;
        }
      }
      // CLI_COMMAND (1.18) targets a companion's remote CLI; CLI_DATA a repeater's admin CLI.
      if (txt_type == TXT_TYPE_CLI_DATA || txt_type == TXT_TYPE_CLI_COMMAND) {
        msg_timestamp = getRTCClock()->getCurrentTimeUnique(); // Use node's RTC instead of app timestamp to avoid tripping replay protection
        TxtTxDebugInfo dbg{};
        result = sendCommandData(*recipient, msg_timestamp, attempt, txt_type, text, est_timeout, nullptr, &dbg);
        expected_ack = 0; // no Ack expected
        if (_ui) {
          char line[160];
          snprintf(line, sizeof(line), "TX CMD src=CMD_SEND_TXT_MSG kind=CLI ts=%lu att=%u r=%d h=%08lX core_ts=%lu core_att=%u",
                   static_cast<unsigned long>(msg_timestamp),
                   static_cast<unsigned>(attempt),
                   result,
                   static_cast<unsigned long>(dbg.packet_hash4),
                   static_cast<unsigned long>(dbg.uniq_ts),
                   static_cast<unsigned>(dbg.uniq_attempt));
          _ui->appendDiag(line);
        }
      } else if (!skip_radio_send) {
        if (recipient->type == ADV_TYPE_REPEATER && isRepeaterPingCmd(text)) {
          result = uiSendRepeaterDmPing(*recipient, expected_ack, est_timeout);
        } else {
          // Force node-side unique timestamp for plain sends as well.
          // Some clients may resend/reuse app timestamps, which can cause repeated packet hashes
          // and replay-like suppression on receivers.
          msg_timestamp = getRTCClock()->getCurrentTimeUnique();
          uint32_t tx_hash4 = 0;
          TxtTxDebugInfo dbg{};
          result = sendMessage(*recipient, msg_timestamp, attempt, text, expected_ack, est_timeout, &tx_hash4, &dbg);
          if (_ui) {
            char line[192];
            snprintf(line, sizeof(line), "TX CMD src=CMD_SEND_TXT_MSG kind=PLAIN ts=%lu att=%u r=%d ack=%lu h=%08lX core_ts=%lu core_att=%u n=%u",
                     static_cast<unsigned long>(msg_timestamp), static_cast<unsigned>(attempt), result,
                     static_cast<unsigned long>(expected_ack),
                     static_cast<unsigned long>(tx_hash4),
                     static_cast<unsigned long>(dbg.uniq_ts),
                     static_cast<unsigned>(dbg.uniq_attempt),
                     static_cast<unsigned>(dbg.nonce));
            _ui->appendDiag(line);
          }
        }
      }
      if (result == MSG_SEND_FAILED) {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      } else {
        if (txt_type == TXT_TYPE_PLAIN && !skip_radio_send) {
          s_last_cmd_txt_ack = expected_ack;
          s_last_cmd_txt_est_timeout = est_timeout;
          s_last_cmd_txt_flood = (result == MSG_SEND_SENT_FLOOD);
        }
        if (expected_ack) {
          uiRegisterExpectedAck(expected_ack, recipient->id.pub_key);
        }

        out_frame[0] = RESP_CODE_SENT;
        out_frame[1] = (result == MSG_SEND_SENT_FLOOD) ? 1 : 0;
        memcpy(&out_frame[2], &expected_ack, 4);
        memcpy(&out_frame[6], &est_timeout, 4);
        _serial->writeFrame(out_frame, 10);
        // Mirror the app-sent DM into the on-device touch UI so it shows there too (#46). First
        // handling only — a transport/client retry (skip_radio_send) was already mirrored.
        if (_ui && !skip_radio_send && recipient)
          _ui->appSentMsgToContact(recipient->id.pub_key, recipient->name, text, expected_ack);

        // Do not synthesize a private-message "recv" frame from self. That frame has no recipient
        // context and can be rendered by clients as a chat with self.
      }
    } else {
      writeErrFrame(recipient == NULL
                        ? ERR_CODE_NOT_FOUND
                        : ERR_CODE_UNSUPPORTED_CMD); // unknown recipient, or unsupported TXT_TYPE_*
    }
    }
  } else if (cmd_frame[0] == CMD_SEND_CHANNEL_TXT_MSG && len >= 7) { // send GroupChannel msg; shorter frames would make len - i negative (#953)
    int i = 1;
    uint8_t txt_type = cmd_frame[i++]; // should be TXT_TYPE_PLAIN
    uint8_t channel_idx = cmd_frame[i++];
    uint32_t msg_timestamp;
    memcpy(&msg_timestamp, &cmd_frame[i], 4);
    i += 4;
    const char *text = (char *)&cmd_frame[i];

    if (txt_type != TXT_TYPE_PLAIN) {
      writeErrFrame(ERR_CODE_UNSUPPORTED_CMD);
    } else {
      ChannelDetails channel;
      // getChannel() succeeds for ANY in-range index, including a slot that was
      // never configured — whose secret is all zeroes. Transmitting on one sends
      // a group message encrypted with an all-zero key, which every OTHER device
      // then decrypts against its own spare empty slot and files under a nameless
      // "#unknown" thread (#260). An app whose channel list is out of step with
      // the device's slots must get an error, not a broadcast nobody can attribute.
      bool success = getChannel(channel_idx, channel) && channelSlotConfigured(channel);
      if (success) {
#if defined(ESP32) && defined(HAS_TOUCH_UI)
        // The channel's own region scope, as the on-device composer, web remote,
        // terminal and Lua sends use (#614); without it the post went out on the
        // default scope.
        char chan_rgn[TOUCH_REGION_SCOPE_MAXLEN] = {0};
        touchPrefsGetChannelScope(channel_idx, chan_rgn, sizeof(chan_rgn));
        const bool pushed = pushChannelScope(chan_rgn);
#endif
        success = sendGroupMessage(msg_timestamp, channel.channel, _prefs.node_name, text, len - i);
#if defined(ESP32) && defined(HAS_TOUCH_UI)
        if (pushed) popChannelScope();
#endif
      }
      if (success) {
        writeOKFrame();
        // Mirror the app-sent channel message into the on-device touch UI — the channel-send path
        // otherwise never shows companion-originated channel sends on screen (the DM path does, via
        // appSentMsgToContact). NUL-terminate the text in-place first, exactly as the DM path does.
        // ALL boards — this sat behind HAS_TANMATSU from its beta_17 birth, so T-Deck/V4 users
        // never saw their own app-sent channel posts on the device. Repeater echoes of our own
        // flood can't double the bubble: the dispatcher's seen-packet table drops them pre-ingest.
        if (_ui) { cmd_frame[len] = 0; _ui->appSentMsgToChannel(channel.name, text); }
        // Sent channel messages are not added to shared history / broadcast: channel_idx and
        // frame format are device-specific and clients (e.g. HA) without channel support can
        // misparse or show "text as sender"; also avoids failed-to-sync when versions differ.
      } else {
        writeErrFrame(ERR_CODE_NOT_FOUND); // bad channel_idx
      }
    }
  } else if (cmd_frame[0] == CMD_SEND_CHANNEL_DATA && len > 5) { // send GroupChannel datagram
    if (len < 4) {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
      return;
    }
    int i = 1;
    uint8_t channel_idx = cmd_frame[i++];
    uint8_t path_len = cmd_frame[i++];

    // validate path len, allowing 0xFF for flood
    if (!mesh::Packet::isValidPathLen(path_len) && path_len != OUT_PATH_UNKNOWN) {
      MESH_DEBUG_PRINTLN("CMD_SEND_CHANNEL_DATA invalid path size: %d", path_len);
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
      return;
    }

    // parse provided path if not flood
    uint8_t path[MAX_PATH_SIZE];
    if (path_len != OUT_PATH_UNKNOWN) {
      i += mesh::Packet::writePath(path, &cmd_frame[i], path_len);
    }

    uint16_t data_type = ((uint16_t)cmd_frame[i]) | (((uint16_t)cmd_frame[i + 1]) << 8);
    i += 2;
    const uint8_t *payload = &cmd_frame[i];
    int payload_len = (len > (size_t)i) ? (int)(len - i) : 0;

    ChannelDetails channel;
    if (!getChannel(channel_idx, channel)) {
      writeErrFrame(ERR_CODE_NOT_FOUND); // bad channel_idx
    } else if (data_type == DATA_TYPE_RESERVED) {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    } else if (payload_len > MAX_GROUP_DATA_LENGTH) {
      MESH_DEBUG_PRINTLN("CMD_SEND_CHANNEL_DATA payload too long: %d > %d", payload_len, MAX_GROUP_DATA_LENGTH);
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    } else if (sendGroupData(channel.channel, path, path_len, data_type, payload, payload_len)) {
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_TABLE_FULL);
    }
  } else if (cmd_frame[0] == CMD_GET_CONTACTS) { // get Contact list
    if (_iter_started) {
      writeErrFrame(ERR_CODE_BAD_STATE); // iterator is currently busy
    } else {
      if (len >= 5) { // has optional 'since' param
        memcpy(&_iter_filter_since, &cmd_frame[1], 4);
      } else {
        _iter_filter_since = 0;
      }

      uint8_t reply[5];
      reply[0] = RESP_CODE_CONTACTS_START;
      uint32_t count = getNumContacts(); // total, NOT filtered count
      memcpy(&reply[1], &count, 4);
      // Save reply target so CONTACT/END go to same client (WS/TCP) even if next checkRecvFrame overwrites it
      _contact_list_reply_target = _serial->getReplyTarget();
      size_t start_ret = _serial->writeFrame(reply, 5);
      _contact_send_index = 0;
      // No debug prints here: companion stream must be binary-only (no ASCII in same transport as protocol frames)

      // start iterator
      _iter = startContactsIterator();
      _iter_started = true;
      _most_recent_lastmod = 0;
    }
  } else if (cmd_frame[0] == CMD_SET_ADVERT_NAME && len >= 2) {
    int nlen = len - 1;
    if (nlen > sizeof(_prefs.node_name) - 1) nlen = sizeof(_prefs.node_name) - 1; // max len
    memcpy(_prefs.node_name, &cmd_frame[1], nlen);
    _prefs.node_name[nlen] = 0; // null terminator
    savePrefs();
    writeOKFrame();
  } else if (cmd_frame[0] == CMD_SET_ADVERT_LATLON && len >= 9) {
    int32_t lat, lon, alt = 0;
    memcpy(&lat, &cmd_frame[1], 4);
    memcpy(&lon, &cmd_frame[5], 4);
    if (len >= 13) {
      memcpy(&alt, &cmd_frame[9], 4); // for FUTURE support
    }
    if (lat <= 90 * 1E6 && lat >= -90 * 1E6 && lon <= 180 * 1E6 && lon >= -180 * 1E6) {
      sensors.node_lat = ((double)lat) / 1000000.0;
      sensors.node_lon = ((double)lon) / 1000000.0;
      savePrefs();
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG); // invalid geo coordinate
    }
  } else if (cmd_frame[0] == CMD_GET_DEVICE_TIME) {
    uint8_t reply[5];
    reply[0] = RESP_CODE_CURR_TIME;
    uint32_t now = getRTCClock()->getCurrentTime();
    memcpy(&reply[1], &now, 4);
    _serial->writeFrame(reply, 5);
  } else if (cmd_frame[0] == CMD_SET_DEVICE_TIME && len >= 5) {
    uint32_t secs;
    memcpy(&secs, &cmd_frame[1], 4);
    uint32_t curr = getRTCClock()->getCurrentTime();
    if (secs >= curr) {
      getRTCClock()->setCurrentTime(secs);
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    }
  } else if (cmd_frame[0] == CMD_SEND_SELF_ADVERT) {
    mesh::Packet* pkt;
    if (_prefs.advert_loc_policy == ADVERT_LOC_NONE) {
      pkt = createSelfAdvert(_prefs.node_name);
    } else {
      { double alat = sensors.node_lat, alon = sensors.node_lon;
        advertPosition(alat, alon);
        pkt = createSelfAdvert(_prefs.node_name, alat, alon); }
    }
    if (pkt) {
      if (len >= 2 && cmd_frame[1] == 1) { // optional param (1 = flood, 0 = zero hop)
        TransportKey default_scope;
        memcpy(&default_scope.key, _prefs.default_scope_key, sizeof(default_scope.key));
        sendFloodScoped(default_scope, pkt, 0);
      } else {
        sendZeroHop(pkt);
      }
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_TABLE_FULL);
    }
  } else if (cmd_frame[0] == CMD_RESET_PATH && len >= 1 + 32) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    if (recipient) {
      recipient->out_path_len = -1;
      s_last_cmd_txt_ts = 0;   // the send that follows a path reset always goes out (flood)
      // recipient->lastmod = ??   shouldn't be needed, app already has this version of contact
      dirty_contacts_expiry = futureMillis(LAZY_CONTACTS_WRITE_DELAY);
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // unknown contact
    }
  } else if (cmd_frame[0] == CMD_ADD_UPDATE_CONTACT && len >= 1 + 32 + 2 + 1) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    uint32_t last_mod = getRTCClock()->getCurrentTime();  // fallback value if not present in cmd_frame
    if (recipient) {
      updateContactFromFrame(*recipient, last_mod, cmd_frame, len);
      recipient->lastmod = last_mod;
      dirty_contacts_expiry = futureMillis(LAZY_CONTACTS_WRITE_DELAY);
      writeOKFrame();
    } else {
      ContactInfo contact;
      updateContactFromFrame(contact, last_mod, cmd_frame, len);
      contact.lastmod = last_mod;
      contact.sync_since = 0;
      if (addContact(contact)) {
        dirty_contacts_expiry = futureMillis(LAZY_CONTACTS_WRITE_DELAY);
#ifdef DISPLAY_CLASS
        // Tell the touch UI to refresh its thread list immediately so the new
        // contact's DM shows up in Chats without waiting for the periodic poll.
        if (_ui) _ui->onThreadsChanged();
#endif
        writeOKFrame();
      } else {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      }
    }
  } else if (cmd_frame[0] == CMD_REMOVE_CONTACT) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    if (recipient && removeContact(*recipient)) {
      _store->deleteBlobByKey(pub_key, PUB_KEY_SIZE);
      dirty_contacts_expiry = futureMillis(LAZY_CONTACTS_WRITE_DELAY);
#ifdef DISPLAY_CLASS
      // Removing a contact drops its DM thread from the Chats list — ping
      // the UI so it picks the change up immediately.
      if (_ui) _ui->onThreadsChanged();
#endif
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // not found, or unable to remove
    }
  } else if (cmd_frame[0] == CMD_SHARE_CONTACT) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    if (recipient) {
      if (shareContactZeroHop(*recipient)) {
        writeOKFrame();
      } else {
        writeErrFrame(ERR_CODE_TABLE_FULL); // unable to send
      }
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND);
    }
  } else if (cmd_frame[0] == CMD_GET_CONTACT_BY_KEY) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *contact = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    if (contact) {
      writeContactRespFrame(RESP_CODE_CONTACT, *contact);
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // not found
    }
  } else if (cmd_frame[0] == CMD_EXPORT_CONTACT) {
    if (len < 1 + PUB_KEY_SIZE) {
      // export SELF
      mesh::Packet* pkt;
      if (_prefs.advert_loc_policy == ADVERT_LOC_NONE) {
        pkt = createSelfAdvert(_prefs.node_name);
      } else {
        { double alat = sensors.node_lat, alon = sensors.node_lon;
        advertPosition(alat, alon);
        pkt = createSelfAdvert(_prefs.node_name, alat, alon); }
      }
      if (pkt) {
        pkt->header |= ROUTE_TYPE_FLOOD; // would normally be sent in this mode

        out_frame[0] = RESP_CODE_EXPORT_CONTACT;
        uint8_t out_len = pkt->writeTo(&out_frame[1]);
        releasePacket(pkt); // undo the obtainNewPacket()
        _serial->writeFrame(out_frame, out_len + 1);
      } else {
        writeErrFrame(ERR_CODE_TABLE_FULL); // Error
      }
    } else {
      uint8_t *pub_key = &cmd_frame[1];
      ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
      uint8_t out_len;
      if (recipient && (out_len = exportContact(*recipient, &out_frame[1])) > 0) {
        out_frame[0] = RESP_CODE_EXPORT_CONTACT;
        _serial->writeFrame(out_frame, out_len + 1);
      } else {
        writeErrFrame(ERR_CODE_NOT_FOUND); // not found
      }
    }
  } else if (cmd_frame[0] == CMD_IMPORT_CONTACT && len > 2 + 32 + 64) {
    if (importContact(&cmd_frame[1], len - 1)) {
#ifdef DISPLAY_CLASS
      // Imported contact = a new DM thread. Ping the UI so it picks it up
      // immediately instead of after the next 4 s mesh-refresh tick.
      if (_ui) _ui->onThreadsChanged();
#endif
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    }
  } else if (cmd_frame[0] == CMD_SYNC_SINCE) {
    if (len >= 5) {
      uint32_t T;
      memcpy(&T, &cmd_frame[1], 4);
      sendSyncSinceDelta(T);
    } else {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    }
  } else if (cmd_frame[0] == CMD_SYNC_NEXT_MESSAGE) {
    char client_id[MAX_CLIENT_ID_LEN + 1];
    _serial->getCurrentClientId(client_id, sizeof(client_id));
#if COMPANION_SYNC_DEBUG
    g_sync_dbg.req++;
#endif
    uint32_t sent_seq = 0;
    int out_len = getNextFromHistoryForClient(client_id, out_frame, &sent_seq, false);
    const bool had_history_frame = (out_len > 0);
#if COMPANION_SYNC_DEBUG
    if (had_history_frame) g_sync_dbg.had_frame++;
    else g_sync_dbg.no_more++;
#endif
    uint8_t send_buf[MAX_FRAME_SIZE];
    const uint8_t* send_ptr = out_frame;
    if (out_len <= 0) {
      out_frame[0] = RESP_CODE_NO_MORE_MESSAGES;
      out_len = 1;
    } else {
      int adapted_len = adaptHistoryFrameForClient(client_id, out_frame, out_len, send_buf);
      if (adapted_len > 0) {
        send_ptr = send_buf;
        out_len = adapted_len;
      }
    }
    size_t to_send = (size_t)out_len;
    // Retry write so transient full buffers (TCP/BLE) don't cause client timeout
    const int max_retries = 10;
    bool sent_ok = false;
    for (int r = 0; r < max_retries; r++) {
      if (_serial->writeFrame(send_ptr, to_send) == to_send) {
        sent_ok = true;
#if COMPANION_SYNC_DEBUG
        g_sync_dbg.write_ok++;
        g_sync_dbg.retries += (uint32_t)r;
        SYNC_DEBUG_PRINTLN("resp client=%s had=%d code=%u len=%u seq=%lu retry=%d",
                           client_id, had_history_frame ? 1 : 0,
                           (unsigned)send_ptr[0], (unsigned)to_send,
                           (unsigned long)sent_seq, r);
        if (r > 0) {
          SYNC_DEBUG_PRINTLN("retry_ok client=%s retries=%d had=%d len=%u seq=%lu",
                             client_id, r, had_history_frame ? 1 : 0, (unsigned)to_send,
                             (unsigned long)sent_seq);
        }
        if ((g_sync_dbg.req % 100u) == 0u) {
          SYNC_DEBUG_PRINTLN("summary req=%lu had=%lu no_more=%lu ok=%lu fail=%lu retries=%lu",
                             (unsigned long)g_sync_dbg.req, (unsigned long)g_sync_dbg.had_frame,
                             (unsigned long)g_sync_dbg.no_more, (unsigned long)g_sync_dbg.write_ok,
                             (unsigned long)g_sync_dbg.write_fail, (unsigned long)g_sync_dbg.retries);
        }
#endif
        if (had_history_frame) commitHistoryForClient(client_id, sent_seq);
#ifdef DISPLAY_CLASS
        if (_ui && had_history_frame) _ui->msgRead(history_count);
#endif
        break;
      }
      if (r < max_retries - 1) delay(25);
    }
#if COMPANION_SYNC_DEBUG
    if (!sent_ok) {
      g_sync_dbg.write_fail++;
      SYNC_DEBUG_PRINTLN("write_fail client=%s had=%d len=%u seq=%lu req=%lu",
                         client_id, had_history_frame ? 1 : 0, (unsigned)to_send, (unsigned long)sent_seq,
                         (unsigned long)g_sync_dbg.req);
    }
#endif
  } else if (cmd_frame[0] == CMD_SET_RADIO_PARAMS) {
    int i = 1;
    uint32_t freq;
    memcpy(&freq, &cmd_frame[i], 4);
    i += 4;
    uint32_t bw;
    memcpy(&bw, &cmd_frame[i], 4);
    i += 4;
    uint8_t sf = cmd_frame[i++];
    uint8_t cr = cmd_frame[i++];
    uint8_t repeat = 0;  // default - false
    if (len > i) {
      repeat = cmd_frame[i++];   // FIRMWARE_VER_CODE  9+
    }

    if (repeat && !isValidClientRepeatFreq(freq)) {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
#if defined(USE_LR1110)
    } else if (freq >= 150000 && freq <= 960000 && sf >= 5 && sf <= 12 && cr >= 5 && cr <= 8 && bw >= 7000 &&
        bw <= 500000) {
#else
    } else if (freq >= 300000 && freq <= 2500000 && sf >= 5 && sf <= 12 && cr >= 5 && cr <= 8 && bw >= 7000 &&
        bw <= 500000) {
#endif
      _prefs.sf = sf;
      _prefs.cr = cr;
      _prefs.freq = (float)freq / 1000.0;
      _prefs.bw = (float)bw / 1000.0;
      _prefs.client_repeat = repeat;
      savePrefs();

      radio_driver.radioAcquire();   // hold off the RX drain task mid-sequence (no-op when off)
      radio_driver.setParams(_prefs.freq, _prefs.bw, _prefs.sf, _prefs.cr);
#if defined(USE_SX1262) || defined(USE_SX1268) || defined(USE_LR1110) || defined(USE_LR1121) || defined(USE_LR2021) || defined(SX126X_RX_BOOSTED_GAIN) || defined(RX_BOOSTED_GAIN)
      radio_driver.setRxBoostedGainMode(_prefs.rx_boosted_gain != 0);
#endif
      radio_driver.radioRelease();
      MESH_DEBUG_PRINTLN("OK: CMD_SET_RADIO_PARAMS: f=%d, bw=%d, sf=%d, cr=%d", freq, bw, (uint32_t)sf,
                         (uint32_t)cr);

      writeOKFrame();
    } else {
      MESH_DEBUG_PRINTLN("Error: CMD_SET_RADIO_PARAMS: f=%d, bw=%d, sf=%d, cr=%d", freq, bw, (uint32_t)sf,
                         (uint32_t)cr);
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    }
  } else if (cmd_frame[0] == CMD_SET_RADIO_TX_POWER) {
    int8_t power = (int8_t)cmd_frame[1];
    if (power < -9 || power > MAX_LORA_TX_POWER) {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    } else {
      _prefs.tx_power_dbm = power;
      savePrefs();
      radio_driver.setTxPower(_prefs.tx_power_dbm);
      writeOKFrame();
    }
  } else if (cmd_frame[0] == CMD_SET_TUNING_PARAMS) {
    int i = 1;
    uint32_t rx, af;
    memcpy(&rx, &cmd_frame[i], 4);
    i += 4;
    memcpy(&af, &cmd_frame[i], 4);
    i += 4;
    _prefs.rx_delay_base = ((float)rx) / 1000.0f;
    _prefs.airtime_factor = ((float)af) / 1000.0f;
    savePrefs();
    writeOKFrame();
  } else if (cmd_frame[0] == CMD_GET_TUNING_PARAMS) {
    uint32_t rx = _prefs.rx_delay_base * 1000, af = _prefs.airtime_factor * 1000;
    int i = 0;
    out_frame[i++] = RESP_CODE_TUNING_PARAMS;
    memcpy(&out_frame[i], &rx, 4); i += 4;
    memcpy(&out_frame[i], &af, 4); i += 4;
    _serial->writeFrame(out_frame, i);
  } else if (cmd_frame[0] == CMD_SET_OTHER_PARAMS) {
    _prefs.manual_add_contacts = cmd_frame[1];
    if (len >= 3) {
      _prefs.telemetry_mode_base = cmd_frame[2] & 0x03; // v5+
      _prefs.telemetry_mode_loc = (cmd_frame[2] >> 2) & 0x03;
      _prefs.telemetry_mode_env = (cmd_frame[2] >> 4) & 0x03;

      if (len >= 4) {
        _prefs.advert_loc_policy = cmd_frame[3];
        if (len >= 5) {
          _prefs.multi_acks = cmd_frame[4];
        }
      }
    }
    savePrefs();
    writeOKFrame();
  } else if (cmd_frame[0] == CMD_SET_PATH_HASH_MODE && cmd_frame[1] == 0 && len >= 3) {
    if (cmd_frame[2] >= 3) {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    } else {
      _prefs.path_hash_mode = cmd_frame[2];
      savePrefs();
      writeOKFrame();
    }
  } else if (cmd_frame[0] == CMD_REBOOT && memcmp(&cmd_frame[1], "reboot", 6) == 0) {
    if (dirty_contacts_expiry) { // is there are pending dirty contacts write needed?
      saveContacts();
    }
    // The app's reboot button must not drop chat history: the touch UI's writes
    // are lazy (up to ~30 s apart on the deep SD ring), so flush synchronously
    // first — the same contract the on-device power menu honors. Skipping this
    // was the "read and unread messages deleted after a manual reboot" report.
    if (_ui) _ui->persistHistoryNow();
    persistSyncHistoryNow();   // and the app-sync replay ring
    persistProtocolClockBeforeReset(getRTCClock());
    board.reboot();
  } else if (cmd_frame[0] == CMD_GET_BATT_AND_STORAGE) {
    uint8_t reply[11];
    int i = 0;
    reply[i++] = RESP_CODE_BATT_AND_STORAGE;
    uint16_t battery_millivolts = board.getBattMilliVolts();
    uint32_t used = _store->getStorageUsedKb();
    uint32_t total = _store->getStorageTotalKb();
    memcpy(&reply[i], &battery_millivolts, 2); i += 2;
    memcpy(&reply[i], &used, 4); i += 4;
    memcpy(&reply[i], &total, 4); i += 4;
    _serial->writeFrame(reply, i);
  } else if (cmd_frame[0] == CMD_EXPORT_PRIVATE_KEY) {
#if ENABLE_PRIVATE_KEY_EXPORT
    uint8_t reply[65];
    reply[0] = RESP_CODE_PRIVATE_KEY;
    self_id.writeTo(&reply[1], 64);
    _serial->writeFrame(reply, 65);
#else
    writeDisabledFrame();
#endif
  } else if (cmd_frame[0] == CMD_IMPORT_PRIVATE_KEY && len >= 65) {
#if ENABLE_PRIVATE_KEY_IMPORT
    if (!mesh::LocalIdentity::validatePrivateKey(&cmd_frame[1])) {
        writeErrFrame(ERR_CODE_ILLEGAL_ARG); // invalid key
    } else {
        mesh::LocalIdentity identity;
        identity.readFrom(&cmd_frame[1], 64);
        if (_store->saveMainIdentity(identity)) {
          self_id = identity;
          writeOKFrame();
          // re-load contacts, to invalidate ecdh shared_secrets
          resetContacts();
          _store->loadContacts(this);
        } else {
          writeErrFrame(ERR_CODE_FILE_IO_ERROR);
        }
    }
#else
    writeDisabledFrame();
#endif
  } else if (cmd_frame[0] == CMD_SEND_RAW_DATA && len >= 6) {
    int i = 1;
    uint8_t path_len = cmd_frame[i++];
    if (mesh::Packet::isValidPathLen(path_len)) {
      // MeshCore 1.18: path_len encodes the hash size too (multi-byte path hashes);
      // writePath decodes it and says how many bytes the path took. An empty path is
      // 0 and consumes nothing, so path_len == 0 still means empty below.
      uint8_t path[MAX_PATH_SIZE];
      i += mesh::Packet::writePath(path, &cmd_frame[i], path_len);
      // Companion OTA panel currently sends `ota url ...` using CMD_SEND_RAW_DATA with empty path.
      // Treat zero-path ASCII `ota ...` as a local meshcomod command.
      if (path_len == 0 && i < (int)len) {
        char local_cmd[220];
        int payload_len = (int)len - i;
        if (payload_len >= (int)sizeof(local_cmd)) payload_len = (int)sizeof(local_cmd) - 1;
        memcpy(local_cmd, &cmd_frame[i], (size_t)payload_len);
        local_cmd[payload_len] = '\0';
        // Drop trailing NULs/whitespace from transport payload.
        while (payload_len > 0 &&
               (local_cmd[payload_len - 1] == '\0' || local_cmd[payload_len - 1] == '\r' ||
                local_cmd[payload_len - 1] == '\n' || local_cmd[payload_len - 1] == ' ' ||
                local_cmd[payload_len - 1] == '\t')) {
          local_cmd[--payload_len] = '\0';
        }
        const char* cp = local_cmd;
        while (*cp == ' ' || *cp == '\t') cp++;
        if (strncasecmp(cp, "ota", 3) == 0 && (cp[3] == '\0' || cp[3] == ' ' || cp[3] == '\t')) {
          // Acknowledge before synchronous OTA (same pattern as meshcomod TXT: SENT + confirmed first).
          int j = 0;
          out_frame[j++] = PUSH_CODE_BINARY_RESPONSE;
          out_frame[j++] = 0;
          uint32_t tag = 0;
          memcpy(&out_frame[j], &tag, 4);
          j += 4;
          const char *line = "OTA command accepted";
          int ll = (int)strlen(line);
          if (j + ll > MAX_FRAME_SIZE) ll = MAX_FRAME_SIZE - j;
          memcpy(&out_frame[j], line, (size_t)ll);
          j += ll;
          _serial->writeFrame(out_frame, j);
          writeOKFrame();
          handleMeshcomodCommand(cp, (int)strlen(cp));
          return;
        }
      }
      if (i + 4 > (int)len) {  // min payload 4 bytes
        writeErrFrame(ERR_CODE_ILLEGAL_ARG);
      } else {
        auto pkt = createRawData(&cmd_frame[i], len - i);
        if (pkt) {
          sendDirect(pkt, path, path_len);
          writeOKFrame();
        } else {
          writeErrFrame(ERR_CODE_TABLE_FULL);
        }
      }
    } else {
      writeErrFrame(ERR_CODE_UNSUPPORTED_CMD); // flood, not supported (yet)
    }
  } else if (cmd_frame[0] == CMD_SEND_LOGIN && len >= 1 + PUB_KEY_SIZE) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    char *password = (char *)&cmd_frame[1 + PUB_KEY_SIZE];
    cmd_frame[len] = 0; // ensure null terminator in password
    if (recipient) {
      uint32_t est_timeout;
      int result = sendLogin(*recipient, password, est_timeout);
      if (result == MSG_SEND_FAILED) {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      } else {
        clearPendingReqs();
        memcpy(&pending_login, recipient->id.pub_key, 4); // match this to onContactResponse()
        out_frame[0] = RESP_CODE_SENT;
        out_frame[1] = (result == MSG_SEND_SENT_FLOOD) ? 1 : 0;
        memcpy(&out_frame[2], &pending_login, 4);
        memcpy(&out_frame[6], &est_timeout, 4);
        _serial->writeFrame(out_frame, 10);
      }
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // contact not found
    }
  } else if (cmd_frame[0] == CMD_SEND_ANON_REQ && len > 1 + PUB_KEY_SIZE) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    ContactInfo anon;
    if (recipient == NULL) { // FIRMWARE_VER_CODE 13+,  allow non-contact requests
      memset(&anon, 0, sizeof(anon));
      memcpy(anon.id.pub_key, pub_key, PUB_KEY_SIZE);
      anon.out_path_len = 0;   // default to zero-hop direct
      anon.type = ADV_TYPE_NONE;  // unknown

      if (addContact(anon)) recipient = &anon;
    }
    uint8_t *data = &cmd_frame[1 + PUB_KEY_SIZE];
    if (recipient) {
      uint32_t tag, est_timeout;
      int result = sendAnonReq(*recipient, data, len - (1 + PUB_KEY_SIZE), tag, est_timeout);
      if (result == MSG_SEND_FAILED) {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      } else {
        clearPendingReqs();
        pending_req = tag; // match this to onContactResponse()
        out_frame[0] = RESP_CODE_SENT;
        out_frame[1] = (result == MSG_SEND_SENT_FLOOD) ? 1 : 0;
        memcpy(&out_frame[2], &tag, 4);
        memcpy(&out_frame[6], &est_timeout, 4);
        _serial->writeFrame(out_frame, 10);
      }
    } else {
      writeErrFrame(ERR_CODE_TABLE_FULL); // contacts full
    }
  } else if (cmd_frame[0] == CMD_SEND_STATUS_REQ && len >= 1 + PUB_KEY_SIZE) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    if (recipient) {
      uint32_t tag, est_timeout;
      int result = sendRequest(*recipient, REQ_TYPE_GET_STATUS, tag, est_timeout);
      if (result == MSG_SEND_FAILED) {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      } else {
        clearPendingReqs();
        // FUTURE:  pending_status = tag;  // match this in onContactResponse()
        memcpy(&pending_status, recipient->id.pub_key, 4); // legacy matching scheme
        out_frame[0] = RESP_CODE_SENT;
        out_frame[1] = (result == MSG_SEND_SENT_FLOOD) ? 1 : 0;
        memcpy(&out_frame[2], &tag, 4);
        memcpy(&out_frame[6], &est_timeout, 4);
        _serial->writeFrame(out_frame, 10);
      }
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // contact not found
    }
  } else if (cmd_frame[0] == CMD_SEND_PATH_DISCOVERY_REQ && cmd_frame[1] == 0 && len >= 2 + PUB_KEY_SIZE) {
    uint8_t *pub_key = &cmd_frame[2];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    if (recipient) {
      uint32_t tag, est_timeout;
      // 'Path Discovery' is just a special case of flood + Telemetry req
      uint8_t req_data[9];
      req_data[0] = REQ_TYPE_GET_TELEMETRY_DATA;
      req_data[1] = ~(TELEM_PERM_BASE);  // NEW: inverse permissions mask (ie. we only want BASE telemetry)
      memset(&req_data[2], 0, 3);  // reserved
      getRNG()->random(&req_data[5], 4);   // random blob to help make packet-hash unique
      auto save = recipient->out_path_len;    // temporarily force sendRequest() to flood
      recipient->out_path_len = -1;
      int result = sendRequest(*recipient, req_data, sizeof(req_data), tag, est_timeout);
      recipient->out_path_len = save;
      if (result == MSG_SEND_FAILED) {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      } else {
        clearPendingReqs();
        pending_discovery = tag; // match this in onContactResponse()
        out_frame[0] = RESP_CODE_SENT;
        out_frame[1] = (result == MSG_SEND_SENT_FLOOD) ? 1 : 0;
        memcpy(&out_frame[2], &tag, 4);
        memcpy(&out_frame[6], &est_timeout, 4);
        _serial->writeFrame(out_frame, 10);
      }
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // contact not found
    }
  } else if (cmd_frame[0] == CMD_SEND_TELEMETRY_REQ && len >= 4 + PUB_KEY_SIZE) {  // can deprecate, in favour of CMD_SEND_BINARY_REQ
    uint8_t *pub_key = &cmd_frame[4];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    if (recipient) {
      uint32_t tag, est_timeout;
      int result = sendRequest(*recipient, REQ_TYPE_GET_TELEMETRY_DATA, tag, est_timeout);
      if (result == MSG_SEND_FAILED) {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      } else {
        clearPendingReqs();
        pending_telemetry = tag; // match this in onContactResponse()
        out_frame[0] = RESP_CODE_SENT;
        out_frame[1] = (result == MSG_SEND_SENT_FLOOD) ? 1 : 0;
        memcpy(&out_frame[2], &tag, 4);
        memcpy(&out_frame[6], &est_timeout, 4);
        _serial->writeFrame(out_frame, 10);
      }
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // contact not found
    }
  } else if (cmd_frame[0] == CMD_SEND_TELEMETRY_REQ && len == 4) {  // 'self' telemetry request
    telemetry.reset();
    telemetry.addVoltage(TELEM_CHANNEL_SELF, (float)board.getBattMilliVolts() / 1000.0f);
    // query other sensors -- target specific
    sensors.querySensors(0xFF, telemetry);

    int i = 0;
    out_frame[i++] = PUSH_CODE_TELEMETRY_RESPONSE;
    out_frame[i++] = 0; // reserved
    memcpy(&out_frame[i], self_id.pub_key, 6);
    i += 6; // pub_key_prefix
    uint8_t tlen = telemetry.getSize();
    memcpy(&out_frame[i], telemetry.getBuffer(), tlen);
    i += tlen;
    _serial->writeFrame(out_frame, i);
  } else if (cmd_frame[0] == CMD_SEND_BINARY_REQ && len >= 2 + PUB_KEY_SIZE) {
    uint8_t *pub_key = &cmd_frame[1];
    ContactInfo *recipient = lookupContactByPubKey(pub_key, PUB_KEY_SIZE);
    if (recipient) {
      uint8_t *req_data = &cmd_frame[1 + PUB_KEY_SIZE];
      uint32_t tag, est_timeout;
      int result = sendRequest(*recipient, req_data, len - (1 + PUB_KEY_SIZE), tag, est_timeout);
      if (result == MSG_SEND_FAILED) {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      } else {
        clearPendingReqs();
        pending_req = tag; // match this in onContactResponse()
        out_frame[0] = RESP_CODE_SENT;
        out_frame[1] = (result == MSG_SEND_SENT_FLOOD) ? 1 : 0;
        memcpy(&out_frame[2], &tag, 4);
        memcpy(&out_frame[6], &est_timeout, 4);
        _serial->writeFrame(out_frame, 10);
      }
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // contact not found
    }
  } else if (cmd_frame[0] == CMD_HAS_CONNECTION && len >= 1 + PUB_KEY_SIZE) {
    uint8_t *pub_key = &cmd_frame[1];
    if (hasConnectionTo(pub_key)) {
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND);
    }
  } else if (cmd_frame[0] == CMD_LOGOUT && len >= 1 + PUB_KEY_SIZE) {
    uint8_t *pub_key = &cmd_frame[1];
    stopConnection(pub_key);
    writeOKFrame();
  } else if (cmd_frame[0] == CMD_GET_CHANNEL && len >= 2) {
    uint8_t channel_idx = cmd_frame[1];
    ChannelDetails channel;
    if (getChannel(channel_idx, channel)) {
      int i = 0;
      out_frame[i++] = RESP_CODE_CHANNEL_INFO;
      out_frame[i++] = channel_idx;
      StrHelper::strzcpy((char *)&out_frame[i], channel.name, 32);
      i += 32;
      memcpy(&out_frame[i], channel.channel.secret, 16);
      i += 16; // NOTE: only 128-bit supported
      _serial->writeFrame(out_frame, i);
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND);
    }
  } else if (cmd_frame[0] == CMD_SET_CHANNEL && len >= 2 + 32 + 32) {
    writeErrFrame(ERR_CODE_UNSUPPORTED_CMD); // not supported (yet)
  } else if (cmd_frame[0] == CMD_SET_CHANNEL && len >= 2 + 32 + 16) {
    uint8_t channel_idx = cmd_frame[1];
    ChannelDetails channel;
    StrHelper::strncpy(channel.name, (char *)&cmd_frame[2], 32);
    memset(channel.channel.secret, 0, sizeof(channel.channel.secret));
    memcpy(channel.channel.secret, &cmd_frame[2 + 32], 16); // NOTE: only 128-bit supported
    if (setChannel(channel_idx, channel)) {
      saveChannels();
#ifdef DISPLAY_CLASS
      /* Tell the touch UI to refresh its thread list immediately so the new
       * channel shows up without waiting for the periodic refresh. */
      if (_ui) _ui->onThreadsChanged();
#endif
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND); // bad channel_idx
    }
  } else if (cmd_frame[0] == CMD_SIGN_START) {
    out_frame[0] = RESP_CODE_SIGN_START;
    out_frame[1] = 0; // reserved
    uint32_t len = MAX_SIGN_DATA_LEN;
    memcpy(&out_frame[2], &len, 4);
    _serial->writeFrame(out_frame, 6);

    if (sign_data) {
      free(sign_data);
    }
    sign_data = (uint8_t *)malloc(MAX_SIGN_DATA_LEN);
    sign_data_len = 0;
  } else if (cmd_frame[0] == CMD_SIGN_DATA && len > 1) {
    if (sign_data == NULL || sign_data_len + (len - 1) > MAX_SIGN_DATA_LEN) {
      writeErrFrame(sign_data == NULL ? ERR_CODE_BAD_STATE : ERR_CODE_TABLE_FULL); // error: too long
    } else {
      memcpy(&sign_data[sign_data_len], &cmd_frame[1], len - 1);
      sign_data_len += (len - 1);
      writeOKFrame();
    }
  } else if (cmd_frame[0] == CMD_SIGN_FINISH) {
    if (sign_data) {
      self_id.sign(&out_frame[1], sign_data, sign_data_len);

      free(sign_data); // don't need sign_data now
      sign_data = NULL;

      out_frame[0] = RESP_CODE_SIGNATURE;
      _serial->writeFrame(out_frame, 1 + SIGNATURE_SIZE);
    } else {
      writeErrFrame(ERR_CODE_BAD_STATE);
    }
  } else if (cmd_frame[0] == CMD_SEND_TRACE_PATH && len > 10 && len - 10 < MAX_PACKET_PAYLOAD-5) {
    uint8_t path_len = len - 10;
    uint8_t flags = cmd_frame[9];
    uint8_t path_sz = flags & 0x03;  // NEW v1.11+ 
    if ((path_len >> path_sz) > MAX_PATH_SIZE || (path_len % (1 << path_sz)) != 0) { // make sure is multiple of path_sz
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    } else {
      uint32_t tag, auth;
      memcpy(&tag, &cmd_frame[1], 4);
      memcpy(&auth, &cmd_frame[5], 4);
      auto pkt = createTrace(tag, auth, flags);
      if (pkt) {
        sendDirect(pkt, &cmd_frame[10], path_len);

        uint32_t t = _radio->getEstAirtimeFor(pkt->payload_len + pkt->path_len + 2);
        uint32_t est_timeout = calcDirectTimeoutMillisFor(t, path_len >> path_sz);

        out_frame[0] = RESP_CODE_SENT;
        out_frame[1] = 0;
        memcpy(&out_frame[2], &tag, 4);
        memcpy(&out_frame[6], &est_timeout, 4);
        _serial->writeFrame(out_frame, 10);
      } else {
        writeErrFrame(ERR_CODE_TABLE_FULL);
      }
    }
  } else if (cmd_frame[0] == CMD_SET_DEVICE_PIN && len >= 5) {

    // get pin from command frame
    uint32_t pin;
    memcpy(&pin, &cmd_frame[1], 4);

    // ensure pin is zero, or a valid 6 digit pin
    if (pin == 0 || (pin >= 100000 && pin <= 999999)) {
      _prefs.ble_pin = pin;
      savePrefs();
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    }
  } else if (cmd_frame[0] == CMD_GET_CUSTOM_VARS) {
    out_frame[0] = RESP_CODE_CUSTOM_VARS;
    char *dp = (char *)&out_frame[1];
    for (int i = 0; i < sensors.getNumSettings() && dp - (char *)&out_frame[1] < 140; i++) {
      if (i > 0) {
        *dp++ = ',';
      }
      strcpy(dp, sensors.getSettingName(i));
      dp = strchr(dp, 0);
      *dp++ = ':';
      strcpy(dp, sensors.getSettingValue(i));
      dp = strchr(dp, 0);
    }
    _serial->writeFrame(out_frame, dp - (char *)out_frame);
  } else if (cmd_frame[0] == CMD_SET_CUSTOM_VAR && len >= 4) {
    cmd_frame[len] = 0;
    char *sp = (char *)&cmd_frame[1];
    char *np = strchr(sp, ':'); // look for separator char
    if (np) {
      *np++ = 0; // modify 'cmd_frame', replace ':' with null
      // #256: "ble.rxlog:1" opts THIS session's BLE companion into the full
      // per-packet RX log (0x88). It is not a sensor setting, so intercept it
      // before the sensor dispatch below. Coverage/region apps need it because
      // the transport codes and the full relay path exist only in that frame —
      // RESP_CODE_CHANNEL_MSG_RECV_V3 carries neither. Off by default and never
      // persisted, so the #46/#54 fix stands for everyone who does not ask.
      // Requested by the KiekR author (marcelverdult), who traced it for us.
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
      if (strcmp(sp, "ble.rxlog") == 0) {
        MultiTransportCompanionInterface::bleSetRxLogFirehose(np[0] == '1');
        writeOKFrame();
        return;
      }
#endif
      bool success = sensors.setSettingValue(sp, np);
      if (success) {
        #if ENV_INCLUDE_GPS == 1
        // Update node preferences for GPS settings
        if (strcmp(sp, "gps") == 0) {
          // Companion-app "gps on" mid-session: same 4 KB RX-ring upgrade the
          // touch UI's toggleGPS does — the boot-time gate in main.cpp only
          // installs it when gps_enabled was already persisted, and
          // setRxBufferSize is a no-op on the running UART. Matches
          // setSettingValue's own enable test (anything but "0" starts the
          // GPS — not just "1"), and runs only on SUCCESS so a refused enable
          // (no GPS detected on the V4/R8 detect path) doesn't pay the 4 KB.
          // Cycling just after start is benign: everything here runs on
          // loopTask, and the module has barely powered up (EN-pin boards) or
          // at worst loses one torn, checksum-rejected sentence (EN-less
          // boards, whose modules stream even while "stopped").
          if (strcmp(np, "0") != 0) {
            extern void gpsEnsureBigRxRing();
            gpsEnsureBigRxRing();
          }
          _prefs.gps_enabled = (np[0] == '1') ? 1 : 0;
          savePrefs();
        } else if (strcmp(sp, "gps_interval") == 0) {
          uint32_t interval_seconds = atoi(np);
          _prefs.gps_interval = constrain(interval_seconds, 0, 86400);
          savePrefs();
        }
        #endif
        writeOKFrame();
      } else {
        writeErrFrame(ERR_CODE_ILLEGAL_ARG);
      }
    } else {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG);
    }
  } else if (cmd_frame[0] == CMD_GET_ADVERT_PATH && len >= PUB_KEY_SIZE+2) {
    // FUTURE use:  uint8_t reserved = cmd_frame[1];
    uint8_t *pub_key = &cmd_frame[2];
    AdvertPath found = {};
    bool has_found = false;
#if defined(ESP32)
    portENTER_CRITICAL(&advert_paths_mux);
#endif
    for (int i = 0; i < ADVERT_PATH_TABLE_SIZE; i++) {
      const AdvertPath& p = advert_paths[i];
      if (p.used && memcmp(p.pubkey_prefix, pub_key, sizeof(p.pubkey_prefix)) == 0) {
        found = p;
        has_found = true;
        break;
      }
    }
#if defined(ESP32)
    portEXIT_CRITICAL(&advert_paths_mux);
#endif
    if (has_found) {
      // The packed length goes out as stored (identical to a byte count for
      // 1-byte hashes); the path itself is hop count x hash size bytes.
      out_frame[0] = RESP_CODE_ADVERT_PATH;
      memcpy(&out_frame[1], &found.recv_timestamp, 4);
      out_frame[5] = found.path_len;
      const size_t path_bytes = mesh::Packet::writePath(&out_frame[6], found.path, found.path_len);
      _serial->writeFrame(out_frame, 6 + path_bytes);
    } else {
      writeErrFrame(ERR_CODE_NOT_FOUND);
    }
  } else if (cmd_frame[0] == CMD_GET_STATS && len >= 2) {
    uint8_t stats_type = cmd_frame[1];
    if (stats_type == STATS_TYPE_CORE) {
      int i = 0;
      out_frame[i++] = RESP_CODE_STATS;
      out_frame[i++] = STATS_TYPE_CORE;
      uint16_t battery_mv = board.getBattMilliVolts();
      uint32_t uptime_secs = _ms->getMillis() / 1000;
      uint8_t queue_len = (uint8_t)_mgr->getOutboundTotal();
      memcpy(&out_frame[i], &battery_mv, 2); i += 2;
      memcpy(&out_frame[i], &uptime_secs, 4); i += 4;
      memcpy(&out_frame[i], &_err_flags, 2); i += 2;
      out_frame[i++] = queue_len;
      _serial->writeFrame(out_frame, i);
    } else if (stats_type == STATS_TYPE_RADIO) {
      int i = 0;
      out_frame[i++] = RESP_CODE_STATS;
      out_frame[i++] = STATS_TYPE_RADIO;
      int16_t noise_floor = (int16_t)_radio->getNoiseFloor();
      // 0 while it is being measured again after a receiver reset: send the last one.
      static int16_t last_noise_floor = 0;
      if (noise_floor != 0) last_noise_floor = noise_floor;
      else                  noise_floor = last_noise_floor;
      int8_t last_rssi = (int8_t)radio_driver.getLastRSSI();
      int8_t last_snr = (int8_t)(radio_driver.getLastSNR() * 4); // scaled by 4 for 0.25 dB precision
      uint32_t tx_air_secs = getTotalAirTime() / 1000;
      uint32_t rx_air_secs = getReceiveAirTime() / 1000;
      memcpy(&out_frame[i], &noise_floor, 2); i += 2;
      out_frame[i++] = last_rssi;
      out_frame[i++] = last_snr;
      memcpy(&out_frame[i], &tx_air_secs, 4); i += 4;
      memcpy(&out_frame[i], &rx_air_secs, 4); i += 4;
      _serial->writeFrame(out_frame, i);
    } else if (stats_type == STATS_TYPE_PACKETS) {
      int i = 0;
      out_frame[i++] = RESP_CODE_STATS;
      out_frame[i++] = STATS_TYPE_PACKETS;
      uint32_t recv = radio_driver.getPacketsRecv();
      uint32_t sent = radio_driver.getPacketsSent();
      uint32_t n_sent_flood = getNumSentFlood();
      uint32_t n_sent_direct = getNumSentDirect();
      uint32_t n_recv_flood = getNumRecvFlood();
      uint32_t n_recv_direct = getNumRecvDirect();
      uint32_t n_recv_errors = radio_driver.getPacketsRecvErrors();
      memcpy(&out_frame[i], &recv, 4); i += 4;
      memcpy(&out_frame[i], &sent, 4); i += 4;
      memcpy(&out_frame[i], &n_sent_flood, 4); i += 4;
      memcpy(&out_frame[i], &n_sent_direct, 4); i += 4;
      memcpy(&out_frame[i], &n_recv_flood, 4); i += 4;
      memcpy(&out_frame[i], &n_recv_direct, 4); i += 4;
      memcpy(&out_frame[i], &n_recv_errors, 4); i += 4;
      _serial->writeFrame(out_frame, i);
    } else {
      writeErrFrame(ERR_CODE_ILLEGAL_ARG); // invalid stats sub-type
    }
  } else if (cmd_frame[0] == CMD_FACTORY_RESET && memcmp(&cmd_frame[1], "reset", 5) == 0) {
    if (_serial) {
      MESH_DEBUG_PRINTLN("Factory reset: disabling serial interface to prevent reconnects (BLE/WiFi)");
      _serial->disable(); // Phone app disconnects before we can send OK frame so it's safe here
    }
    bool success = _store->formatFileSystem();
    if (success) {
      writeOKFrame();
      delay(1000);
      board.reboot();  // doesn't return
    } else {
      writeErrFrame(ERR_CODE_FILE_IO_ERROR);
    }
  } else if (cmd_frame[0] == CMD_SET_FLOOD_SCOPE && len >= 2 && cmd_frame[1] == 0) {
    if (len >= 2 + 16) {
      memcpy(send_scope.key, &cmd_frame[2], sizeof(send_scope.key));  // set scope override TransportKey
    } else {
      memset(send_scope.key, 0, sizeof(send_scope.key));  // reset scope override
    }
    send_unscoped = false;
    writeOKFrame();
  } else if (cmd_frame[0] == CMD_SET_FLOOD_SCOPE && len >= 2 && cmd_frame[1] == 1) {  // ver 12+ (1.16 send_unscoped; fork keeps its cmd name/number 54)
    send_unscoped = true;
    writeOKFrame();
  } else if (cmd_frame[0] == CMD_SET_DEFAULT_FLOOD_SCOPE && len >= 1) {
    // MeshCore 1.16: persistent default region scope (companion-v1.16.0.3 / issue #31).
    // Payload [63, name(31), key(16)]; an empty payload ([63]) clears it. Without this
    // handler the official MeshCore app's "default scope" setting got no reply
    // ("no_event_received"). The flood path already applies _prefs.default_scope_key.
    if (len >= 1 + 31 + 16) {
      int n = strlen((char *)&cmd_frame[1]);
      if (n > 0 && n < 31) {
        strcpy(_prefs.default_scope_name, (char *)&cmd_frame[1]);
        memcpy(_prefs.default_scope_key, &cmd_frame[1 + 31], 16);
        savePrefs();
        writeOKFrame();
      } else {
        writeErrFrame(ERR_CODE_ILLEGAL_ARG);
      }
    } else {
      memset(_prefs.default_scope_name, 0, sizeof(_prefs.default_scope_name));  // null = unscoped
      memset(_prefs.default_scope_key, 0, sizeof(_prefs.default_scope_key));
      savePrefs();
      writeOKFrame();
    }
  } else if (cmd_frame[0] == CMD_GET_DEFAULT_FLOOD_SCOPE) {
    out_frame[0] = RESP_CODE_DEFAULT_FLOOD_SCOPE;
    if (strlen(_prefs.default_scope_name) > 0) {
      memcpy(&out_frame[1], _prefs.default_scope_name, 31);
      memcpy(&out_frame[1 + 31], _prefs.default_scope_key, 16);
      _serial->writeFrame(out_frame, 1 + 31 + 16);
    } else {
      _serial->writeFrame(out_frame, 1);   // no name/key = null
    }
  } else if (cmd_frame[0] == CMD_SEND_CONTROL_DATA && len >= 2 && (cmd_frame[1] & 0x80) != 0) {
    auto resp = createControlData(&cmd_frame[1], len - 1);
    if (resp) {
      sendZeroHop(resp);
      writeOKFrame();
    } else {
      writeErrFrame(ERR_CODE_TABLE_FULL);
    }
  } else if (cmd_frame[0] == CMD_SET_AUTOADD_CONFIG) {
    _prefs.autoadd_config = cmd_frame[1];
    if (len >= 3) {
      uint8_t mh = cmd_frame[2];
      _prefs.autoadd_max_hops = mh > 64 ? 64 : mh;
    }
    savePrefs();
    writeOKFrame();  
  } else if (cmd_frame[0] == CMD_GET_AUTOADD_CONFIG) {
    int i = 0;
    out_frame[i++] = RESP_CODE_AUTOADD_CONFIG;
    out_frame[i++] = _prefs.autoadd_config;
    out_frame[i++] = _prefs.autoadd_max_hops;
    _serial->writeFrame(out_frame, i);
  } else if (cmd_frame[0] == CMD_GET_ALLOWED_REPEAT_FREQ) {
    int i = 0;
    out_frame[i++] = RESP_ALLOWED_REPEAT_FREQ;
    for (int k = 0; k < sizeof(repeat_freq_ranges)/sizeof(repeat_freq_ranges[0]) && i + 8 < sizeof(out_frame); k++) {
      auto r = &repeat_freq_ranges[k];
      memcpy(&out_frame[i], &r->lower_freq, 4); i += 4;
      memcpy(&out_frame[i], &r->upper_freq, 4); i += 4;
    }
    _serial->writeFrame(out_frame, i);
  } else if (cmd_frame[0] == CMD_SEND_RAW_PACKET && len >= 4) {
    auto pkt = obtainNewPacket();
    if (pkt) {
      uint8_t priority = cmd_frame[1];
      if (tryParsePacket(pkt, &cmd_frame[2], len - 2)) {
        sendPacket(pkt, priority, 0);
        writeOKFrame();
      } else {
        writeErrFrame(ERR_CODE_ILLEGAL_ARG);
      }
    } else {
      writeErrFrame(ERR_CODE_TABLE_FULL);
    }
  } else {
    writeErrFrame(ERR_CODE_UNSUPPORTED_CMD);
    MESH_DEBUG_PRINTLN("ERROR: unknown command: %02X", cmd_frame[0]);
  }
}

static bool save_filter(const ContactInfo& c) {
  return c.type != ADV_TYPE_NONE;   // don't save the transient/anon entries
}

void MyMesh::saveContacts() {
  _store->saveContacts(this, save_filter);
  // Keep the advert-save coalescer (MyMesh::loop) in sync on EVERY save path —
  // lazy flush, app command, reboot — so the next lazy check compares against the
  // freshly-written contact set + resets the refresh window.
  _last_saved_contacts_n = getNumContacts();
  _next_contacts_refresh_save = futureMillis(CONTACTS_REFRESH_SAVE_INTERVAL);
  _next_contacts_add_save     = futureMillis(CONTACTS_ADD_SAVE_MIN_INTERVAL);
}

void MyMesh::enterCLIRescue() {
  _cli_rescue = true;
  cli_command[0] = 0;
  Serial.println("========= CLI Rescue =========");
}

// Companion CLI (1.18): app v1.50's Command Line and Wi-Fi Settings (CMD_RUN_CLI_COMMAND), the
// serial CLI's fall-through, and the remote CLI of contacts granted that permission. Upstream
// drives this off its JSON NodePrefs; meshcomod keeps the binary prefs layout (adding fields
// shifts it), so commands map onto the fields we have, Wi-Fi goes through the NVS runtime store
// shared with the UI, and settings without a field here answer "unsupported".
// sender_timestamp == 0 means a local caller (app over USB/BLE/Wi-Fi, or serial); remote CLI
// requests carry the sender's timestamp.
bool MyMesh::handleCommand(const char* command, uint32_t sender_timestamp, char* reply) {
  while (*command == ' ') command++; // skip leading spaces

  if (strlen(command) > 4 && command[2] == '|') { // optional prefix (for companion radio CLI)
    memcpy(reply, command, 3);                    // reflect the prefix back
    reply += 3;
    *reply = 0;
    command += 3;
  }

  if (handleRadioCommand(command, reply)) return true;

  // hook for variant-specific CLI processing
  if (board.handleCommand(command, sender_timestamp, reply)) return true;

  if (strcmp(command, "reboot") == 0) {
    if (dirty_contacts_expiry) saveContacts();   // as CMD_REBOOT does
    board.reboot(); // doesn't return
    return true;
  }

  if (strcmp(command, "poweroff") == 0 || strcmp(command, "shutdown") == 0) {
    if (dirty_contacts_expiry) saveContacts();
    board.powerOff(); // doesn't return
    return true;
  }

  if (memcmp(command, "set name ", 9) == 0) {
    if (AdvertDataParser::isValidName(&command[9])) {
      StrHelper::strncpy(_prefs.node_name, &command[9], sizeof(_prefs.node_name));
      savePrefs();
      strcpy(reply, "OK");
    } else {
      strcpy(reply, "Error, bad chars");
    }
    return true;
  }
  if (strcmp(command, "get name") == 0) {
    sprintf(reply, "> %s", _prefs.node_name);
    return true;
  }

  if (memcmp(command, "set pin ", 8) == 0) {
    _prefs.ble_pin = atoi(&command[8]);
    savePrefs();
    sprintf(reply, "> pin is now %06d", _prefs.ble_pin);
    return true;
  }

#if defined(ESP32) && (defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION))
  if (memcmp(command, "set wifi.ssid ", 14) == 0) {
    if (wifiConfigSetSsid(&command[14])) {
      sprintf(reply, "> wifi.ssid is now %s (set wifi.pwd too)", &command[14]);
    } else {
      strcpy(reply, "Error: invalid/too long SSID");
    }
    return true;
  }
  if (memcmp(command, "set wifi.pwd ", 13) == 0) {
    if (wifiConfigSetPwd(&command[13])) {
      wifiConfigRequestApply();   // reconnect from the main loop with the new credentials
      strcpy(reply, "> wifi.pwd updated, reconnecting");
    } else {
      strcpy(reply, "Error: password too long");
    }
    return true;
  }
  if (strcmp(command, "get wifi.pwd") == 0) {
    if (sender_timestamp != 0) {   // never hand the network password to a remote node
      strcpy(reply, "Error: not available remotely");
    } else {
      char pwd[WIFI_CONFIG_PWD_MAX + 1];
      wifiConfigGetPwd(pwd, sizeof(pwd));
      sprintf(reply, "> %s", pwd);
    }
    return true;
  }
  if (strcmp(command, "set wifi.clear") == 0 || strcmp(command, "wifi.clear") == 0) {
    wifiConfigClear();
    wifiConfigRequestApply();
    strcpy(reply, "> wifi config cleared");
    return true;
  }
  if (strcmp(command, "wifi.apply") == 0 || strcmp(command, "set wifi.apply") == 0) {
    wifiConfigRequestApply();
    strcpy(reply, "OK");
    return true;
  }
  if (strcmp(command, "get wifi.ssid") == 0) {
    char ssid[WIFI_CONFIG_SSID_MAX + 1];
    wifiConfigGetSsid(ssid, sizeof(ssid));
    sprintf(reply, "> %s", ssid[0] ? ssid : "(not set)");
    return true;
  }
  if (memcmp(command, "set wifi.enabled ", 17) == 0) {
    bool on = atoi(&command[17]) != 0;
    wifiConfigSetRadioEnabled(on);   // the main loop brings the radio up/down live
    sprintf(reply, "> wifi.enabled is now %d", on ? 1 : 0);
    return true;
  }
  if (strcmp(command, "get wifi.enabled") == 0) {
    sprintf(reply, "> %d", wifiConfigGetRadioEnabled() ? 1 : 0);
    return true;
  }
  if (strcmp(command, "get wifi.status") == 0) {
    strcpy(reply, WiFi.status() == WL_CONNECTED ? "> connected" : "> disconnected");
    return true;
  }
  if (strcmp(command, "get wifi.ip") == 0) {
    if (WiFi.status() == WL_CONNECTED) {
      sprintf(reply, "> %s", WiFi.localIP().toString().c_str());
    } else {
      strcpy(reply, "> (not connected)");
    }
    return true;
  }
#endif

  if (strcmp(command, "board") == 0) {
    strcpy(reply, board.getManufacturerName());
    return true;
  }

  if (strcmp(command, "ver") == 0) {
    sprintf(reply, "%s (Build: %s)", FIRMWARE_VERSION, FIRMWARE_BUILD_DATE);
    return true;
  }

  if (strcmp(command, "get tz.offset") == 0 || memcmp(command, "set tz.offset ", 14) == 0) {
    strcpy(reply, "Error: unsupported");
    return true;
  }

  return false;  // not handled
}

// Upstream's radio command set (CommonRadioPrefs::handleCommand), same syntax and replies, on
// meshcomod's NodePrefs. Settings that have no field here answer "unsupported" rather than an
// "OK" that would not survive a reboot.
bool MyMesh::handleRadioCommand(const char* command, char* reply) {
  if (strcmp(command, "get radio") == 0) {
    char freq[16], bw[16];
    strcpy(freq, StrHelper::ftoa(_prefs.freq));
    strcpy(bw, StrHelper::ftoa3(_prefs.bw));
    sprintf(reply, "> %s,%s,%d,%d", freq, bw, (uint32_t)_prefs.sf, (uint32_t)_prefs.cr);
    return true;
  }
  if (memcmp(command, "set radio ", 10) == 0) {
    char tmp[132];
    StrHelper::strncpy(tmp, &command[10], sizeof(tmp));
    const char *parts[4];
    int num = mesh::Utils::parseTextParts(tmp, parts, 4);
    float freq  = num > 0 ? strtof(parts[0], nullptr) : 0.0f;
    float bw    = num > 1 ? strtof(parts[1], nullptr) : 0.0f;
    uint8_t sf  = num > 2 ? atoi(parts[2]) : 0;
    uint8_t cr  = num > 3 ? atoi(parts[3]) : 0;
#if defined(USE_LR1110)
    if (freq >= 150.0f && freq <= 960.0f && sf >= 5 && sf <= 12 && cr >= 5 && cr <= 8 && bw >= 7.0f && bw <= 500.0f) {
#else
    if (freq >= 150.0f && freq <= 2500.0f && sf >= 5 && sf <= 12 && cr >= 5 && cr <= 8 && bw >= 7.0f && bw <= 500.0f) {
#endif
      _prefs.freq = freq;
      _prefs.bw = bw;
      _prefs.sf = sf;
      _prefs.cr = cr;
      savePrefs();
      strcpy(reply, "OK - reboot to apply");
    } else {
      strcpy(reply, "Error, invalid radio params");
    }
    return true;
  }
  if (strcmp(command, "get freq") == 0) {
    sprintf(reply, "> %s", StrHelper::ftoa(_prefs.freq));
    return true;
  }

  if (strcmp(command, "get af") == 0) {
    sprintf(reply, "> %s", StrHelper::ftoa(_prefs.airtime_factor));
    return true;
  }
  if (memcmp(command, "set af ", 7) == 0) {
    char* end;
    float af = strtof(&command[7], &end);
    if (end == &command[7] || af < 0 || af > 9) {
      strcpy(reply, "ERROR: af must be 0-9");
    } else {
      _prefs.airtime_factor = af;
      savePrefs();
      strcpy(reply, "OK");
    }
    return true;
  }
  if (strcmp(command, "get dutycycle") == 0) {
    float dc = 100.0f / (_prefs.airtime_factor + 1.0f);
    int dc_int = (int)dc;
    int dc_frac = (int)((dc - dc_int) * 10.0f + 0.5f);
    sprintf(reply, "> %d.%d%%", dc_int, dc_frac);
    return true;
  }
  if (memcmp(command, "set dutycycle ", 14) == 0) {
    float dc = atof(&command[14]);
    if (dc < 1 || dc > 100) {
      strcpy(reply, "ERROR: dutycycle must be 1-100");
    } else {
      _prefs.airtime_factor = (100.0f / dc) - 1.0f;
      savePrefs();
      float actual = 100.0f / (_prefs.airtime_factor + 1.0f);
      int a_int = (int)actual;
      int a_frac = (int)((actual - a_int) * 10.0f + 0.5f);
      sprintf(reply, "OK - %d.%d%%", a_int, a_frac);
    }
    return true;
  }

#if defined(USE_SX1262) || defined(USE_SX1268) || defined(USE_LR1110) || defined(RX_BOOSTED_GAIN)
  if (strcmp(command, "get radio.rxgain") == 0) {
    sprintf(reply, "> %s", _prefs.rx_boosted_gain ? "on" : "off");
    return true;
  }
  if (memcmp(command, "set radio.rxgain ", 17) == 0) {
    bool enabled = memcmp(&command[17], "on", 2) == 0;
    _prefs.rx_boosted_gain = enabled ? 1 : 0;
    savePrefs();
    if (radio_driver.setRxBoostedGainMode(enabled)) {
      strcpy(reply, "OK");
    } else {
      strcpy(reply, "Error: unsupported");
    }
    return true;
  }
#endif

  if (memcmp(command, "get tx", 6) == 0 && (command[6] == 0 || command[6] == ' ')) {
    sprintf(reply, "> %d", (int32_t)_prefs.tx_power_dbm);
    return true;
  }
  if (memcmp(command, "set tx ", 7) == 0) {
    int dbm = atoi(&command[7]);
    if (dbm < -9 || dbm > MAX_LORA_TX_POWER) {
      sprintf(reply, "Error, must be -9 to %d", (int)MAX_LORA_TX_POWER);
    } else {
      _prefs.tx_power_dbm = dbm;
      savePrefs();
      radio_driver.setTxPower(_prefs.tx_power_dbm);
      strcpy(reply, "OK");
    }
    return true;
  }

  if (strcmp(command, "get rxdelay") == 0) {
    sprintf(reply, "> %s", StrHelper::ftoa(_prefs.rx_delay_base));
    return true;
  }
  if (memcmp(command, "set rxdelay ", 12) == 0) {
    float db = atof(&command[12]);
    if (db >= 0 && db <= 20.0f) {
      _prefs.rx_delay_base = db;
      savePrefs();
      strcpy(reply, "OK");
    } else {
      strcpy(reply, "Error, must be 0-20");
    }
    return true;
  }

  if (strcmp(command, "get path.hash.mode") == 0) {
    sprintf(reply, "> %d", (uint32_t)_prefs.path_hash_mode);
    return true;
  }
  if (memcmp(command, "set path.hash.mode ", 19) == 0) {
    uint8_t mode = atoi(command + 19);
    if (mode < 3) {
      _prefs.path_hash_mode = mode;
      savePrefs();
      strcpy(reply, "OK");
    } else {
      strcpy(reply, "Error, must be 0,1, or 2");
    }
    return true;
  }

  if (strcmp(command, "get multi.acks") == 0) {
    sprintf(reply, "> %d", (uint32_t)_prefs.multi_acks);
    return true;
  }
  if (memcmp(command, "set multi.acks ", 15) == 0) {
    _prefs.multi_acks = atoi(&command[15]);
    savePrefs();
    strcpy(reply, "OK");
    return true;
  }

#if !defined(HAS_TANMATSU)   // its radio sits behind the C6, which has no receiver reset
  if (strcmp(command, "get agc.reset.interval") == 0) {
    sprintf(reply, "> %d", (int)agcResetSecs());
    return true;
  }
  if (memcmp(command, "set agc.reset.interval ", 23) == 0) {
    const int secs = atoi(&command[23]);
    if (secs < 0 || secs > AGC_RESET_MAX_SECS) {
      sprintf(reply, "Error, must be 0-%d", (int)AGC_RESET_MAX_SECS);
    } else {
      setAgcResetSecs((uint16_t)secs);
      sprintf(reply, "OK - interval rounded to %d", (int)agcResetSecs());
    }
    return true;
  }
#endif

  // No field in meshcomod's prefs (CAD and interference threshold are fixed off in the companion).
  static const char* const unsupported[] = {
    "cad", "int.thresh", "txdelay", "direct.txdelay",
#if defined(HAS_TANMATSU)
    "agc.reset.interval",
#endif
  };
  for (const char* name : unsupported) {
    size_t n = strlen(name);
    if ((memcmp(command, "get ", 4) == 0 || memcmp(command, "set ", 4) == 0)
        && memcmp(&command[4], name, n) == 0 && (command[4 + n] == 0 || command[4 + n] == ' ')) {
      strcpy(reply, "Error: unsupported");
      return true;
    }
  }
  return false;
}

// Steps of 4 s, as MeshCore's repeaters have it.
uint16_t MyMesh::agcResetSecs() const {
  if (_agc_reset_secs < 0) {
    uint8_t v = 0;
    if (touchPrefsGetBlob("agc_int", &v, 1) != 1) v = 0;
    _agc_reset_secs = (int32_t)v * 4;
  }
  return (uint16_t)_agc_reset_secs;
}
void MyMesh::setAgcResetSecs(uint16_t secs) {
  if (secs > AGC_RESET_MAX_SECS) secs = AGC_RESET_MAX_SECS;
  const uint8_t v = (uint8_t)(secs / 4);
  _agc_reset_secs = (int32_t)v * 4;
  touchPrefsSetBlob("agc_int", &v, 1);
}

// Serial CLI fall-through to the companion CLI (handleCommand), so the commands app v1.50
// sends also work over USB serial. Returns false when the command is not one of them.
bool MyMesh::printSharedCliReply() {
  reply_buf[0] = 0;
  if (!handleCommand(cli_command, 0, reply_buf)) return false;
  Serial.print("  "); Serial.println(reply_buf);
  return true;
}

void MyMesh::checkCLIRescueCmd() {
  int len = strlen(cli_command);
  bool line_complete = false;
  while (Serial.available() && len < sizeof(cli_command)-1) {
    if (Serial.peek() == '<') {
      cli_command[0] = 0;
      return;
    }
    char c = Serial.read();
    if (c == '\r' || c == '\n') {
      line_complete = true;
      Serial.print(c);  // echo
      break;
    } else {
      cli_command[len++] = c;
      cli_command[len] = 0;
      Serial.print(c);  // echo
    }
  }
  if (len == sizeof(cli_command)-1) {  // command buffer full
    line_complete = true;
  }

  if (line_complete && len > 0) {  // received complete line

    if (memcmp(cli_command, "set ", 4) == 0) {
      const char* config = &cli_command[4];
      if (memcmp(config, "pin ", 4) == 0) {
        _prefs.ble_pin = atoi(&config[4]);
        savePrefs();
        Serial.printf("  > pin is now %06d\n", _prefs.ble_pin);
      } else if (memcmp(config, "wifi.ssid ", 10) == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
        const char* ssid = &config[10];
        if (wifiConfigSetSsid((char*)ssid)) {
          Serial.println("  > OK: wifi ssid set");
        } else {
          Serial.println("  Error: invalid/too long SSID");
        }
#else
        Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
        Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
      } else if (memcmp(config, "wifi.pwd ", 9) == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
        const char* pwd = &config[9];
        if (wifiConfigSetPwd((char*)pwd)) {
          Serial.println("  > OK: wifi password set");
        } else {
          Serial.println("  Error: password too long");
        }
#else
        Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
        Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
      } else if (memcmp(config, "wifi.radio ", 11) == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
        int v = atoi(&config[11]);
        wifiConfigSetRadioEnabled(v != 0);
        Serial.println(v ? "  > OK: wifi radio on" : "  > OK: wifi radio off");
#else
        Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
        Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
      } else if (strcmp(config, "wifi.apply") == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
        if (!wifiConfigGetRadioEnabled()) {
          Serial.println("  Error: wifi radio off; set wifi.radio 1 first");
        } else if (!wifiConfigHasRuntime()) {
          Serial.println("  Error: no runtime credentials set");
        } else {
          wifiConfigApply();
          Serial.println("  > OK: reconnecting WiFi");
        }
#else
        Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
        Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
      } else if (strcmp(config, "wifi.clear") == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
        wifiConfigClear();
        Serial.println("  > OK: wifi credentials cleared");
#else
        Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
        Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
      } else if (!printSharedCliReply()) {   // name, radio, tx, ... (the companion CLI)
        Serial.printf("  Error: unknown config: %s\n", config);
      }
    } else if (strcmp(cli_command, "mqtt.status") == 0 ||
               strcmp(cli_command, "get mqtt.status") == 0 ||
               strcmp(cli_command, "mqtt status") == 0) {
#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
      char reply[320];
      mqttFormatStatus(reply, sizeof(reply));
      Serial.printf("  > %s\n", reply);
#else
      Serial.println("  > mqtt: unavailable on this build");
#endif
    } else if (strcmp(cli_command, "get wifi.ssid") == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
      char ssid[WIFI_CONFIG_SSID_MAX];
      wifiConfigGetSsid(ssid, sizeof(ssid));
      Serial.printf("  > %s\n", ssid[0] ? ssid : "(none)");
#else
      Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
      Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
    } else if (strcmp(cli_command, "get wifi.status") == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
      char ssid[WIFI_CONFIG_SSID_MAX];
      wifiConfigGetSsid(ssid, sizeof(ssid));
      bool has_runtime = wifiConfigHasRuntime();
      int re = wifiConfigGetRadioEnabled() ? 1 : 0;
      Serial.printf("  > runtime=%d radio_enabled=%d ssid=%s\n", has_runtime ? 1 : 0, re,
                    (ssid[0] ? ssid : "(none)"));
      if (WiFi.status() == WL_CONNECTED) {
        IPAddress ip = WiFi.localIP();
        Serial.printf("  > connected=1 ip=%d.%d.%d.%d\n", ip[0], ip[1], ip[2], ip[3]);
      } else {
        Serial.println("  > connected=0");
      }
#else
        Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
        Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
    } else if (strcmp(cli_command, "wifi.status") == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
      char ssid[WIFI_CONFIG_SSID_MAX];
      wifiConfigGetSsid(ssid, sizeof(ssid));
      bool has_runtime = wifiConfigHasRuntime();
      int re = wifiConfigGetRadioEnabled() ? 1 : 0;
      Serial.printf("  > runtime=%d radio_enabled=%d ssid=%s\n", has_runtime ? 1 : 0, re,
                    (ssid[0] ? ssid : "(none)"));
      if (WiFi.status() == WL_CONNECTED) {
        IPAddress ip = WiFi.localIP();
        Serial.printf("  > connected=1 ip=%d.%d.%d.%d\n", ip[0], ip[1], ip[2], ip[3]);
      } else {
        Serial.println("  > connected=0");
      }
#else
        Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
        Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
    } else if (strcmp(cli_command, "wifi.apply") == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
      if (!wifiConfigGetRadioEnabled()) {
        Serial.println("  Error: wifi radio off; set wifi.radio 1 first");
      } else if (!wifiConfigHasRuntime()) {
        Serial.println("  Error: no runtime credentials set");
      } else {
        wifiConfigApply();
        Serial.println("  > OK: reconnecting WiFi");
      }
#else
        Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
        Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
    } else if (strcmp(cli_command, "wifi.clear") == 0) {
#ifdef ESP32
#if defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION)
      wifiConfigClear();
      Serial.println("  > OK: wifi credentials cleared");
#else
      Serial.println("  Error: WiFi config not enabled in this build");
#endif
#else
      Serial.println("  Error: WiFi config only supported on ESP32 builds");
#endif
    } else if (strcmp(cli_command, "rebuild") == 0) {
      bool success = _store->formatFileSystem();
      if (success) {
        _store->saveMainIdentity(self_id);
        savePrefs();
        saveContacts();
        saveChannels();
        Serial.println("  > erase and rebuild done");
      } else {
        Serial.println("  Error: erase failed");
      }
    } else if (strcmp(cli_command, "erase") == 0) {
      bool success = _store->formatFileSystem();
      if (success) {
        Serial.println("  > erase done");
      } else {
        Serial.println("  Error: erase failed");
      }
    } else if (memcmp(cli_command, "ls", 2) == 0) {

      // get path from command e.g: "ls /adafruit"
      const char *path = &cli_command[3];

      bool is_fs2 = false;
      if (memcmp(path, "UserData/", 9) == 0) {
        path += 8; // skip "UserData"
      } else if (memcmp(path, "ExtraFS/", 8) == 0) {
        path += 7; // skip "ExtraFS"
        is_fs2 = true;
      }
      Serial.printf("Listing files in %s\n", path);

      // log each file and directory
      File root = _store->openRead(path);
      if (is_fs2 == false) {
        if (root) {
          File file = root.openNextFile();
          while (file) {
            if (file.isDirectory()) {
              Serial.printf("[dir]  UserData%s/%s\n", path, file.name());
            } else {
              Serial.printf("[file] UserData%s/%s (%d bytes)\n", path, file.name(), file.size());
            }
            // move to next file
            file = root.openNextFile();
          }
          root.close();
        }
      }

      if (is_fs2 == true || strlen(path) == 0 || strcmp(path, "/") == 0) {
        if (_store->getSecondaryFS() != nullptr) {
          File root2 = _store->openRead(_store->getSecondaryFS(), path);
          File file = root2.openNextFile();
          while (file) {
            if (file.isDirectory()) {
              Serial.printf("[dir]  ExtraFS%s/%s\n", path, file.name());
            } else {
              Serial.printf("[file] ExtraFS%s/%s (%d bytes)\n", path, file.name(), file.size());
            }
            // move to next file
            file = root2.openNextFile();
          }
          root2.close();
        }
      }
    } else if (memcmp(cli_command, "cat", 3) == 0) {

      // get path from command e.g: "cat /contacts3"
      const char *path = &cli_command[4];
      
      bool is_fs2 = false;
      if (memcmp(path, "UserData/", 9) == 0) {
        path += 8; // skip "UserData"
      } else if (memcmp(path, "ExtraFS/", 8) == 0) {
        path += 7; // skip "ExtraFS"
        is_fs2 = true;
      } else {
        Serial.println("Invalid path provided, must start with UserData/ or ExtraFS/");
        cli_command[0] = 0;
        return;
      }

      // log file content as hex
      File file = _store->openRead(path);
      if (is_fs2 == true) {
        file = _store->openRead(_store->getSecondaryFS(), path);
      }
      if(file){

        // get file content
        int file_size = file.available();
        uint8_t buffer[file_size];
        file.read(buffer, file_size);

        // print hex
        mesh::Utils::printHex(Serial, buffer, file_size);
        Serial.print("\n");

        file.close();

      }

    } else if (memcmp(cli_command, "rm ", 3) == 0) {
      // get path from command e.g: "rm /adv_blobs"
      const char *path = &cli_command[3];
      MESH_DEBUG_PRINTLN("Removing file: %s", path);
      // ensure path is not empty, or root dir
      if(!path || strlen(path) == 0 || strcmp(path, "/") == 0){
        Serial.println("Invalid path provided");
      } else {
      bool is_fs2 = false;
      if (memcmp(path, "UserData/", 9) == 0) {
        path += 8; // skip "UserData"
      } else if (memcmp(path, "ExtraFS/", 8) == 0) {
        path += 7; // skip "ExtraFS"
        is_fs2 = true;
      }

        // remove file
        bool removed;
        if (is_fs2) {
          MESH_DEBUG_PRINTLN("Removing file from ExtraFS: %s", path);
          removed = _store->removeFile(_store->getSecondaryFS(), path);
        } else {
          MESH_DEBUG_PRINTLN("Removing file from UserData: %s", path);
          removed = _store->removeFile(path);
        }
        if(removed){
          Serial.println("File removed");
        } else {
          Serial.println("Failed to remove file");
        }

      }

#if defined(ESP32)
    } else if (memcmp(cli_command, "fput ", 5) == 0) {
      // Serial sideload (scripts/sideload_app.py). Boards with a soldered card
      // (the ThinkNode M9) have no other way to get a Lua app or a .lang file
      // onto the device than the Store's own download, so: "fput /apps/<name>"
      // opens the file, "fadd <off> <len> <sum> <base64>" lines append to it
      // (self-checking, see cliPutChunk), "fend" closes it.
      // Same physical-access trust level as "rm" and "erase" above, with a
      // NARROWER scope: Store files plus one app's private <id>.d directory.
      cliPutBegin(&cli_command[5]);
    } else if (memcmp(cli_command, "fadd ", 5) == 0) {
      cliPutChunk(&cli_command[5]);
    } else if (strcmp(cli_command, "fend") == 0) {
      cliPutEnd();
#endif
    } else if (strcmp(cli_command, "reboot") == 0) {
      persistProtocolClockBeforeReset(getRTCClock());
      board.reboot();  // doesn't return
    } else if (!printSharedCliReply()) {   // get name, get radio, ver, board, ... (the companion CLI)
      Serial.println("  Error: unknown command");
    }

    cli_command[0] = 0;  // reset command buffer
  }
}

#if defined(ESP32)
// ---- serial sideload: fput / fadd / fend -----------------------------------
// Writes go to the same storage the Store installs into (the hot-data FS,
// root-aware: the SD card's /meshcomod on an adopted card, the internal FS
// otherwise). Replies are single lines the host script keys on: "ok ..." or
// "Error: ...".
void MyMesh::cliPutBegin(const char* path) {
  if (_cli_put) { _cli_put.close(); _cli_put_len = 0; }
  _cli_put_ended = false;
  const char* dir = nullptr;
  if (memcmp(path, "/apps/", 6) == 0) dir = "/apps";
  else if (memcmp(path, "/lang/", 6) == 0) dir = "/lang";
  if (!dir) { Serial.println("Error: path must be /apps/<name> or /lang/<name>"); return; }
  const char* name = path + 6;
  const char* slash = strchr(name, '/');
  const char* leaf = slash ? slash + 1 : name;
  const size_t dir_len = slash ? (size_t)(slash - name) : 0;
  const size_t leaf_len = strlen(leaf);
  if (!leaf_len || leaf_len > 40 || (slash && leaf_len > 32) ||
      leaf[0] == '.' || strchr(leaf, '/')) {
    Serial.println("Error: bad file name");
    return;
  }
  for (size_t i = 0; i < leaf_len; i++) {
    const char c = leaf[i];
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
    if (!ok) { Serial.println("Error: file name may only use A-Z a-z 0-9 . _ -"); return; }
  }

  char app_data_dir[48] = "";
  if (slash) {
    // The only nested destination is /apps/<id>.d/<file>, matching wada.fs.
    if (strcmp(dir, "/apps") != 0 || dir_len < 3 || dir_len > 25 ||
        name[dir_len - 2] != '.' || name[dir_len - 1] != 'd' || name[0] == '.') {
      Serial.println("Error: nested path must be /apps/<id>.d/<name>");
      return;
    }
    for (size_t i = 0; i + 2 < dir_len; i++) {
      const char c = name[i];
      const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                      (c >= '0' && c <= '9') || c == '_' || c == '-';
      if (!ok) { Serial.println("Error: bad app id"); return; }
    }
    snprintf(app_data_dir, sizeof app_data_dir, "/apps/%.*s", (int)dir_len, name);
  }
  FILESYSTEM* fs = _store->getHotDataFS();
  if (!fs) { Serial.println("Error: storage not ready"); return; }
  // Hierarchical filesystems create these directories. SPIFFS returns ENOTSUP
  // but accepts the complete slash-containing path as a flat file key.
  _store->mkdirRooted(fs, dir);
  if (app_data_dir[0]) _store->mkdirRooted(fs, app_data_dir);
  _cli_put = _store->openWriteRootedFlatSafe(fs, path);
  if (!_cli_put) { Serial.printf("Error: cannot open %s for writing\n", path); return; }
  _cli_put_len = 0;
  Serial.printf("ok fput %s\n", path);
}

// "fadd <offset> <len> <sum> <base64>". Every field is checked before a byte
// is written: the UART ISR is not IRAM-resident, so whenever the loop is
// inside a flash-cache pause the hardware FIFO (128 bytes) is all that
// buffers the line and the middle of a long one simply vanishes — a bare
// base64 payload would then decode to plausible garbage. Offset catches a
// lost or duplicated line, len catches truncation, the byte sum catches
// corruption; the host re-sends on any "Error:" reply.
void MyMesh::cliPutChunk(const char* args) {
  if (!_cli_put) { Serial.println("Error: no file open (fput first)"); return; }
  unsigned off = 0, len = 0, sum = 0; int consumed = 0;
  if (sscanf(args, "%u %u %u %n", &off, &len, &sum, &consumed) != 3 || consumed == 0) {
    Serial.println("Error: usage fadd <offset> <len> <sum> <base64>");
    return;
  }
  if (off != _cli_put_len) { Serial.printf("Error: offset %u\n", (unsigned)_cli_put_len); return; }
  const char* b64 = args + consumed;
  uint8_t buf[160];
  size_t olen = 0;
  const int rc = mbedtls_base64_decode(buf, sizeof buf, &olen, (const unsigned char*)b64, strlen(b64));
  if (rc != 0 || olen != len) { Serial.printf("Error: chunk damaged at %u\n", (unsigned)_cli_put_len); return; }
  unsigned s = 0;
  for (size_t i = 0; i < olen; i++) s += buf[i];
  if ((s & 0xFFFF) != (sum & 0xFFFF)) { Serial.printf("Error: checksum at %u\n", (unsigned)_cli_put_len); return; }
  if (olen && _cli_put.write(buf, olen) != olen) {
    Serial.println("Error: write failed (card full?)");
    _cli_put.close(); _cli_put_len = 0; _cli_put_ended = false;
    return;
  }
  _cli_put_len += olen;
  Serial.printf("ok fadd %u\n", (unsigned)_cli_put_len);
}

void MyMesh::cliPutEnd() {
  if (!_cli_put) {
    if (_cli_put_ended) Serial.printf("ok fend %u bytes\n", (unsigned)_cli_put_last_len);
    else Serial.println("Error: no file open (fput first)");
    return;
  }
  _cli_put.close();
  _cli_put_last_len = _cli_put_len;
  _cli_put_ended = true;
  Serial.printf("ok fend %u bytes\n", (unsigned)_cli_put_last_len);
  _cli_put_len = 0;
}
#endif  // ESP32

void MyMesh::checkSerialInterface() {
  bool handled_cmd = false;
  // Drain a small burst of inbound frames each loop to reduce sync latency under load.
  for (int n = 0; n < 4; n++) {
    size_t len = _serial->checkRecvFrame(cmd_frame);
    if (len == 0) break;
    handled_cmd = true;
    handleCmdFrame(len);
  }
  if (handled_cmd || _iter_started) _last_client_io_ms = _ms->getMillis();
  if (!handled_cmd && _iter_started              // check if our ContactsIterator is 'running'
             && !_serial->isWriteBusy() // don't spam the Serial Interface too quickly!
  ) {
    // Restore reply target so CONTACT/END go to the client that got START (fixes WS/TCP when USB is polled first)
    _serial->setReplyTarget(_contact_list_reply_target);
    ContactInfo contact;
    bool found = false;
    while (_iter.hasNext(this, contact)) {
      if (contact.type != ADV_TYPE_NONE) {
        found = true;
        break;
      }
    }

    if (found) {
      if (contact.lastmod > _iter_filter_since) { // apply the 'since' filter
        // Retry so transient full buffers (TCP/WebSocket) don't drop CONTACT frames
        const int max_retries = 10;
        size_t sent = 0;
        for (int r = 0; r < max_retries && sent == 0; r++) {
          if (r > 0) delay(5);
          sent = writeContactRespFrame(RESP_CODE_CONTACT, contact);
        }
        _contact_send_index++;
        if (contact.lastmod > _most_recent_lastmod) {
          _most_recent_lastmod = contact.lastmod; // save for the RESP_CODE_END_OF_CONTACTS frame
        }
      }
    } else { // EOF
      ContactInfo meshcomod;
      getMeshcomodContact(meshcomod);
      // Retry meshcomod CONTACT and END so WiFi/WebSocket get full sequence
      const int max_retries = 10;
      size_t sent = 0;
      for (int r = 0; r < max_retries && sent == 0; r++) {
        if (r > 0) delay(5);
        sent = writeContactRespFrame(RESP_CODE_CONTACT, meshcomod);
      }
      out_frame[0] = RESP_CODE_END_OF_CONTACTS;
      memcpy(&out_frame[1], &_most_recent_lastmod,
             4); // include the most recent lastmod, so app can update their 'since'
      sent = 0;
      for (int r = 0; r < max_retries && sent != 5; r++) {
        if (r > 0) delay(5);
        sent = _serial->writeFrame(out_frame, 5);
      }
      _iter_started = false;
    }
  //} else if (!_serial->isWriteBusy()) {
  //  checkConnections();    // TODO - deprecate the 'Connections' stuff
  }
}

void MyMesh::loop() {
  BaseChatMesh::loop();
#if defined(ESP32)
  // A clock that ran ahead was corrected (ClockFloorRTC::setCurrentTime): the core's DM
  // ratchet would keep stamping from the old time until a reboot. See CoreClockRatchets.h.
  { static uint32_t s_txt_step_backs = 0;
    if (rtc_clock.stepBacks() != s_txt_step_backs) {
      s_txt_step_backs = rtc_clock.stepBacks();
      core_clock_ratchets::resetTxt(*this);
    } }
#endif
  companionRetryService();
  drainPendingBlobDeletes();   // evicted contacts' blobs, off the packet path (#222)

  // Session keep-alives for logged-in servers (rooms). The core pinger sends the
  // 9-byte REQ_TYPE_KEEP_ALIVE (+ our sync_since) a room server expects; the ACK
  // back refreshes the server's last_activity for us AND resets its push_failures
  // counter — without it the server abandons a client after any 3 unacknowledged
  // post pushes and never pushes again (simple_room_server: `push_failures < 3`
  // gate in its round-robin push loop), which reads as a one-way-frozen room
  // (issue #89). Upstream left this call commented out ("deprecate the
  // Connections stuff"); the on-device room UI needs it. Cheap: scans 16 slots,
  // transmits only when a connection is armed and due (see the room login branch).
  checkConnections();
#ifdef DISPLAY_CLASS
  uiRequestTick();   // direct-first UI requests: login fallback + delayed REQ (#683)
#endif

  if (g_usb_files_owns_serial) {
    // USB Files owns the USB serial port (ui-touch/UsbFilesSession.h): no console
    // on it, and the companion link skips its USB leg. BLE/TCP/WS still run.
    checkSerialInterface();
  } else if (_cli_rescue) {
    checkCLIRescueCmd();
  } else {
    // Prefer plain-text console commands (e.g. flasher Console) before binary
    // companion parsing — but only when the first byte looks like a command
    // letter (a-z, A-Z). App binary frames use command bytes 1–62; 32–62 are
    // printable, so we must not treat them as console or we break USB app connection.
#if defined(ESP32)
    if (Serial.available() > 0) {
      int first = Serial.peek();
      // Web consoles often send CRLF. Drop a leading line-ending byte so a
      // stale '\r'/'\n' cannot block the next plain-text command.
      if (first == '\r' || first == '\n') {
        Serial.read();
        if (Serial.available() > 0) {
          first = Serial.peek();
        }
      }
      if (first == '<') {
        // Companion frame marker: handled below by checkSerialInterface().
      } else if ((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z')) {
        checkCLIRescueCmd();
      }
    }
#endif
    // Always process companion frames in the same loop so TCP/BLE clients cannot
    // be starved by plain-text console traffic on USB Serial.
    checkSerialInterface();
  }

  // Pending contacts write. On card-less devices the contacts file lives on internal
  // flash (SPIFFS/LittleFS), where a full rewrite can trigger a multi-second GC pass
  // that freezes the whole loop (About "Loop stalls" showed ~18 s on a V4). Adverts
  // refresh existing contacts constantly, so persisting every refresh churns the
  // flash. Save promptly when the contact SET changed (a new/removed node MUST
  // survive a reboot), but coalesce pure refreshes (last-heard time, path, name/GPS
  // of a known node — all self-healing, and a clean reboot flushes them via
  // CMD_REBOOT) to CONTACTS_REFRESH_SAVE_INTERVAL. SD-routed boards (FAT, no GC) are
  // unaffected — contactsOnInternalFlash() is false there, so they always save.
  if (dirty_contacts_expiry && millisHasNowPassed(dirty_contacts_expiry)) {
    bool defer = false;
#if defined(ESP32)
    if (getNumContacts() == _last_saved_contacts_n && _store->contactsOnInternalFlash()
        && !millisHasNowPassed(_next_contacts_refresh_save)) {
      defer = true;   // no add/remove + still inside the refresh window on GC-prone flash
    }
    // ...but a CHANGED contact count used to bypass the window entirely and rewrite the whole
    // table immediately, every time. On a busy mesh that is the common case, not the rare one:
    // each newly-heard node auto-added (and every transient/anon slot) bumps the count, so a
    // burst of new nodes = a burst of full 30 KB rewrites 5 s apart, which is what drives the
    // GC stalls a reporter measured at 11-19 s on two card-less V4s. Give add/remove its own
    // short floor so a burst coalesces into ONE rewrite. Deliberately short (30 s, vs 5 min for
    // pure refreshes): a new node still needs to reach flash promptly, and an unclean power loss
    // inside the window only costs a rediscovery on that node's next advert, whereas the stall
    // it prevents freezes the entire UI. The write stays ATOMIC (tmp + rename) — important on
    // hardware that browns out, which is exactly what these reporters' boards do.
    if (!defer && _store->contactsOnInternalFlash()
        && !millisHasNowPassed(_next_contacts_add_save)) {
      defer = true;
    }
#endif
    if (defer) {
      dirty_contacts_expiry = futureMillis(LAZY_CONTACTS_WRITE_DELAY);   // re-check soon; don't rewrite yet
    } else {
      saveContacts();                 // updates _last_saved_contacts_n + _next_contacts_refresh_save
      dirty_contacts_expiry = 0;
    }
  }
  serviceSyncHistory();   // coalesced app-sync ring / cursor writes

#if defined(ENABLE_ADVERT_ON_BOOT) && ENABLE_ADVERT_ON_BOOT == 1
  // Fire the one-shot boot advert when the scheduled time passes. Flood so
  // it reaches peers across repeaters, refreshing any stale pubkey for us
  // in their contact lists (with auto-add on). Without this, DMs from us
  // silently MAC-fail at peers that still have a prior identity.
  if (!_boot_advert_done && _boot_advert_due_ms != 0 &&
      _ms->getMillis() >= _boot_advert_due_ms) {
    _boot_advert_done = true;
    bool ok = sendAdvert(true);
#ifdef DISPLAY_CLASS
    if (_ui) {
      char dbg[64];
      snprintf(dbg, sizeof(dbg), "TX self-advert flood %s",
               ok ? "ok" : "FAIL");
      _ui->appendDiag(dbg);
    }
#else
    (void)ok;
#endif
  }
#endif

#ifdef DISPLAY_CLASS
  if (_ui) _ui->setHasConnection(_serial->isConnected());
#endif
}

#if defined(ESP32) && (defined(WIFI_SSID) || defined(MULTI_TRANSPORT_COMPANION))
void MyMesh::pushCompanionOtaProgressLine(const char* line) {
  if (!line || !_serial) return;
#if defined(MULTI_TRANSPORT_COMPANION)
  if (s_companion_ota_pinned_reply_target >= 0)
    _serial->setReplyTarget(s_companion_ota_pinned_reply_target);
#endif
  if (!_serial->isConnected()) return;
  int j = 0;
  out_frame[j++] = PUSH_CODE_BINARY_RESPONSE;
  out_frame[j++] = 0;
  uint32_t tag = 0;
  memcpy(&out_frame[j], &tag, 4);
  j += 4;
  int ll = (int)strlen(line);
  if (j + ll > MAX_FRAME_SIZE) ll = MAX_FRAME_SIZE - j;
  memcpy(&out_frame[j], line, (size_t)ll);
  j += ll;
  _serial->writeFrame(out_frame, j);
}

void meshcoreRepeaterTcpOtaEmitLine(const char* line) {
  the_mesh.pushCompanionOtaProgressLine(line);
#ifdef MULTI_TRANSPORT_COMPANION
  if (line && line[0])
    Serial.printf("%s\n", line);
#endif
}
#endif

bool MyMesh::advert() {
  return sendAdvert(false);   // backward-compat: original advert() was zero-hop
}

bool MyMesh::sendAdvert(bool flood) {
  mesh::Packet* pkt;
  if (_prefs.advert_loc_policy == ADVERT_LOC_NONE) {
    pkt = createSelfAdvert(_prefs.node_name);
  } else {
    { double alat = sensors.node_lat, alon = sensors.node_lon;
        advertPosition(alat, alon);
        pkt = createSelfAdvert(_prefs.node_name, alat, alon); }
  }
  if (!pkt) return false;
  if (flood) {
    // Tag the flood advert with the node's default region scope — EXACTLY like the
    // companion CMD_SEND_SELF_ADVERT path (see ~line 3007). Without this the UI's flood
    // advert went out UNSCOPED, so region-scoped repeaters (denyf *) dropped it: an advert
    // sent from the touch screen was never relayed, while the identical advert from the
    // phone app (which DOES scope it) was. (Issue #68.) sendFloodScoped() falls back to a
    // plain unscoped flood when no default region is configured, so this is a no-op then.
    TransportKey default_scope;
    memcpy(&default_scope.key, _prefs.default_scope_key, sizeof(default_scope.key));
    sendFloodScoped(default_scope, pkt, 0);
  } else {
    sendZeroHop(pkt);
  }
  return true;
}

bool MyMesh::getNextCompanionRetryWakeDelay(uint32_t& delay_millis) const {
  if (_active_companion_retries == 0) return false;

  const uint32_t now = _ms->getMillis();
  bool found = false;
  uint32_t shortest_delay = 0;
  for (int i = 0; i < COMPANION_RETRY_SLOTS; i++) {
    const CompanionRetrySlot& slot = _companion_retries[i];
    if (!slot.active) continue;

    const uint32_t candidate = CompanionRetryPolicy::wakeDelay(now, slot.retry_at);
    if (!found || candidate < shortest_delay) {
      shortest_delay = candidate;
      found = true;
    }
  }
  if (found) delay_millis = shortest_delay;
  return found;
}

// Future queue entries, retry echo windows, and contact-write timers are wake
// deadlines; they should not prevent the MCU's idle power-saving path. Report
// only work that is due now. An in-flight retry keeps retry_at in the past until
// its TX callback runs, so the CPU remains awake while the radio is transmitting.
bool MyMesh::hasPendingWork() const {
  const uint32_t now = _ms->getMillis();
  if (_mgr->getOutboundCount(now) > 0) return true;
  if (dirty_contacts_expiry != 0 && millisHasNowPassed(dirty_contacts_expiry)) {
    return true;
  }

  uint32_t retry_delay = 0;
  return getNextCompanionRetryWakeDelay(retry_delay) && retry_delay == 0;
}
