// SPDX-License-Identifier: GPL-3.0-or-later
// Host test for the channel and contact lists in src/DataStore.cpp (#1034): a power cut
// while saving, or a file that does not open or read at boot, must not cost the list.
// Build: g++ -std=c++17 -DESP32 -I test/datastore_fakes -I src -o /tmp/t \
//          test/test_datastore_lists.cpp src/DataStore.cpp && /tmp/t
#include <Arduino.h>
#include "DataStore.h"

static int g_failed = 0;
#define CHECK(c) do { if (!(c)) { printf("  FAIL line %d: %s\n", __LINE__, #c); g_failed++; } } while (0)

struct Host : DataStoreHost {
  std::vector<ChannelDetails> ch;
  std::vector<ContactInfo> co;
  bool onContactLoaded(const ContactInfo& c) override { co.push_back(c); return true; }
  bool getContactForSave(uint32_t i, ContactInfo& c) override { if (i >= co.size()) return false; c = co[i]; return true; }
  bool onChannelLoaded(uint8_t i, const ChannelDetails& c) override { if (ch.size() <= i) ch.resize(i + 1); ch[i] = c; return true; }
  bool getChannelForSave(uint8_t i, ChannelDetails& c) override { if (i >= ch.size()) return false; c = ch[i]; return true; }
  void addCh(const char* n) { ChannelDetails c{}; strcpy(c.name, n); c.channel.secret[0] = n[0]; ch.push_back(c); }
  void addCo(const char* n) { ContactInfo c{}; strcpy(c.name, n); c.type = 1; co.push_back(c); }
};

static mesh::RTCClock rtc;
static void seed(fs::FS& f) {
  Host h; h.addCh("Public"); h.addCh("#test"); h.addCh("private");
  h.addCo("alice"); h.addCo("bob");
  DataStore s(f, rtc); s.saveChannels(&h); s.saveContacts(&h);
}
static Host boot(fs::FS& f) { Host h; DataStore s(f, rtc); s.loadContacts(&h); s.loadChannels(&h); return h; }

static void powerCutWhileSavingChannels() {
  puts("power cut at every step of a channel save");
  bool finished = false;
  for (long cut = 0; !finished && cut < 100; cut++) {
    fs::FS f; seed(f);
    { Host h; DataStore s(f, rtc); s.loadChannels(&h); h.addCh("new");
      f.disk.ops_left = cut;
      try { s.saveChannels(&h); finished = true; } catch (PowerCut&) {}
      f.disk.ops_left = -1; }
    const size_t n = boot(f).ch.size();
    CHECK(n == 3 || n == 4);      // the old list or the new one, never less
    if (finished) CHECK(n == 4);
  }
  CHECK(finished);
}

static void openFailsOnce(bool as_dir) {
  puts("a file that fails to open once is retried");
  fs::FS f; seed(f);
  f.disk.fail_as_dir = as_dir;
  f.disk.open_fails["/channels2"] = 1; f.disk.open_fails["/contacts3"] = 1;
  Host h = boot(f);
  CHECK(h.ch.size() == 3); CHECK(h.co.size() == 2);
}

static void openFailsAllSession(bool as_dir) {
  puts("files that do not open for a whole session survive that session's saves");
  fs::FS f; seed(f);
  const auto contacts = f.disk.files["/contacts3"], channels = f.disk.files["/channels2"];
  f.disk.fail_as_dir = as_dir;
  f.disk.open_fails["/channels2"] = -1; f.disk.open_fails["/contacts3"] = -1;
  { Host h; DataStore s(f, rtc); s.loadContacts(&h); s.loadChannels(&h);
    CHECK(h.ch.empty()); CHECK(h.co.empty());
    h.addCh("Public"); h.addCh("re-added"); h.addCo("carol");
    s.saveChannels(&h); s.saveContacts(&h); }
  f.disk.open_fails.clear();
  CHECK(f.disk.files["/contacts3"] == contacts);      // held back, as after a short read
  CHECK(f.disk.files["/channels2.bad"] == channels);  // set aside, so re-adding still works
  CHECK(boot(f).ch.size() == 2);
}

static void channelReadStops() {
  puts("a channel read that stops early does not cost the rest");
  fs::FS f; seed(f);
  const auto channels = f.disk.files["/channels2"];
  f.disk.read_stops["/channels2"] = 68;
  Host h; DataStore s(f, rtc); s.loadChannels(&h);
  CHECK(h.ch.size() == 1);
  s.saveChannels(&h);
  f.disk.read_stops.clear();
  CHECK(f.disk.files["/channels2.bad"] == channels);
  // A second save in the same session replaces the live file only.
  s.saveChannels(&h);
  CHECK(f.disk.files["/channels2.bad"] == channels);
}

static void ordinaryUse() {
  puts("first boot, save, reload, remove");
  fs::FS f;
  Host h = boot(f); CHECK(h.ch.empty()); CHECK(h.co.empty());
  seed(f); h = boot(f);
  CHECK(h.ch.size() == 3 && !strcmp(h.ch[2].name, "private") && h.ch[2].channel.secret[0] == 'p');
  CHECK(h.co.size() == 2);
  DataStore s(f, rtc); h.ch.pop_back(); s.saveChannels(&h);
  CHECK(boot(f).ch.size() == 2);
  CHECK(!f.disk.files.count("/channels2.tmp")); CHECK(!f.disk.files.count("/channels2.bad"));
}

int main() {
  ordinaryUse(); powerCutWhileSavingChannels(); channelReadStops();
  for (bool as_dir : {false, true}) { openFailsOnce(as_dir); openFailsAllSession(as_dir); }
  printf("%s (%d failed)\n", g_failed ? "FAILED" : "ALL OK", g_failed);
  return g_failed != 0;
}
