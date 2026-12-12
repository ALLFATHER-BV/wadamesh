// SPDX-License-Identifier: GPL-3.0-or-later
// The Cardputer Zero's hardware as Linux has it (see zero_hw.h). Everything here reads;
// nothing changes a setting. Sources, cheapest first:
//   Wi-Fi      /sys/class/net (the wireless interface, operstate), /sys/class/rfkill,
//              /proc/net/wireless (signal), the interface's IPv4; the SSID from iwgetid or
//              NetworkManager, and NetworkManager's own radio switch (nmcli radio wifi)
//   Bluetooth  /sys/class/bluetooth, rfkill, the adapter's UP flag (HCIGETDEVINFO), and
//              the connected devices from bluetoothctl
//   USB        /sys/bus/usb/devices, hubs left out
//   sensors    IIO (/sys/bus/iio/devices) and hwmon (/sys/class/hwmon): temperature,
//              humidity, pressure and light from anything the kernel has a driver for, e.g.
//              a BME280 or SHT3x on the Grove port or a Cap, enabled with a dtoverlay. The
//              Zero's own chips are left out or shown elsewhere (CPU, battery, IO expander).
#include "zero_hw.h"
#include "zero_gps.h"
#include <arpa/inet.h>
#include <dirent.h>
#include <ifaddrs.h>
#include <math.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>
#include <algorithm>
#include <atomic>
#include <mutex>
#include <thread>

