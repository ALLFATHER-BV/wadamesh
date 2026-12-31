// SPDX-License-Identifier: GPL-3.0-or-later
// Host test for the spam filter (src/ui-touch/SpamFilter.h): whole-word and phrase
// matching, case, prefixes, list parsing, the repeat window and the flood mute.
// Build + run from the repo root (scripts/run-host-tests.sh does this):
//   c++ -std=c++17 -Wall -Wextra -I src test/test_spam_filter.cpp -o /tmp/t && /tmp/t
#include <assert.h>
#include <stdio.h>

#include "ui-touch/SpamFilter.h"

using namespace spamfilter;

int main() {
  // Whole words, any case.
  assert(matchesList("free", "Get FREE money now"));
  assert(!matchesList("free", "freedom for all"));
  assert(!matchesList("ass", "first class seats"));
  assert(matchesList("free*", "freedom for all"));
  assert(matchesList("free *", "freedom for all"));
  assert(!matchesList("free*", "carefree"));
  // Phrases, separators, blanks.
  assert(matchesList("buy now, crypto", "time to BUY NOW folks"));
  assert(matchesList(" , ,\n crypto \n", "crypto!"));
  assert(!matchesList("buy now", "buy it now"));
  assert(!matchesList("", "anything"));
  assert(!matchesList(" , ,", "anything"));
  assert(!matchesList("spam", ""));
  // Punctuation inside a pattern still matches at the edges.
  assert(matchesList("t.me/", "join t.me/xyz"));
  assert(matchesList("http://", "see http://example.com"));
  // UTF-8 words match whole and never split a character.
  assert(matchesList("\xc3\xa9t\xc3\xa9", "un \xc3\xa9t\xc3\xa9 chaud"));
  assert(!matchesList("\xc3\xa9t\xc3\xa9", "\xc3\xa9t\xc3\xa9s"));
  // A word at the very start and end of the text.
  assert(matchesList("spam", "spam"));
  assert(matchesList("spam", "spam."));
  assert(matchesList("spam", "(spam)"));

  // name: entries and comment lines (block lists).
  assert(matchesName("name:Spam Bot", "spam bot"));
  assert(!matchesName("name:Spam Bot", "Spam Bot 2"));
  assert(!matchesList("name:Spam Bot", "Spam Bot says hi"));   // never a text match
  assert(matchesName("# a comment\nname: Bot X\nfree", "Bot X", true));
  assert(!matchesList("# free\n", "free stuff", true));        // a comment is not an entry
  assert(matchesList("buy now, today\nother", "buy now, today!", true));   // lines keep commas
  assert(!matchesList("buy now, today\nother", "today", true));
  assert(matchesList("buy now, today", "today"));                 // the user's field splits on commas
  assert(matchesList("#spamchan", "join #spamchan now"));         // and has no comments
  assert(listHits("name:Ann\nfree", "hello", "Ann", true));
  assert(listHits("name:Ann\nfree", "free beer", "Bob", true));
  assert(!listHits("name:Ann\nfree", "hello", "Bob", true));

  Tracker t;
  const uint32_t a = senderKey("Public", "Bot"), b = senderKey("Public", "Ann");
  assert(a != b && a != senderKey("#other", "Bot"));
  // Repeats: same sender + same text within 10 minutes.
  uint32_t now = 1000;
  assert(t.check(a, "Visit my shop", now, true, false) == kPass);
  assert(t.check(b, "Visit my shop", now + 1, true, false) == kPass);   // a different sender
  assert(t.check(a, "Visit my shop", now + 60000, true, false) == kRepeat);
  assert(t.check(a, "something else", now + 61000, true, false) == kPass);
  // A re-post every 9 minutes keeps it hidden (the window slides).
  now += 60000;
  for (int i = 1; i <= 4; ++i) assert(t.check(a, "Visit my shop", now + i * 9 * 60000UL, true, false) == kRepeat);
  // After 10 quiet minutes it shows once more.
  now += 4 * 9 * 60000UL;
  assert(t.check(a, "Visit my shop", now + 10 * 60000UL + 1, true, false) == kPass);
  // Repeats off: never hidden.
  assert(t.check(b, "Visit my shop", now, false, false) == kPass);

  // Floods: 5 a minute pass, the 6th mutes for an hour.
  Tracker f;
  const uint32_t c = senderKey("Public", "Flooder");
  uint32_t t0 = 5000;
  for (int i = 0; i < 5; ++i) assert(f.check(c, "x", t0 + i * 1000, false, true) == kPass);
  assert(f.check(c, "y", t0 + 5000, false, true) == kFlood);
  assert(f.mutedCount(t0 + 6000) == 1);
  assert(f.check(c, "z", t0 + 30UL * 60000UL, false, true) == kFlood);     // still muted
  assert(f.check(c, "z", t0 + 61UL * 60000UL, false, true) == kPass);      // mute over
  assert(f.mutedCount(t0 + 61UL * 60000UL) == 0);
  // A person posting 5 a minute, minute after minute, is never muted.
  Tracker g;
  for (int m = 0; m < 10; ++m)
    for (int i = 0; i < 5; ++i) assert(g.check(b, "hi", 1000 + m * 61000UL + i * 2000, false, true) == kPass);
  // Many senders: a muted one keeps its slot.
  Tracker h;
  for (int i = 0; i < 6; ++i) h.check(c, "x", 100 + i, false, true);
  assert(h.mutedCount(200) == 1);
  char nm[8];
  for (int i = 0; i < 60; ++i) { snprintf(nm, sizeof nm, "s%d", i); h.check(senderKey("P", nm), "x", 300 + i, false, true); }
  assert(h.check(c, "x", 1000, false, true) == kFlood);
  h.unmuteAll();
  assert(h.mutedCount(1000) == 0);

  printf("spam filter: all tests passed\n");
  return 0;
}
