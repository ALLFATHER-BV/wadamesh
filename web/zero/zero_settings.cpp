// SPDX-License-Identifier: GPL-3.0-or-later
// The Cardputer Zero's system settings: see zero_settings.h.
#include "zero_settings.h"

#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string>

namespace {

// The first backlight class device: its brightness file and maximum.
bool backlightPaths(std::string& dir, int& max) {
  DIR* d = opendir("/sys/class/backlight");
  if (!d) return false;
  bool found = false;
  for (dirent* e; (e = readdir(d));) {
    if (e->d_name[0] == '.') continue;
    dir = std::string("/sys/class/backlight/") + e->d_name;
    max = 0;
    if (FILE* f = fopen((dir + "/max_brightness").c_str(), "r")) { if (fscanf(f, "%d", &max) != 1) max = 0; fclose(f); }
    found = max > 0;
    break;
  }
  closedir(d);
  return found;
}

void writeLevel(const std::string& dir, int raw) {
  if (FILE* f = fopen((dir + "/bl_power").c_str(), "w")) { fprintf(f, "0"); fclose(f); }   // unblank
  if (FILE* f = fopen((dir + "/brightness").c_str(), "w")) { fprintf(f, "%d", raw); fclose(f); }
}

int s_applied = -1;   // the level last written by zeroBacklightFollow

}  // namespace

// The file is small, flat where these keys are, and written by one program, so a key
// search does; no JSON parser for three integers.
bool zeroLauncherSetting(const char* key, long& out) {
  const char* home = getenv("HOME");
  if (!home || !home[0]) return false;
  FILE* f = fopen((std::string(home) + "/.config/cardputerzero/config.json").c_str(), "r");
  if (!f) return false;
  std::string text;
  char buf[1024];
  for (size_t n; (n = fread(buf, 1, sizeof buf, f)) > 0;) text.append(buf, n);
  fclose(f);
  const std::string needle = std::string("\"") + key + "\"";
  const size_t at = text.find(needle);
  if (at == std::string::npos) return false;
  const char* p = text.c_str() + at + needle.size();
  while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') ++p;
  if (*p++ != ':') return false;
  char* end = nullptr;
  const long v = strtol(p, &end, 10);
  if (end == p) return false;
  out = v;
  return true;
}

int zeroSysBrightnessPct() {
  static int pct = 0;
  if (pct) return pct;
  long v = 0;
  if (zeroLauncherSetting("brightness", v) && v > 0) {
    pct = v > 100 ? 100 : (int)v;
  } else {
    // No launcher setting: the panel's level, unless dark (the launcher's screen-off),
    // which would read as a dead screen.
    std::string dir; int max = 0, raw = 0;
    if (backlightPaths(dir, max))
      if (FILE* f = fopen((dir + "/brightness").c_str(), "r")) { if (fscanf(f, "%d", &raw) != 1) raw = 0; fclose(f); }
    pct = raw > 0 ? (raw * 100 + max / 2) / max : 60;
    if (pct < 1) pct = 1;
    if (pct > 100) pct = 100;
  }
  fprintf(stderr, "[zero] system brightness %d%%\n", pct);
  return pct;
}

uint32_t zeroSysScreenOffSecs() {
  long v = 0;
  if (zeroLauncherSetting("dark_time", v)) return v > 0 ? (uint32_t)v : 0;   // the launcher's "Never" is not positive
  return 300;
}

void zeroBacklightFollow(int pct) {
  if (pct < 0 || pct > 100 || pct == s_applied) return;   // > 100: the UI hasn't set a level yet
  std::string dir; int max = 0;
  if (!backlightPaths(dir, max)) return;
  s_applied = pct;
  int raw = pct ? (pct * max + 50) / 100 : 0;
  if (pct && raw < 1) raw = 1;
  writeLevel(dir, raw);
}

void zeroSysRestoreBacklight() {
  std::string dir; int max = 0;
  if (!backlightPaths(dir, max)) return;
  const int raw = (zeroSysBrightnessPct() * max + 50) / 100;
  writeLevel(dir, raw < 1 ? 1 : raw);
  s_applied = -1;
}