namespace {
std::mutex s_mu;
ZeroHw s_hw;
std::atomic<bool> s_run{false};
std::atomic<bool> s_poke{false};   // zeroHwPoke: a full refresh now
std::thread s_thread;
bool s_nm_wifi_off = false;   // the worker's: NetworkManager's radio switch, read every ~10 s

std::string readLine(const std::string& path) {
  FILE* f = fopen(path.c_str(), "r");
  if (!f) return "";
  char b[256] = {0};
  if (!fgets(b, sizeof b, f)) b[0] = 0;
  fclose(f);
  size_t n = strlen(b);
  while (n && (b[n - 1] == '\n' || b[n - 1] == ' ' || b[n - 1] == '\r')) b[--n] = 0;
  return b;
}
bool exists(const std::string& path) { return access(path.c_str(), F_OK) == 0; }
bool readNum(const std::string& path, double& v) {
  const std::string s = readLine(path);
  if (s.empty()) return false;
  char* end = nullptr;
  v = strtod(s.c_str(), &end);
  return end != s.c_str();
}
std::vector<std::string> listDir(const std::string& dir) {
  std::vector<std::string> out;
  if (DIR* d = opendir(dir.c_str())) {
    while (dirent* e = readdir(d)) if (e->d_name[0] != '.') out.push_back(e->d_name);
    closedir(d);
  }
  std::sort(out.begin(), out.end());
  return out;
}
// A command's whole output, trailing newlines trimmed ("" if it fails or is missing).
std::string run(const char* cmd) {
  std::string out;
  if (FILE* p = popen(cmd, "r")) {
    char b[256];
    while (fgets(b, sizeof b, p)) out += b;
    pclose(p);
  }
  while (!out.empty() && (out.back() == '\n' || out.back() == ' ')) out.pop_back();
  return out;
}

void readRfkill(ZeroHw& h) {
  for (const std::string& r : listDir("/sys/class/rfkill")) {
    const std::string base = "/sys/class/rfkill/" + r + "/";
    const std::string type = readLine(base + "type");
    const bool soft = readLine(base + "soft") == "1", hard = readLine(base + "hard") == "1";
    if (type == "wlan") { h.wifi.blocked |= soft || hard; h.wifi.hard_blocked |= hard; }
    else if (type == "bluetooth") { h.bt.blocked |= soft || hard; h.bt.hard_blocked |= hard; }
  }
}

void readWifi(ZeroHw& h, bool slow, const ZeroHw& prev) {
  ZeroWifi& w = h.wifi;
  for (const std::string& n : listDir("/sys/class/net"))
    if (exists("/sys/class/net/" + n + "/wireless") || exists("/sys/class/net/" + n + "/phy80211")) { w.iface = n; break; }
  w.present = !w.iface.empty();
  if (!w.present) return;
  ifaddrs* ifs = nullptr;
  if (getifaddrs(&ifs) == 0) {
    for (ifaddrs* i = ifs; i; i = i->ifa_next) {
      if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || w.iface != i->ifa_name || !(i->ifa_flags & IFF_UP)) continue;
      char ip[INET_ADDRSTRLEN];
      inet_ntop(AF_INET, &((sockaddr_in*)i->ifa_addr)->sin_addr, ip, sizeof ip);
      w.ip = ip;
      break;
    }
    freeifaddrs(ifs);
  }
  w.connected = readLine("/sys/class/net/" + w.iface + "/operstate") == "up" && !w.ip.empty();
  // /proc/net/wireless: "wlan0: 0000   70.  -40.  -256 ..." (link quality, level dBm, noise)
  if (FILE* f = fopen("/proc/net/wireless", "r")) {
    char line[256];
    while (fgets(line, sizeof line, f)) {
      char name[32]; int status; double link, level;
      if (sscanf(line, " %31[^:]: %x %lf %lf", name, &status, &link, &level) == 4 && w.iface == name) {
        int dbm = (int)lround(level);
        if (dbm > 0) dbm -= 256;   // some drivers report it unsigned
        w.dbm = w.connected && dbm < 0 ? dbm : 0;
      }
    }
    fclose(f);
  }
  if (slow) s_nm_wifi_off = run("nmcli radio wifi 2>/dev/null") == "disabled";
  // NetworkManager's "Wi-Fi off" is a soft rfkill on most drivers, but not all: ask it too.
  if (s_nm_wifi_off) w.blocked = true;
  if (!slow) {   // the slow facts (process runs) carry over between the slow refreshes
    w.ssid = w.connected ? prev.wifi.ssid : "";
    return;
  }
  if (!w.connected) return;
  std::string ssid = run(("iwgetid -r " + w.iface + " 2>/dev/null").c_str());
  if (ssid.empty()) {
    // nmcli -t: '*' marks the network in use; ':' inside a field comes escaped as '\:'.
    const std::string list = run("nmcli -t -f IN-USE,SSID dev wifi list --rescan no 2>/dev/null");
    size_t at = 0;
    while (at < list.size()) {
      size_t nl = list.find('\n', at);
      if (nl == std::string::npos) nl = list.size();
      const std::string l = list.substr(at, nl - at);
      if (l.size() > 2 && l[0] == '*' && l[1] == ':') {
        for (size_t i = 2; i < l.size(); ++i) {
          if (l[i] == '\\' && i + 1 < l.size()) ++i;
          ssid += l[i];
        }
        break;
      }
      at = nl + 1;
    }
  }
  w.ssid = ssid;
}

// The adapter's UP flag, as hciconfig reads it: HCIGETDEVINFO on an HCI socket.
// struct hci_dev_info starts { u16 dev_id; char name[8]; bdaddr_t bdaddr (6); u32 flags; ...}.
int hciUp(int dev) {
  const int fd = socket(31 /*AF_BLUETOOTH*/, SOCK_RAW | SOCK_CLOEXEC, 1 /*BTPROTO_HCI*/);
  if (fd < 0) return -1;
  unsigned char info[512] = {0};
  info[0] = (unsigned char)(dev & 0xff); info[1] = (unsigned char)(dev >> 8);
  const unsigned long HCIGETDEVINFO = _IOR('H', 211, int);
  const int r = ioctl(fd, HCIGETDEVINFO, info);
  close(fd);
  if (r < 0) return -1;
  uint32_t flags;
  memcpy(&flags, info + 16, 4);
  return (flags & 1u) ? 1 : 0;   // HCI_UP
}

