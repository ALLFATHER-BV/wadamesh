// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// The Cardputer Zero's own hardware as Linux sees it (zero_hw.cpp): Wi-Fi, Bluetooth,
// USB devices and the sensors the kernel exposes. Read-only: the system settings stay
// the authority, WADAMESH shows what they did. A background thread refreshes the
// snapshot (sysfs every 3 s, nmcli / bluetoothctl every 10 s), so reading it is cheap.
#include <stddef.h>
#include <string>
#include <vector>

struct ZeroWifi {
  bool present = false;          // a wireless interface exists
  bool blocked = false;          // rfkill (soft or hard) or NetworkManager's radio switch
  bool hard_blocked = false;     // a hardware switch: not changeable from software
  bool connected = false;        // associated and has an IPv4 address
  std::string iface, ssid, ip;
  int dbm = 0;                   // signal level, 0 = unknown
};
struct ZeroBluetooth {
  bool present = false;          // an HCI adapter exists
  bool blocked = false, hard_blocked = false;
  bool powered = false;          // the adapter is up (bluetoothctl power on)
  std::string adapter;           // "hci0"
  std::vector<std::string> connected;   // names of the connected devices
};
struct ZeroUsbDevice { std::string id, name; };          // id "vvvv:pppp"
struct ZeroSensorReading { std::string device, what, text; };   // "bme280", "temp", "21.4 C"
struct ZeroHw {
  ZeroWifi wifi;
  ZeroBluetooth bt;
  std::vector<ZeroUsbDevice> usb;          // hubs left out
  std::vector<ZeroSensorReading> sensors;  // environment readings (IIO and hwmon)
  std::vector<std::string> motion;         // motion sensors present (IMU, magnetometer)
  bool valid = false;                      // the first refresh has run
};

void zeroHwBegin();
void zeroHwShutdown();
ZeroHw zeroHw();   // a copy of the latest snapshot
void zeroHwPoke();  // something was just changed (wadamesh-gtk's Wi-Fi / Bluetooth pages): refresh it all now

// For the UI (src/ui-touch/UITask.cpp, WADA_ZERO): one-line states and the page texts.
void wadaZeroWifiBrief(char* out, size_t cap);      // "rhinohome", "Off", "Not connected"
void wadaZeroBtBrief(char* out, size_t cap);        // "On", "Off", "2 connected"
void wadaZeroWifiText(char* out, size_t cap);       // the Wi-Fi page
void wadaZeroBtText(char* out, size_t cap);         // the Bluetooth page
void wadaZeroHardwareText(char* out, size_t cap);   // Settings > Device > Hardware, after the model
bool wadaZeroWifiUp();                              // connected
bool wadaZeroWifiOn();                              // enabled (not blocked)
bool wadaZeroBtOn();                                // powered and not blocked
bool wadaZeroBtPresent();
int  wadaZeroWifiDbm();
