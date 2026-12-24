// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// T-Display P4 (V1) accelerometer, used for auto-rotate (#968).
//
// LilyGo's v1/config.h fits a TDK ICM-20948 at 0x68 on IIC_2 (SDA 20 / SCL 21, the
// P4_I2C1_AUDIO route of Wire1, shared with the ES8311 codec and AW86224 haptic);
// some units carry a QMI8658 at 0x6A there instead, which LilyGo's own driver
// falls back to. Only the accelerometer is used: gyro and magnetometer stay off.
//
// Every transaction takes Wire1 through p4I2c1Acquire() with a short wait, so a
// codec or haptic transfer in flight makes a read return false instead of
// blocking the UI loop. 0x68 is also the HI8561 touch address, but that is on
// Wire (7/8); this driver never touches Wire.
//
// Readings are in the sensor's own frame; the UI maps them to the panel.
#if defined(HAS_TDISPLAY_P4)

#include <stdint.h>

/** Probe once (later calls return the cached answer). False = no IMU, or the bus
 *  was busy: in that case it is tried again on the next call. */
bool p4ImuBegin();

/** True once a supported IMU answered and took its configuration. */
bool p4ImuPresent();

/** Short chip name for logs/About ("ICM-20948", "QMI8658"), "" when absent. */
const char* p4ImuName();

/** Acceleration in g, sensor frame. Wakes the part when it was asleep (the
 *  first reads after that return false while it settles). False = absent, the
 *  bus was busy, or no fresh sample. */
bool p4ImuReadAccelG(float* x, float* y, float* z);

/** Put the accelerometer to sleep (true) or leave it for the next read to wake
 *  (false is a no-op kept for symmetry). */
void p4ImuSleep(bool sleep);

#endif