void readBluetooth(ZeroHw& h, bool slow, const ZeroHw& prev) {
  ZeroBluetooth& b = h.bt;
  for (const std::string& n : listDir("/sys/class/bluetooth"))
    if (!n.compare(0, 3, "hci") && n.find(':') == std::string::npos) { b.adapter = n; break; }
  b.present = !b.adapter.empty();
  if (!b.present) return;
  const int up = hciUp(atoi(b.adapter.c_str() + 3));
  b.powered = up < 0 ? !b.blocked : up == 1;   // no HCI socket (a container): go by rfkill
  if (!b.powered) return;
  if (!slow) { b.connected = prev.bt.connected; return; }
  // "Device AA:BB:CC:DD:EE:FF Name" per connected device (BlueZ 5.65+).
  const std::string list = run("timeout 2 bluetoothctl devices Connected 2>/dev/null");
  size_t at = 0;
  while (at < list.size()) {
    size_t nl = list.find('\n', at);
    if (nl == std::string::npos) nl = list.size();
    const std::string l = list.substr(at, nl - at);
    if (!l.compare(0, 7, "Device ") && l.size() > 25) b.connected.push_back(l.substr(25));
    at = nl + 1;
  }
}

void readUsb(ZeroHw& h) {
  for (const std::string& n : listDir("/sys/bus/usb/devices")) {
    const std::string base = "/sys/bus/usb/devices/" + n + "/";
    const std::string vid = readLine(base + "idVendor");
    if (vid.empty() || readLine(base + "bDeviceClass") == "09") continue;   // an interface, or a hub
    ZeroUsbDevice d;
    d.id = vid + ":" + readLine(base + "idProduct");
    d.name = readLine(base + "product");
    if (d.name.empty()) d.name = readLine(base + "manufacturer");
    if (d.name.empty()) d.name = d.id;
    h.usb.push_back(d);
  }
}

std::string fmt(double v, int decimals, const char* unit) {
  char b[48];
  snprintf(b, sizeof b, "%.*f %s", decimals, v, unit);
  return b;
}
// One channel: "temp" -> "21.4 C". IIO units: temperature m°C, humidity m%RH, pressure kPa,
// illuminance lux (the kernel's ABI); a _raw value is (raw + offset) * scale in the same.
bool iioChannel(const std::string& dir, const std::string& file, ZeroSensorReading& r) {
  static const struct { const char* type; const char* what; double mul; int dec; const char* unit; } k[] = {
    {"temp", "temp", 0.001, 1, "C"}, {"humidityrelative", "humidity", 0.001, 0, "%"},
    {"pressure", "pressure", 10.0, 0, "hPa"}, {"illuminance", "light", 1.0, 0, "lx"},
  };
  if (file.compare(0, 3, "in_")) return false;
  const bool raw = file.size() > 4 && !file.compare(file.size() - 4, 4, "_raw");
  const bool input = file.size() > 6 && !file.compare(file.size() - 6, 6, "_input");
  if (!raw && !input) return false;
  const std::string chan = file.substr(3, file.size() - 3 - (raw ? 4 : 6));   // "temp", "temp0", "humidityrelative"
  for (const auto& t : k) {
    const size_t tl = strlen(t.type);
    if (chan.compare(0, tl, t.type) || (chan.size() > tl && !isdigit((unsigned char)chan[tl]))) continue;
    double v;
    if (!readNum(dir + "/" + file, v)) return false;
    if (raw) {
      double scale = 1, offset = 0;
      if (!readNum(dir + "/in_" + chan + "_scale", scale)) readNum(dir + "/in_" + std::string(t.type) + "_scale", scale);
      if (!readNum(dir + "/in_" + chan + "_offset", offset)) readNum(dir + "/in_" + std::string(t.type) + "_offset", offset);
      v = (v + offset) * scale;
    }
    r.what = t.what;
    r.text = fmt(v * t.mul, t.dec, t.unit);
    return true;
  }
  return false;
}

