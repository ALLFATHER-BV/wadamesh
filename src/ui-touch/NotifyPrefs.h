// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
#include <stddef.h>

// Notification levels (beta_117, #295): how insistently a message is announced, set per
// channel (ordinary messages and @-mentions separately) and per contact or room, with a
// default for each kind of message. A level is an alert policy, never a filter: a Silent
// channel's messages are still stored and still count as unread.
//
//   Default     use the default for that kind of message (Settings > Sound)
//   Silent      no sound, buzz, flash or at-a-glance; unread badges only
//   Single      one alert, as before
//   Persistent  one alert, then a reminder at growing intervals until the chat is read
//               (or the reminders run out after about an hour)
//
// Kept in their own prefs namespace ("notif"), not in the touch Config or in MeshCore's
// contact and channel records. A channel is keyed by a fingerprint of its secret (SHA-256,
// 6 bytes), so a rename keeps its setting and nothing secret is stored; a contact by the
// first 6 bytes of its public key. Each list is one blob under the 2 KB value limit: up to
// 64 channels and 280 contacts with a setting of their own. A full list refuses a new
// entry and says so (setContactLevel / setChannelLevel return false) instead of dropping
// it silently.
namespace notifyPrefs {

enum Level : uint8_t { LVL_DEFAULT = 0, LVL_SILENT = 1, LVL_SINGLE = 2, LVL_PERSIST = 3 };   // LVL_: Arduino.h #defines DEFAULT
enum Kind : uint8_t { K_MSG = 0, K_DM = 1, K_MEN = 2 };

static constexpr int kMaxChannels = 64;
static constexpr int kMaxContacts = 280;

// The default level for a kind of message (never LVL_DEFAULT). Until one is chosen it follows
// the old Settings > Sound switches: on = Single, off = Silent.
uint8_t defaultLevel(uint8_t kind);
void    setDefaultLevel(uint8_t kind, uint8_t level);

// Overrides: LVL_DEFAULT when none is set.
uint8_t channelLevel(const uint8_t secret[32], bool mention);
bool    setChannelLevel(const uint8_t secret[32], bool mention, uint8_t level);
uint8_t contactLevel(const uint8_t pub_key[32]);
bool    setContactLevel(const uint8_t pub_key[32], uint8_t level);
int     contactOverrides();

// The level that applies: the override if there is one, else the kind's default.
uint8_t resolve(uint8_t kind, uint8_t override_level);

// Minutes before the first reminder of a Persistent alert (later ones double, up to 15).
uint8_t remindMinutes();
void    setRemindMinutes(uint8_t m);

// The legacy channel mute bits (touchPrefs "chm", keyed by name) move here once, for the
// channels whose name matches exactly one configured channel. Returns how many moved.
// find(name, secret_out) fills the secret of the one channel with that name.
int migrateLegacy(bool (*find)(const char* name, uint8_t secret_out[32]));

void reload();   // after a settings restore

const char* levelName(uint8_t level);   // "Default", "Silent", "Single", "Persistent" (English, TR() it)

}  // namespace notifyPrefs
