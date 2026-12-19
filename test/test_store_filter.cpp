// SPDX-License-Identifier: GPL-3.0-or-later
// Host test for the Store's Apps search and sort (src/ui-touch/StoreFilter.h, #863):
// case folding, description matches, an empty query, A -> Z / Z -> A, Newest with
// missing dates last, and apps with an update pinned first in every mode. Also the
// #1006 categories (src/ui-touch/StoreCategories.h): id lookup, the "Other"
// fallback, and apps grouped under their heading.
// Build + run from the repo root (scripts/run-host-tests.sh does this):
//   c++ -std=c++17 -Wall -Wextra -I src test/test_store_filter.cpp -o /tmp/t && /tmp/t
#include <assert.h>
#include <stdio.h>
#include <string.h>

#include <string>

#include "ui-touch/StoreCategories.h"
#include "ui-touch/StoreFilter.h"

using namespace storefilter;

namespace {

std::string order(const SortKey* keys, int n, uint8_t mode) {
  int view[16];
  for (int i = 0; i < n; ++i) view[i] = i;
  sortView(view, n, keys, mode);
  std::string s;
  for (int i = 0; i < n; ++i) { if (i) s += ","; s += keys[view[i]].name; }
  return s;
}

void testMatch() {
  assert(appMatches("RF Monitor", "monitor", "RSSI and noise", ""));
  assert(appMatches("RF Monitor", "monitor", "RSSI and noise", nullptr));
  assert(appMatches("RF Monitor", "monitor", "RSSI and noise", "rf mon"));
  assert(appMatches("RF Monitor", "monitor", "RSSI and noise", "MONITOR"));
  assert(appMatches("Snake", "snake", "The classic. Swipe to steer.", "STEER"));   // desc
  assert(appMatches("Tetris", "tetris", "", "etri"));
  assert(!appMatches("Snake", "snake", "The classic", "tetris"));
  assert(appMatches("Space Invaders", "spaceinvaders", nullptr, "spaceinv"));     // id
  assert(!appMatches("Mine", "mine", nullptr, "classic"));   // sideload: no desc
  // UTF-8 bytes compare exactly; only ASCII folds.
  assert(appMatches("ProTreck", "protreck", "déniv", "déniv"));
  assert(!appMatches("ProTreck", "protreck", "déniv", "DÉNIV"));
  char q[8];
  trimQuery(q, sizeof q, "   ");
  assert(q[0] == 0);
  trimQuery(q, sizeof q, "  snake  ");
  assert(strcmp(q, "snake") == 0);
  trimQuery(q, sizeof q, "abcdefghijk");
  assert(strcmp(q, "abcdefg") == 0);
}

void testDates() {
  assert(validDate("2026-11-23"));
  assert(!validDate(""));
  assert(!validDate(nullptr));
  assert(!validDate("2026-1-23"));
  assert(!validDate("2026/11/23"));
  assert(!validDate("2026-11-233"));
}

void testSort() {
  const SortKey k[] = {
    { "snake",   "2026-08-04", false, 0 },
    { "Airtime", "2026-10-15", false, 0 },
    { "Breakout","2026-08-04", false, 0 },
    { "ping",    "",           false, 0 },
    { "Music",   "bad",        false, 0 },
    { "ebook",   "2026-11-02", false, 0 },
  };
  const int n = 6;
  assert(order(k, n, SORT_AZ) == "Airtime,Breakout,ebook,Music,ping,snake");
  assert(order(k, n, SORT_ZA) == "snake,ping,Music,ebook,Breakout,Airtime");
  // Newest first; same-day ties by name; missing/bad dates last, by name.
  assert(order(k, n, SORT_NEWEST) == "ebook,Airtime,Breakout,snake,Music,ping");
  assert(nextSort(SORT_AZ) == SORT_ZA && nextSort(SORT_ZA) == SORT_NEWEST && nextSort(SORT_NEWEST) == SORT_AZ);
}

void testUpdatesPinned() {
  const SortKey k[] = {
    { "Airtime", "2026-10-15", false, 0 },
    { "Zork",    "2026-01-01", true, 0 },
    { "Monitor", "",           true, 0 },
    { "Blackjack","2026-11-20", false, 0 },
    { "Holdem",  "2026-11-14", true, 0 },
  };
  const int n = 5;
  assert(order(k, n, SORT_AZ) == "Holdem,Monitor,Zork,Airtime,Blackjack");
  assert(order(k, n, SORT_ZA) == "Zork,Monitor,Holdem,Blackjack,Airtime");
  assert(order(k, n, SORT_NEWEST) == "Holdem,Zork,Monitor,Blackjack,Airtime");
  // A filtered view (a search) keeps the matching updates pinned.
  int view[] = { 0, 3, 2 };
  sortView(view, 3, k, SORT_AZ);
  assert(view[0] == 2 && view[1] == 0 && view[2] == 3);
}

void testStableOnEqualNames() {
  const SortKey k[] = { { "Same", "", false, 0 }, { "same", "", false, 0 }, { "SAME", "", false, 0 } };
  int view[] = { 0, 1, 2 };
  sortView(view, 3, k, SORT_ZA);
  assert(view[0] == 0 && view[1] == 1 && view[2] == 2);   // catalog order kept
}

void testGroups() {
  // Below the pinned updates, headings keep their order and each sorts inside.
  SortKey k[] = {
    { "Snake",    "2026-08-04", false, 6 },
    { "Ping",     "2026-09-01", false, 1 },
    { "Airtime",  "2026-10-15", false, 1 },
    { "Tetris",   "2026-11-01", false, 6 },
    { "Weather",  "",           true,  3 },
    { "Unknown",  "2026-12-01", false, storecat::kOther },
    { "Calc",     "2026-07-01", true,  5 },
  };
  const int n = 7;
  assert(order(k, n, SORT_AZ) == "Calc,Weather,Airtime,Ping,Snake,Tetris,Unknown");
  assert(order(k, n, SORT_ZA) == "Weather,Calc,Ping,Airtime,Tetris,Snake,Unknown");
  assert(order(k, n, SORT_NEWEST) == "Calc,Weather,Airtime,Ping,Tetris,Snake,Unknown");
}

void testCategories() {
  using namespace storecat;
  assert(kCatCount == 7);
  assert(catIndex("mesh") == 0 && catIndex("games") == kCatCount - 1);
  assert(catIndex("") == kOther && catIndex(nullptr) == kOther && catIndex("Mesh") == kOther);
  assert(strcmp(catName(catIndex("rf")), "Radio & RF Tools") == 0);
  assert(strcmp(catName(kOther), "Other") == 0 && strcmp(catShortName(kOther), "Other") == 0);
  // A subcategory id is only unique inside its category.
  const uint8_t mesh = catIndex("mesh"), diag = catIndex("diag");
  assert(subIndex(mesh, "traffic") == 4 && subIndex(diag, "traffic") == 1);
  assert(strcmp(subName(diag, subIndex(diag, "traffic")), "Traffic Analysis") == 0);
  assert(subIndex(mesh, "arcade") == kCats[mesh].n_subs);
  assert(strcmp(subName(mesh, kCats[mesh].n_subs), "Other") == 0);
  assert(subIndex(kOther, "routing") == 0 && strcmp(subName(kOther, 0), "Other") == 0);
  assert(groupOf(2, 3, kAll) == 2 && groupOf(2, 3, 2) == 3);
  // Ids are unique, and every heading has a name and a short label.
  for (uint8_t i = 0; i < kCatCount; ++i) {
    assert(kCats[i].name[0] && kCats[i].short_name[0] && kCats[i].n_subs > 0);
    for (uint8_t j = i + 1; j < kCatCount; ++j) assert(strcmp(kCats[i].id, kCats[j].id) != 0);
    for (uint8_t a = 0; a < kCats[i].n_subs; ++a)
      for (uint8_t b = a + 1; b < kCats[i].n_subs; ++b)
        assert(strcmp(kCats[i].subs[a].id, kCats[i].subs[b].id) != 0);
  }
}

}  // namespace

int main() {
  testMatch();
  testDates();
  testSort();
  testUpdatesPinned();
  testStableOnEqualNames();
  testGroups();
  testCategories();
  printf("test_store_filter: all passed\n");
  return 0;
}
