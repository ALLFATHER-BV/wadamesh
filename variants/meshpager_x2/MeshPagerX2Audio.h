// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// MeshPager X2 speaker path: ES8311 codec (0x18, on I2C1 with the sensors, powered by
// SEN_EN) feeding the NS4150B class-D amp, whose enable is expander line 18 (PA_PWR).
// I2S MCLK 38 / BCK 39 / WS 40 / DOUT 41. The same driver as the Wio Tracker L2's
// (WioTrackerL2Audio), on this board's bus and expander.
//
// Threading: every codec and expander write happens on the caller's task --
// mpx2AudioPlay() brings the path up, mpx2AudioService() takes it down -- and only the
// blocking I2S writes run on a short worker task. Both must be called from the UI task.
#include <stddef.h>
#include <stdint.h>

// Start a chime of up to four notes (freq Hz / duration ms pairs) at `volPct` (0..100,
// the codec's hardware volume). Returns false, and leaves the amp off, if a chime is
// already playing, internal RAM is too tight for the I2S driver, or the codec/expander
// did not answer.
bool mpx2AudioPlay(const uint16_t* freqs, const uint16_t* durationsMs, uint8_t count, uint8_t volPct);

// Call every UI loop: once the worker has finished, mutes the codec, powers its DAC
// down, frees the I2S driver and drops the amp enable. It also performs the codec and
// amp bring-up that mpx2AudioStreamBegin() asks for.
void mpx2AudioService();

bool mpx2AudioBusy();

// PCM streaming for the Lua audio engine (Music, #1014). Call these three from the
// audio worker task, never from the UI task: Begin hands the I2C bring-up to
// mpx2AudioService() and waits for it, so calling it on the UI task would only time
// out. Begin waits out a chime still playing, then returns false if the bring-up
// failed or wasn't serviced within ~2 s. `rate` must be in the ES8311 rate table
// (8 kHz to 48 kHz). Write sends mono 16-bit frames over I2S only. End leaves the
// codec and amp shutdown to the next mpx2AudioService().
bool mpx2AudioStreamBegin(uint32_t rate, uint8_t volPct);
bool mpx2AudioStreamWrite(const int16_t* samples, size_t frames);
void mpx2AudioStreamEnd();
