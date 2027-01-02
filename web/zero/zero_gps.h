// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// The system's GPS as the UI's GPS fix: gpsd when it has a receiver, else the Cap
// LoRa-1262's NMEA on /dev/serial0; plus the GPX track and WiGLE Wi-Fi logs (zero_gps.cpp).
#include <string>
void zeroGpsBegin();
void zeroGpsPoll();
// Settings > GPS: off closes the port and the gpsd connection.
void zeroGpsSetEnabled(bool on);
struct ZeroGpsStatus {
  bool enabled = false;
  bool port = false, nmea = false, fix = false;
  std::string path;     // the receiver: the serial port, or gpsd's device
  std::string source;   // "gpsd", "serial", or "" (none yet)
  std::string note;     // why the serial port isn't being read
  double lat = 0, lon = 0, alt = 0, speed_mps = 0;
  int sats = 0;
  bool gpx_on = false, wifi_on = false;
  int gpx_points = 0, wifi_seen = 0;
  std::string gpx_path;
};
ZeroGpsStatus zeroGpsStatus();
// One line for the HUD, Device > Hardware and wadamesh-cli: "gpsd, /dev/ttyACM0", "off (...)"...
std::string zeroGpsSourceText(const ZeroGpsStatus& g);
void zeroGpsSetGpx(bool on);
void zeroGpsSetWifiLog(bool on);
void zeroGpsShutdown();
