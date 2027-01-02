// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// The Cardputer Zero's speaker for the HDMI desktop app (zero_audio.cpp): the tones in
// turn (Hz and ms each), at the system's volume, on a thread of their own. False when
// tones are still playing.
#include <stdint.h>
bool zeroAudioTones(const uint16_t* hz, const uint16_t* ms, int n);