void readSensors(ZeroHw& h) {
  for (const std::string& n : listDir("/sys/bus/iio/devices")) {
    if (n.compare(0, 10, "iio:device")) continue;
    const std::string dir = "/sys/bus/iio/devices/" + n;
    const std::string name = readLine(dir + "/name");
    if (name == "m5ioe1") continue;   // the Zero's IO expander: its ADC and die temperature
    const std::vector<std::string> files = listDir(dir);
    bool motion = false;
    for (const std::string& f : files)
      if (!f.compare(0, 9, "in_accel_") || !f.compare(0, 11, "in_anglvel_") || !f.compare(0, 8, "in_magn_")) motion = true;
    if (motion) { h.motion.push_back(name); continue; }   // its temperature is the chip's own
    for (const std::string& f : files) {
      ZeroSensorReading r;
      if (f.find("_raw") != std::string::npos && exists(dir + "/" + f.substr(0, f.size() - 4) + "_input")) continue;
      if (iioChannel(dir, f, r)) { r.device = name; h.sensors.push_back(r); }
    }
  }
  for (const std::string& n : listDir("/sys/class/hwmon")) {
    const std::string dir = "/sys/class/hwmon/" + n;
    const std::string name = readLine(dir + "/name");
    // Shown elsewhere: the CPU (HUD), the battery gauge (Battery), the Pi's undervoltage flag.
    if (name == "cpu_thermal" || name == "rpi_volt" || !name.compare(0, 7, "bq27220") || name.find("battery") != std::string::npos) continue;
    for (const std::string& f : listDir(dir)) {
      double v;
      const bool temp = !f.compare(0, 4, "temp") && f.size() > 6 && !f.compare(f.size() - 6, 6, "_input");
      const bool hum = !f.compare(0, 8, "humidity") && f.size() > 6 && !f.compare(f.size() - 6, 6, "_input");
      if ((!temp && !hum) || !readNum(dir + "/" + f, v)) continue;
      ZeroSensorReading r;
      r.device = name;
      r.what = temp ? "temp" : "humidity";
      r.text = temp ? fmt(v / 1000.0, 1, "C") : fmt(v / 1000.0, 0, "%");
      h.sensors.push_back(r);
    }
  }
}

ZeroHw refresh(bool slow, const ZeroHw& prev) {
  ZeroHw h;
  readRfkill(h);
  readWifi(h, slow, prev);
  readBluetooth(h, slow, prev);
  readUsb(h);
  readSensors(h);
  h.valid = true;
  return h;
}

void loop() {
  int n = 0;
  while (s_run) {
    const ZeroHw prev = zeroHw();
    const bool poked = s_poke.exchange(false);
    const bool slow = poked || n % 3 == 0 || !prev.valid;   // the process runs every ~10 s
    ZeroHw h = refresh(slow, prev);
    { std::lock_guard<std::mutex> l(s_mu); s_hw = std::move(h); }
    n = slow ? 1 : n + 1;
    for (int i = 0; i < 30 && s_run && !s_poke; ++i) usleep(100 * 1000);
  }
}

std::string joinNames(const std::vector<std::string>& v) {
  std::string s;
  for (const std::string& x : v) { if (!s.empty()) s += ", "; s += x; }
  return s;
}
}  // namespace

void zeroHwBegin() {
  if (s_run) return;
  { ZeroHw h = refresh(true, ZeroHw()); std::lock_guard<std::mutex> l(s_mu); s_hw = std::move(h); }   // the boot log has it at once
  s_run = true;
  s_thread = std::thread(loop);
}
void zeroHwShutdown() {
  s_run = false;
  if (s_thread.joinable()) s_thread.join();
}
ZeroHw zeroHw() { std::lock_guard<std::mutex> l(s_mu); return s_hw; }
void zeroHwPoke() { s_poke = true; }

// ---- the UI's texts ----------------------------------------------------------------------
bool wadaZeroWifiUp() { return zeroHw().wifi.connected; }
bool wadaZeroWifiOn() { const ZeroWifi w = zeroHw().wifi; return w.present && !w.blocked; }
bool wadaZeroBtOn() { const ZeroBluetooth b = zeroHw().bt; return b.present && !b.blocked && b.powered; }
bool wadaZeroBtPresent() { return zeroHw().bt.present; }
int wadaZeroWifiDbm() { return zeroHw().wifi.dbm; }

