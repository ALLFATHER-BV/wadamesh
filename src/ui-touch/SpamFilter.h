#pragma once
// Spam filter for incoming channel / room / direct messages (Settings > Radio & Mesh >
// Spam filter). Pure logic, no LVGL or Arduino, so it is tested on the host
// (test/spam_filter_test.cpp).
//
// Three independent checks, each a user choice:
//   * Blocked words: a comma or newline separated list. A message is hidden when its
//     text, or the sender's name, contains one of them as a whole word or phrase,
//     ignoring case. "free" hides "FREE money" but not "freedom"; a trailing * makes
//     it a prefix ("free*" hides "freedom" too).
//   * Repeats: the same sender posting the same text again within kRepeatWindowMs.
//     Bots that re-post an advert every few minutes are most of the channel spam.
//   * Floods: a sender posting more than kFloodCount messages within kFloodWindowMs
//     is muted for kFloodMuteMs. A person typing fast does not get near it.
// The sender key is a hash of the channel (or room) and the sender's name, because a
// channel post carries no key: that is all a receiver can tell senders apart by.
#include <stdint.h>
#include <string.h>

namespace spamfilter {

enum Verdict : uint8_t { kPass = 0, kWord, kRepeat, kFlood };

static const uint32_t kRepeatWindowMs = 10UL * 60UL * 1000UL;   // 10 minutes
static const uint32_t kFloodWindowMs  = 60UL * 1000UL;          // 1 minute
static const uint8_t  kFloodCount     = 5;                      // a 6th inside the window mutes
static const uint32_t kFloodMuteMs    = 60UL * 60UL * 1000UL;   // 1 hour

inline uint32_t fnv(const char* s, uint32_t h = 2166136261u) {
  if (!s) return h;
  for (; *s; ++s) { h ^= (uint8_t)*s; h *= 16777619u; }
  return h;
}
inline uint32_t senderKey(const char* thread, const char* sender) {
  return fnv(sender, fnv("\x1f", fnv(thread)));
}

inline char lower(char c) { return (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c; }
// ASCII letters and digits are word characters; so is any UTF-8 byte, so a word in
// another script is matched as a whole too and never split inside a character.
inline bool wordChar(char c) {
  const uint8_t u = (uint8_t)c;
  return (u >= '0' && u <= '9') || (u >= 'a' && u <= 'z') || (u >= 'A' && u <= 'Z') || u >= 0x80;
}

// Does `text` contain the phrase pat[0..plen) as a whole word (prefix when `prefix`)?
inline bool hasPhrase(const char* text, const char* pat, size_t plen, bool prefix) {
  if (!text || !plen) return false;
  for (const char* t = text; *t; ++t) {
    if (t != text && wordChar(t[-1]) && wordChar(pat[0])) continue;   // not at a word start
    size_t i = 0;
    while (i < plen && t[i] && lower(t[i]) == lower(pat[i])) ++i;
    if (i < plen) continue;
    if (prefix || !wordChar(pat[plen - 1]) || !wordChar(t[plen])) return true;
  }
  return false;
}

// Walk the list; true when any entry matches `text`. Entries are trimmed, empty ones
// skipped, and an entry may be a phrase with spaces in it.
inline bool matchesList(const char* list, const char* text) {
  if (!list || !text || !*text) return false;
  const char* p = list;
  while (*p) {
    while (*p == ',' || *p == '\n' || *p == '\r' || *p == ' ' || *p == '\t') ++p;
    const char* s = p;
    while (*p && *p != ',' && *p != '\n' && *p != '\r') ++p;
    const char* e = p;
    while (e > s && (e[-1] == ' ' || e[-1] == '\t')) --e;
    bool prefix = false;
    if (e > s && e[-1] == '*') { prefix = true; --e; while (e > s && e[-1] == ' ') --e; }
    if (e > s && hasPhrase(text, s, (size_t)(e - s), prefix)) return true;
  }
  return false;
}

// Remembers recent senders for the repeat and flood checks. A few hundred bytes.
class Tracker {
 public:
  Verdict check(uint32_t key, const char* body, uint32_t now, bool repeats, bool floods) {
    if (floods) {
      Rate* r = rate(key, now);
      if (r->muted_until && (int32_t)(now - r->muted_until) < 0) return kFlood;
      r->muted_until = 0;
      if ((uint32_t)(now - r->win_start) > kFloodWindowMs) { r->win_start = now; r->count = 0; }
      if (++r->count > kFloodCount) { r->muted_until = now + kFloodMuteMs; return kFlood; }
    }
    if (repeats) {
      const uint32_t th = fnv(body);
      for (Seen& s : _seen)
        if (s.used && s.key == key && s.text == th && (uint32_t)(now - s.t) < kRepeatWindowMs) {
          s.t = now;              // a bot re-posting every 9 minutes stays hidden
          return kRepeat;
        }
      Seen& s = _seen[_seen_next];
      _seen_next = (uint8_t)((_seen_next + 1) % kSeen);
      s.used = true; s.key = key; s.text = th; s.t = now;
    }
    return kPass;
  }
  // Muted-by-flood senders right now (for the settings page).
  int mutedCount(uint32_t now) const {
    int n = 0;
    for (const Rate& r : _rates)
      if (r.used && r.muted_until && (int32_t)(now - r.muted_until) < 0) ++n;
    return n;
  }
  void unmuteAll() { for (Rate& r : _rates) r.muted_until = 0; }

 private:
  struct Seen { bool used; uint32_t key, text, t; };
  struct Rate { bool used; uint32_t key, win_start, muted_until, last; uint8_t count; };
  static const int kSeen = 48, kRates = 24;
  Seen _seen[kSeen] = {};
  Rate _rates[kRates] = {};
  uint8_t _seen_next = 0;
  Rate* rate(uint32_t key, uint32_t now) {
    Rate* free_slot = nullptr; Rate* oldest = &_rates[0];
    for (Rate& r : _rates) {
      if (r.used && r.key == key) { r.last = now; return &r; }
      if (!r.used) { if (!free_slot) free_slot = &r; continue; }
      // Never recycle a sender who is muted right now while an idle slot exists.
      const bool r_muted = r.muted_until && (int32_t)(now - r.muted_until) < 0;
      const bool o_muted = oldest->muted_until && (int32_t)(now - oldest->muted_until) < 0;
      if ((o_muted && !r_muted) || (o_muted == r_muted && (int32_t)(r.last - oldest->last) < 0)) oldest = &r;
    }
    Rate* r = free_slot ? free_slot : oldest;
    *r = Rate{};
    r->used = true; r->key = key; r->win_start = now; r->last = now;
    return r;
  }
};

}  // namespace spamfilter
