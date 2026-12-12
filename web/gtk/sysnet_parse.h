// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// wadamesh-gtk on the Cardputer Zero (sysnet.cpp): reading what NetworkManager's nmcli and
// BlueZ's bluetoothctl print. Plain C++, no GTK, so it can be checked on its own.
#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <string>
#include <vector>

namespace wd {
namespace sysnet {

inline std::vector<std::string> splitLines(const std::string& s) {
  std::vector<std::string> out;
  size_t a = 0;
  while (a < s.size()) {
    size_t b = s.find('\n', a);
    if (b == std::string::npos) b = s.size();
    std::string l = s.substr(a, b - a);
    if (!l.empty() && l.back() == '\r') l.pop_back();
    if (!l.empty()) out.push_back(l);
    a = b + 1;
  }
  return out;
}

// nmcli -t (-e yes): fields split on ':', a ':' or '\' inside a field escaped with '\'.
inline std::vector<std::string> nmSplit(const std::string& line) {
  std::vector<std::string> out(1);
  for (size_t i = 0; i < line.size(); ++i) {
    const char c = line[i];
    if (c == '\\' && i + 1 < line.size()) out.back() += line[++i];
    else if (c == ':') out.emplace_back();
    else out.back() += c;
  }
  return out;
}
inline std::string nmUnescape(const std::string& s) {
  std::string o;
  for (size_t i = 0; i < s.size(); ++i) {
    if (s[i] == '\\' && i + 1 < s.size()) ++i;
    o += s[i];
  }
  return o;
}
inline std::string trim(const std::string& s) {
  size_t a = 0, b = s.size();
  while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) ++a;
  while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) --b;
  return s.substr(a, b - a);
}

// nmcli -t -e yes -f IN-USE,SSID,SECURITY,SIGNAL dev wifi list: one entry per name (the
// strongest access point of it), hidden ones left out; the one in use first, then by signal.
struct WifiAp {
  std::string ssid, security;
  int signal = 0;
  bool inUse = false;
  bool secured() const { return !security.empty() && security != "--"; }
};
inline std::vector<WifiAp> parseWifiList(const std::string& out) {
  std::vector<WifiAp> v;
  for (const std::string& l : splitLines(out)) {
    const std::vector<std::string> f = nmSplit(l);
    if (f.size() < 4 || f[1].empty()) continue;
    WifiAp ap;
    ap.inUse = f[0] == "*";
    ap.ssid = f[1];
    ap.security = trim(f[2]);
    ap.signal = std::max(0, std::min(100, atoi(f[3].c_str())));
    auto same = std::find_if(v.begin(), v.end(), [&](const WifiAp& o) { return o.ssid == ap.ssid; });
    if (same == v.end()) {
      v.push_back(ap);
      continue;
    }
    same->inUse |= ap.inUse;
    if (ap.signal > same->signal) {
      same->signal = ap.signal;
      if (ap.secured() || !same->secured()) same->security = ap.security;
    }
  }
  std::stable_sort(v.begin(), v.end(), [](const WifiAp& a, const WifiAp& b) {
    return a.inUse != b.inUse ? a.inUse : a.signal > b.signal;
  });
  return v;
}

// nmcli -t -e yes -f NAME,UUID,TYPE,TIMESTAMP,AUTOCONNECT,ACTIVE con show: the Wi-Fi
// profiles, the most recently used first. Their network's name comes separately.
struct WifiProfile {
  std::string name, uuid, ssid;
  long long used = 0;
  bool autoconnect = true, active = false;
};
inline std::vector<WifiProfile> parseWifiProfiles(const std::string& out) {
  std::vector<WifiProfile> v;
  for (const std::string& l : splitLines(out)) {
    const std::vector<std::string> f = nmSplit(l);
    if (f.size() < 6 || (f[2] != "802-11-wireless" && f[2] != "wifi")) continue;
    WifiProfile p;
    p.name = f[0];
    p.uuid = f[1];
    p.used = atoll(f[3].c_str());
    p.autoconnect = f[4] == "yes";
    p.active = f[5] == "yes";
    v.push_back(p);
  }
  std::stable_sort(v.begin(), v.end(), [](const WifiProfile& a, const WifiProfile& b) {
    return a.active != b.active ? a.active : a.used > b.used;
  });
  return v;
}

