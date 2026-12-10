// SPDX-License-Identifier: GPL-3.0-or-later
#include "zero_update.h"

#include <ctype.h>
#include <stdio.h>
#include <string.h>

#include <string>

#include "wada_http.h"

namespace {

// dpkg's verrevcmp: non-digits by character ('~' before everything, even the end;
// letters before the rest), digit runs by value.
int order(int c) {
  if (isdigit(c)) return 0;
  if (isalpha(c)) return c;
  if (c == '~') return -1;
  if (c) return c + 256;
  return 0;
}

int verrevcmp(const char* a, const char* b) {
  while (*a || *b) {
    int first_diff = 0;
    while ((*a && !isdigit((unsigned char)*a)) || (*b && !isdigit((unsigned char)*b))) {
      const int ac = order((unsigned char)*a), bc = order((unsigned char)*b);
      if (ac != bc) return ac - bc;
      a++;
      b++;
    }
    while (*a == '0') a++;
    while (*b == '0') b++;
    while (isdigit((unsigned char)*a) && isdigit((unsigned char)*b)) {
      if (!first_diff) first_diff = *a - *b;
      a++;
      b++;
    }
    if (isdigit((unsigned char)*a)) return 1;
    if (isdigit((unsigned char)*b)) return -1;
    if (first_diff) return first_diff;
  }
  return 0;
}

struct DebVersion {
  long epoch = 0;
  std::string upstream, revision;
};

DebVersion parse(const char* v) {
  DebVersion d;
  std::string s = v ? v : "";
  const size_t colon = s.find(':');
  if (colon != std::string::npos) {
    d.epoch = strtol(s.substr(0, colon).c_str(), nullptr, 10);
    s.erase(0, colon + 1);
  }
  const size_t dash = s.rfind('-');
  if (dash != std::string::npos) {
    d.revision = s.substr(dash + 1);
    s.erase(dash);
  }
  d.upstream = s;
  return d;
}

std::string trim(const char* p, const char* e) {
  while (p < e && (*p == ' ' || *p == '\t')) p++;
  while (e > p && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r')) e--;
  return std::string(p, e);
}

}  // namespace

int zeroDebVersionCompare(const char* a, const char* b) {
  const DebVersion x = parse(a), y = parse(b);
  if (x.epoch != y.epoch) return x.epoch < y.epoch ? -1 : 1;
  const int u = verrevcmp(x.upstream.c_str(), y.upstream.c_str());
  if (u) return u;
  return verrevcmp(x.revision.c_str(), y.revision.c_str());
}

bool zeroPackagesLatest(const char* text, size_t len, const char* pkg, char* out, size_t cap) {
  std::string best, name, ver, arch;
  auto stanzaEnd = [&] {
    if (name == pkg && !ver.empty() && (arch.empty() || arch == "arm64" || arch == "all") &&
        (best.empty() || zeroDebVersionCompare(ver.c_str(), best.c_str()) > 0))
      best = ver;
    name.clear();
    ver.clear();
    arch.clear();
  };
  const char* p = text;
  const char* end = text + len;
  while (p < end) {
    const char* nl = static_cast<const char*>(memchr(p, '\n', (size_t)(end - p)));
    const char* e = nl ? nl : end;
    const std::string line = trim(p, e);
    if (line.empty()) {
      stanzaEnd();
    } else if (*p != ' ' && *p != '\t') {   // a field (continuation lines start with a blank)
      const size_t c = line.find(':');
      if (c != std::string::npos) {
        const std::string key = line.substr(0, c);
        const std::string val = trim(line.c_str() + c + 1, line.c_str() + line.size());
        if (strcasecmp(key.c_str(), "Package") == 0) name = val;
        else if (strcasecmp(key.c_str(), "Version") == 0) ver = val;
        else if (strcasecmp(key.c_str(), "Architecture") == 0) arch = val;
      }
    }
    p = nl ? nl + 1 : end;
  }
  stanzaEnd();
  if (best.empty() || !out || !cap) return !best.empty();
  snprintf(out, cap, "%s", best.c_str());
  return true;
}

bool zeroInstalledVersion(const char* pkg, char* out, size_t cap) {
  if (!out || !cap) return false;
  out[0] = '\0';
  const std::string cmd = std::string("dpkg-query -W -f='${db:Status-Abbrev}|${Version}' ") + pkg + " 2>/dev/null";
  FILE* p = popen(cmd.c_str(), "r");
  if (!p) return false;
  char buf[160] = "";
  const size_t n = fread(buf, 1, sizeof buf - 1, p);
  pclose(p);
  buf[n] = '\0';
  const char* bar = strchr(buf, '|');
  if (strncmp(buf, "ii", 2) != 0 || !bar || !bar[1]) return false;   // not installed (or only its config left)
  snprintf(out, cap, "%s", trim(bar + 1, buf + strlen(buf)).c_str());
  char* nl = strchr(out, '\n');
  if (nl) *nl = '\0';
  return out[0] != '\0';
}

int zeroStoreLatest(const char* pkg, char* out, size_t cap) {
  WadaHttpReply r;
  const int code = wadaHttpRequest("GET", ZERO_STORE_PACKAGES_URL, {}, nullptr, 0, 15000, r, 3);
  if (code != 200 || r.body.empty()) return -1;
  return zeroPackagesLatest((const char*)r.body.data(), r.body.size(), pkg, out, cap) ? 1 : 0;
}
