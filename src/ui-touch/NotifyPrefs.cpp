// SPDX-License-Identifier: GPL-3.0-or-later
// Notification levels: see NotifyPrefs.h.
#include "NotifyPrefs.h"
#include <string.h>
#include <new>
#if defined(ESP32) || defined(WADA_WEB)
#include <SHA256.h>
#include "../helpers/esp32/SdNvsPrefs.h"
#include "../helpers/esp32/TouchPrefsStore.h"
#endif

namespace notifyPrefs {
namespace {

constexpr const char* NS = "notif";
constexpr int kChRec = 7;   // fingerprint[6] + levels (low nibble messages, high nibble mentions)
constexpr int kCtRec = 7;   // key prefix[6] + level

bool     s_loaded = false;
uint8_t  s_ch[kMaxChannels * kChRec];
int      s_ch_n = 0;
uint8_t* s_ct = nullptr;    // kMaxContacts * kCtRec, allocated on first use
int      s_ct_n = 0;
uint8_t  s_def[3] = { 0xFF, 0xFF, 0xFF };   // 0xFF = not chosen yet: follow the old switches
uint8_t  s_remind = 0;

void fingerprint(const uint8_t secret[32], uint8_t out[6]) {
#if defined(ESP32) || defined(WADA_WEB)
  SHA256 sha;
  static const char tag[] = "wada-notif";   // a fingerprint of the secret, not the secret
  sha.update(tag, sizeof tag - 1);
  sha.update(secret, 32);
  uint8_t full[32];
  sha.finalize(full, sizeof full);
  memcpy(out, full, 6);
#else
  memcpy(out, secret, 6);
#endif
}

void load() {
  if (s_loaded) return;
  s_loaded = true;
  if (!s_ct) s_ct = new (std::nothrow) uint8_t[kMaxContacts * kCtRec];
#if defined(ESP32) || defined(WADA_WEB)
  SdNvsPrefs p;
  if (!p.begin(NS, true)) return;
  size_t n = p.getBytes("ch", s_ch, sizeof s_ch);
  s_ch_n = (int)(n / kChRec);
  if (s_ct) {
    n = p.getBytes("ct", s_ct, (size_t)kMaxContacts * kCtRec);
    s_ct_n = (int)(n / kCtRec);
  }
  s_def[K_MSG] = p.getUChar("d_msg", 0xFF);
  s_def[K_DM]  = p.getUChar("d_dm", 0xFF);
  s_def[K_MEN] = p.getUChar("d_men", 0xFF);
  s_remind = p.getUChar("rem", 0);
  p.end();
#endif
}

bool saveBlob(const char* key, const uint8_t* buf, int bytes) {
#if defined(ESP32) || defined(WADA_WEB)
  SdNvsPrefs p;
  if (!p.begin(NS, false)) return false;
  bool ok;
  if (bytes == 0) { p.remove(key); ok = true; }
  else ok = p.putBytes(key, buf, (size_t)bytes) == (size_t)bytes;
  p.end();
  return ok;
#else
  (void)key; (void)buf; (void)bytes; return true;
#endif
}

void saveUChar(const char* key, uint8_t v) {
#if defined(ESP32) || defined(WADA_WEB)
  SdNvsPrefs p;
  if (!p.begin(NS, false)) return;
  p.putUChar(key, v);
  p.end();
#else
  (void)key; (void)v;
#endif
}

int findRec(const uint8_t* table, int n, int rec, const uint8_t id[6]) {
  for (int i = 0; i < n; i++) if (memcmp(table + i * rec, id, 6) == 0) return i;
  return -1;
}

// Set the level bits of one record (mask/shift pick the nibble); a record whose levels are
// all LVL_DEFAULT is removed. Returns false when a new record would not fit.
bool setRec(uint8_t* table, int& n, int max, int rec, const uint8_t id[6], uint8_t mask, uint8_t val) {
  int i = findRec(table, n, rec, id);
  if (i < 0) {
    if (val == 0) return true;
    if (n >= max) return false;
    i = n++;
    memcpy(table + i * rec, id, 6);
    table[i * rec + 6] = 0;
  }
  uint8_t& b = table[i * rec + 6];
  b = (uint8_t)((b & ~mask) | (val & mask));
  if (b == 0) {
    memmove(table + i * rec, table + (i + 1) * rec, (size_t)(n - i - 1) * rec);
    --n;
  }
  return true;
}

}  // namespace

uint8_t defaultLevel(uint8_t kind) {
  load();
  if (kind > K_MEN) kind = K_MSG;
  const uint8_t v = s_def[kind];
  if (v >= LVL_SILENT && v <= LVL_PERSIST) return v;
#if defined(ESP32) || defined(WADA_WEB)
  const bool on = kind == K_DM ? touchPrefsGetSoundDirect()
                : kind == K_MEN ? touchPrefsGetSoundMentions() : touchPrefsGetSoundMessages();
  return on ? LVL_SINGLE : LVL_SILENT;
#else
  return LVL_SINGLE;
#endif
}

void setDefaultLevel(uint8_t kind, uint8_t level) {
  load();
  if (kind > K_MEN || level < LVL_SILENT || level > LVL_PERSIST) return;
  s_def[kind] = level;
  saveUChar(kind == K_DM ? "d_dm" : kind == K_MEN ? "d_men" : "d_msg", level);
}

uint8_t channelLevel(const uint8_t secret[32], bool mention) {
  if (!secret) return LVL_DEFAULT;
  load();
  uint8_t fp[6];
  fingerprint(secret, fp);
  const int i = findRec(s_ch, s_ch_n, kChRec, fp);
  if (i < 0) return LVL_DEFAULT;
  const uint8_t b = s_ch[i * kChRec + 6];
  return mention ? (uint8_t)(b >> 4) : (uint8_t)(b & 0x0F);
}

bool setChannelLevel(const uint8_t secret[32], bool mention, uint8_t level) {
  if (!secret || level > LVL_PERSIST) return false;
  load();
  uint8_t fp[6];
  fingerprint(secret, fp);
  if (!setRec(s_ch, s_ch_n, kMaxChannels, kChRec, fp, mention ? 0xF0 : 0x0F,
              mention ? (uint8_t)(level << 4) : level)) return false;
  return saveBlob("ch", s_ch, s_ch_n * kChRec);
}

uint8_t contactLevel(const uint8_t pub_key[32]) {
  if (!pub_key) return LVL_DEFAULT;
  load();
  if (!s_ct) return LVL_DEFAULT;
  const int i = findRec(s_ct, s_ct_n, kCtRec, pub_key);
  return i < 0 ? LVL_DEFAULT : (uint8_t)(s_ct[i * kCtRec + 6] & 0x0F);
}

bool setContactLevel(const uint8_t pub_key[32], uint8_t level) {
  if (!pub_key || level > LVL_PERSIST) return false;
  load();
  if (!s_ct) return false;
  if (!setRec(s_ct, s_ct_n, kMaxContacts, kCtRec, pub_key, 0x0F, level)) return false;
  return saveBlob("ct", s_ct, s_ct_n * kCtRec);
}

int contactOverrides() { load(); return s_ct_n; }

uint8_t resolve(uint8_t kind, uint8_t override_level) {
  if (override_level >= LVL_SILENT && override_level <= LVL_PERSIST) return override_level;
  return defaultLevel(kind);
}

uint8_t remindMinutes() {
  load();
  return (s_remind >= 1 && s_remind <= 60) ? s_remind : 2;
}
void setRemindMinutes(uint8_t m) {
  load();
  if (m < 1 || m > 60) return;
  s_remind = m;
  saveUChar("rem", m);
}

int migrateLegacy(bool (*find)(const char* name, uint8_t secret_out[32])) {
#if defined(ESP32) || defined(WADA_WEB)
  // Nothing left to move (the usual case, every boot after the first): return before
  // opening anything. The check below opened this namespace from scratch, which on the
  // SD settings backend read its file off the card: a 2.1 s UI stall 15 s after every
  // start ("[STALL] ui:sbar", T-Deck with SD, 2026-12-31).
  if (touchPrefsChannelMuteCount() == 0) return 0;
  load();
  {
    SdNvsPrefs p;
    if (p.begin(NS, true)) {
      const bool done = p.getUChar("mig", 0) != 0;
      p.end();
      if (done) return 0;
    }
  }
  int moved = 0;
  const int n = touchPrefsChannelMuteCount();
  for (int i = 0; i < n; i++) {
    char name[40];
    uint8_t flags = 0, secret[32];
    if (!touchPrefsChannelMuteAt(i, name, sizeof name, &flags) || !find || !find(name, secret)) continue;
    bool ok = true;
    if (flags & 0x1) ok &= setChannelLevel(secret, false, LVL_SILENT);
    if (flags & 0x2) ok &= setChannelLevel(secret, true, LVL_SILENT);
    if (ok) moved++;
  }
  // Written and kept first; only then the legacy list goes, so a failed write leaves the
  // old mutes in force rather than turning every channel audible.
  saveUChar("mig", 1);
  if (moved == n) touchPrefsClearChannelMutes();
  return moved;
#else
  (void)find;
  return 0;
#endif
}

void reload() { s_loaded = false; s_ch_n = 0; s_ct_n = 0; s_def[0] = s_def[1] = s_def[2] = 0xFF; s_remind = 0; }

const char* levelName(uint8_t level) {
  switch (level) {
    case LVL_SILENT:  return "Silent";
    case LVL_SINGLE:  return "Single";
    case LVL_PERSIST: return "Persistent";
    default:      return "Default";
  }
}

}  // namespace notifyPrefs