// nmcli -t general permissions: "org.freedesktop.NetworkManager.network-control:yes".
inline std::string nmPermission(const std::string& out, const std::string& which) {
  for (const std::string& l : splitLines(out)) {
    const std::vector<std::string> f = nmSplit(l);
    if (f.size() >= 2 && f[0] == "org.freedesktop.NetworkManager." + which) return trim(f[1]);
  }
  return "";
}

// A secret as nmcli's passwd-file takes it: backslash escapes are undone and unescaped
// spaces at either end dropped, so a backslash, a space and any control character go in as
// three-digit octal escapes.
inline std::string passwdFileEscape(const std::string& s) {
  static const char kOct[] = "01234567";
  std::string o;
  for (unsigned char c : s) {
    if (c == '\\' || c <= ' ' || c == 0x7f) {
      o += '\\';
      o += kOct[(c >> 6) & 7];
      o += kOct[(c >> 3) & 7];
      o += kOct[c & 7];
    } else {
      o += (char)c;
    }
  }
  return o;
}

// bluetoothctl's colours and readline's prompt markers out, carriage returns too.
inline std::string stripAnsi(const std::string& s) {
  std::string o;
  for (size_t i = 0; i < s.size(); ++i) {
    const char c = s[i];
    if (c == '\x1b') {
      if (i + 1 < s.size() && s[i + 1] == '[') {
        i += 2;
        while (i < s.size() && !((s[i] >= '@' && s[i] <= '~'))) ++i;
      } else {
        ++i;
      }
      continue;
    }
    if (c == '\x01' || c == '\x02' || c == '\r') continue;
    o += c;
  }
  return o;
}

inline bool isMac(const std::string& s) {
  if (s.size() != 17) return false;
  for (size_t i = 0; i < 17; ++i) {
    const char c = s[i];
    if (i % 3 == 2 ? c != ':' : !isxdigit((unsigned char)c)) return false;
  }
  return true;
}

// "Device AA:BB:CC:DD:EE:FF Name" lines (bluetoothctl devices [Paired|Connected]), anywhere
// in a line (after a "[CHG]" or a prompt). A device with no name has its address as one,
// with dashes ("AA-BB-..."): `named` false.
struct BtDevice {
  std::string mac, name;
  bool named = true;
};
inline std::vector<BtDevice> parseBtDevices(const std::string& out) {
  std::vector<BtDevice> v;
  for (const std::string& raw : splitLines(stripAnsi(out))) {
    const size_t at = raw.find("Device ");
    if (at == std::string::npos || raw.find("[DEL]") != std::string::npos) continue;
    const std::string mac = raw.substr(at + 7, 17);
    if (!isMac(mac)) continue;
    BtDevice d;
    d.mac = mac;
    d.name = raw.size() > at + 25 ? trim(raw.substr(at + 25)) : "";
    std::string dashed = mac;
    std::replace(dashed.begin(), dashed.end(), ':', '-');
    d.named = !d.name.empty() && d.name != dashed && d.name != mac;
    if (std::none_of(v.begin(), v.end(), [&](const BtDevice& o) { return o.mac == mac; })) v.push_back(d);
  }
  return v;
}

// bluetoothctl show: whether there is an adapter and it is powered, and its name.
struct BtAdapter {
  bool present = false, powered = false;
  std::string name;
};
inline BtAdapter parseBtShow(const std::string& out) {
  BtAdapter a;
  for (const std::string& raw : splitLines(stripAnsi(out))) {
    const std::string l = trim(raw);
    if (!l.compare(0, 11, "Controller ")) a.present = true;
    else if (!l.compare(0, 8, "Powered:")) a.powered = trim(l.substr(8)) == "yes";
    else if (!l.compare(0, 6, "Alias:")) a.name = trim(l.substr(6));
    else if (!l.compare(0, 5, "Name:") && a.name.empty()) a.name = trim(l.substr(5));
  }
  return a;
}

// The digits at `at` (a passkey or PIN, after "Passkey: "): false until a whole one is
// there (6 digits, or fewer ended by a non-digit).
inline bool digitsAt(const std::string& s, size_t at, std::string& digits, size_t& end) {
  while (at < s.size() && s[at] == ' ') ++at;
  size_t i = at;
  while (i < s.size() && i - at < 16 && isdigit((unsigned char)s[i])) ++i;
  if (i == at || (i == s.size() && i - at < 6)) return false;
  digits = s.substr(at, i - at);
  end = i;
  return true;
}

}  // namespace sysnet
}  // namespace wd
