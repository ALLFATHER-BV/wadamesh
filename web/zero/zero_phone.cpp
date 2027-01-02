// SPDX-License-Identifier: GPL-3.0-or-later
// The Cardputer Zero's phone app link (see zero_phone.h).
#include "zero_phone.h"
#include <Arduino.h>
#include "WebMesh.h"
#include "i18n.h"
#include "wada_host.h"
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include <atomic>
#include <mutex>
#include <thread>

extern MyMesh& the_mesh;
void wadaShowAlert(const char* text);   // platform/board.cpp

namespace {
std::atomic<bool> s_busy{false};
std::atomic<uint32_t> s_gen{1};
bool s_on = false;       // the UI thread's
bool s_target = false;   // what the running switch is for
int s_port = 0;          // 0: not read yet
std::mutex s_mu;         // guards the worker's result below
bool s_done = false, s_ok = false, s_gate_open = false;
std::string s_err;

// Next to this program (a copy run from its build or install folder), else the package's.
const std::string& radioPath() {
  static std::string path = [] {
    std::string cands[3];
    char exe[512];
    const ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (n > 0) {
      exe[n] = 0;
      if (char* slash = strrchr(exe, '/')) {
        *slash = 0;
        cands[0] = std::string(exe) + "/wadamesh-radio";
      }
    }
    cands[1] = "/usr/bin/wadamesh-radio";
    cands[2] = "/usr/local/bin/wadamesh-radio";
    for (const std::string& c : cands)
      if (!c.empty() && access(c.c_str(), X_OK) == 0) return c;
    return std::string();
  }();
  return path;
}

// `wadamesh-radio phone <arg>`: true on success; `out` is what it printed.
bool radio(const char* arg, std::string& out) {
  out.clear();
  const std::string cmd = "'" + radioPath() + "' phone " + arg + " 2>&1";
  FILE* p = popen(cmd.c_str(), "r");
  if (!p) return false;
  char b[256];
  while (fgets(b, sizeof b, p)) out += b;
  const int st = pclose(p);
  while (!out.empty() && (out.back() == '\n' || out.back() == ' ')) out.pop_back();
  return st != -1 && WIFEXITED(st) && WEXITSTATUS(st) == 0;
}

std::string portFile() { return wadaHostDataDir() + "/phone-link-port"; }

void work(bool on, int port) {
  std::string out, status;
  const bool ok = radio(on ? ("on " + std::to_string(port)).c_str() : "off", out);
  // Back on WADAMESH's port when switching on failed half-way (it may have moved).
  if (!ok && on) radio("off", status);
  // After a failure, whether the port is open after all decides what WADAMESH does.
  const bool open = ok ? on : radio("status", status) && status.find(": on") != std::string::npos;
  std::lock_guard<std::mutex> l(s_mu);
  s_ok = ok;
  s_gate_open = open;
  s_err = ok ? "" : out.empty() ? "wadamesh-radio failed" : out;
  s_done = true;
}
}  // namespace

bool wadaZeroPhoneLinkAvailable() {
#if defined(__linux__)
  return !radioPath().empty() && !strcmp(the_mesh.backendName(), "companion-tcp");
#else
  return false;
#endif
}

bool wadaZeroPhoneLinkOn() { return s_busy ? s_target : s_on; }
bool wadaZeroPhoneLinkBusy() { return s_busy; }
uint32_t wadaZeroPhoneLinkGen() { return s_gen; }

int wadaZeroPhoneLinkPort() {
  if (!s_port) {
    s_port = kPhoneLinkPortDefault;
    if (FILE* f = fopen(portFile().c_str(), "r")) {
      char b[16] = "";
      if (fgets(b, sizeof b, f)) {
        const int v = atoi(b);
        if (v >= kPhoneLinkPortMin && v <= kPhoneLinkPortMax) s_port = v;
      }
      fclose(f);
    }
  }
  return s_port;
}

bool wadaZeroPhoneLinkSetPort(int port, std::string& err) {
  err.clear();
  if (port < kPhoneLinkPortMin || port > kPhoneLinkPortMax) {
    err = TR("The port must be 1024 to 65535");
    return false;
  }
  if (port == wadaZeroPhoneLinkPort()) return true;
  if (s_busy || s_on) {
    err = TR("Switch the phone app link off to change its port");
    return false;
  }
  if (FILE* f = fopen(portFile().c_str(), "w")) {
    fprintf(f, "%d\n", port);
    fclose(f);
  }
  s_port = port;
  ++s_gen;
  return true;
}

bool wadaZeroPhoneLinkSet(bool on, std::string& err) {
  err.clear();
  if (s_busy) {
    err = TR("Still switching, try again in a moment");
    return false;
  }
  if (radioPath().empty()) {
    err = "wadamesh-radio: not found";
    return false;
  }
  if (on == s_on) return true;
  s_target = on;
  s_busy = true;
  ++s_gen;
  std::thread(work, on, wadaZeroPhoneLinkPort()).detach();
  return true;
}

void wadaZeroPhoneLinkPoll() {
  if (!s_busy) return;
  bool ok, open;
  std::string err;
  {
    std::lock_guard<std::mutex> l(s_mu);
    if (!s_done) return;
    s_done = false;
    ok = s_ok;
    open = s_gate_open;
    err = s_err;
  }
  // Parked while the port is open: the phone app may own the companion then.
  if (open != s_on) the_mesh.setLinkParked(open, TR("Phone app has the radio"));
  s_on = open;
  s_busy = false;
  ++s_gen;
  if (!ok) {
    const std::string text = std::string(s_target ? TR("Couldn't turn the phone app link on")
                                                  : TR("Couldn't turn the phone app link off")) + "\n" + err;
    wadaShowAlert(text.c_str());
  }
}

std::string wadaZeroPhoneLinkAddress() {
  std::string out;
  ifaddrs* ifs = nullptr;
  if (getifaddrs(&ifs) != 0) return out;
  for (ifaddrs* i = ifs; i; i = i->ifa_next) {
    if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
    if ((i->ifa_flags & IFF_LOOPBACK) || !(i->ifa_flags & IFF_UP)) continue;
    char a[INET_ADDRSTRLEN] = "";
    inet_ntop(AF_INET, &((sockaddr_in*)i->ifa_addr)->sin_addr, a, sizeof a);
    if (!a[0]) continue;
    if (!out.empty()) out += ", ";
    out += a;
  }
  freeifaddrs(ifs);
  return out;
}
