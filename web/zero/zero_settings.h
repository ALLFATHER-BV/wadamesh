// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// The Cardputer Zero's own settings, which WADAMESH follows rather than keeping copies
// of: the launcher's Settings app sets the backlight level, the screen timeout and the
// volume (~/.config/cardputerzero/config.json). WADAMESH shows them and never changes
// them; the launcher's Settings stays the place to set them.
#include <stdint.h>

// Backlight level, percent (1-100): the launcher's, else the panel's current level,
// else 60. Read once, when first asked.
int zeroSysBrightnessPct();
// Screen timeout in seconds, 0 = never: the launcher's, else 300.
uint32_t zeroSysScreenOffSecs();
// The volume sound plays at, percent: the speaker's PipeWire sink, else the launcher's
// setting; -1 when neither is known. *muted is set when the sink is muted.
int zeroSysVolumePct(bool* muted);   // zero_audio.cpp (it knows the sink)
// The UI's backlight level (0 = screen off, 1-100) onto the panel; only a change is written.
void zeroBacklightFollow(int pct);
// The panel back at the system's level, lit, for whatever takes the screen next.
void zeroSysRestoreBacklight();
// The launcher's own value for a top-level key of its settings file.
bool zeroLauncherSetting(const char* key, long& out);