void wadaZeroWifiBrief(char* out, size_t cap) {
  const ZeroWifi w = zeroHw().wifi;
  if (!w.present) snprintf(out, cap, "No Wi-Fi");
  else if (w.blocked) snprintf(out, cap, "Off");
  else if (w.connected) snprintf(out, cap, "%s", w.ssid.empty() ? "Connected" : w.ssid.c_str());
  else snprintf(out, cap, "Not connected");
}
void wadaZeroBtBrief(char* out, size_t cap) {
  const ZeroBluetooth b = zeroHw().bt;
  if (!b.present) snprintf(out, cap, "No Bluetooth");
  else if (b.blocked || !b.powered) snprintf(out, cap, "Off");
  else if (!b.connected.empty()) snprintf(out, cap, "%d connected", (int)b.connected.size());
  else snprintf(out, cap, "On");
}
void wadaZeroWifiText(char* out, size_t cap) {
  const ZeroWifi w = zeroHw().wifi;
  if (!w.present) { snprintf(out, cap, "No Wi-Fi adapter found."); return; }
  if (w.hard_blocked) { snprintf(out, cap, "%s: off (hardware switch)", w.iface.c_str()); return; }
  if (w.blocked) { snprintf(out, cap, "%s: off", w.iface.c_str()); return; }
  if (!w.connected) { snprintf(out, cap, "%s: on, not connected", w.iface.c_str()); return; }
  char sig[24] = "";
  if (w.dbm) snprintf(sig, sizeof sig, "  \xC2\xB7  %d dBm", w.dbm);
  snprintf(out, cap, "Connected to %s\n%s %s%s", w.ssid.empty() ? "a network" : w.ssid.c_str(), w.iface.c_str(), w.ip.c_str(), sig);
}
void wadaZeroBtText(char* out, size_t cap) {
  const ZeroBluetooth b = zeroHw().bt;
  if (!b.present) { snprintf(out, cap, "No Bluetooth adapter found."); return; }
  if (b.hard_blocked) { snprintf(out, cap, "%s: off (hardware switch)", b.adapter.c_str()); return; }
  if (b.blocked || !b.powered) { snprintf(out, cap, "%s: off", b.adapter.c_str()); return; }
  if (b.connected.empty()) { snprintf(out, cap, "%s: on, nothing connected", b.adapter.c_str()); return; }
  snprintf(out, cap, "%s: on\nConnected: %s", b.adapter.c_str(), joinNames(b.connected).c_str());
}
void wadaZeroHardwareText(char* out, size_t cap) {
  const ZeroHw h = zeroHw();
  const ZeroGpsStatus g = zeroGpsStatus();
  std::string s;
  s += "GPS:  " + zeroGpsSourceText(g);
  char b[64];
  wadaZeroWifiBrief(b, sizeof b);
  s += std::string("\nWi-Fi:  ") + b;
  if (h.wifi.connected && h.wifi.dbm) s += " (" + std::to_string(h.wifi.dbm) + " dBm)";
  wadaZeroBtBrief(b, sizeof b);
  s += std::string("\nBluetooth:  ") + b;
  std::vector<std::string> usb;
  for (const ZeroUsbDevice& d : h.usb) usb.push_back(d.name);
  s += "\nUSB:  " + (usb.empty() ? std::string("nothing attached") : joinNames(usb));
  if (!h.motion.empty()) s += "\nMotion:  " + joinNames(h.motion);
  if (h.sensors.empty()) s += "\nSensors:  none found";
  else {
    std::string dev, line;
    for (const ZeroSensorReading& r : h.sensors) {
      if (r.device != dev) { line += (line.empty() ? "" : "; ") + r.device + " "; dev = r.device; }
      else line += ", ";
      line += r.text;
    }
    s += "\nSensors:  " + line;
  }
  snprintf(out, cap, "%s", s.c_str());
}
