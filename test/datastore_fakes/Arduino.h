// SPDX-License-Identifier: GPL-3.0-or-later
// Host stand-ins for what src/DataStore.cpp needs, including a flat SPIFFS-like
// filesystem that can lose power mid-write, refuse an open, or stop a read early.
// It copies arduino-esp32's rules: exists() IS an open for reading, "w" truncates at
// once, rename() refuses an existing target, and (2.0.17) a path that stat() does not find
// opens as a directory, which SPIFFS grants for any name.
#pragma once
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

struct FakeSerial {
  template <typename... A> void printf(const char*, A...) {}
  void println(const char*) {}
};
inline FakeSerial Serial;
inline uint32_t millis() { return 0; }
inline void delay(uint32_t) {}
inline void disableCore0WDT() {}
inline void enableCore0WDT() {}

struct String {
  std::string s;
  String(const char* c = "") : s(c) {}
  size_t length() const { return s.size(); }
  const char* c_str() const { return s.c_str(); }
};

struct PowerCut {};

namespace fs {
struct Disk {
  std::map<std::string, std::vector<uint8_t>> files;
  std::map<std::string, int> open_fails;     // next N opens for reading fail; -1 = all
  bool fail_as_dir = false;                  // a failed open: stat() failed, not fopen()
  std::map<std::string, size_t> read_stops;  // reads past this offset fail
  long ops_left = -1;                        // >=0: power goes after this many changes
  void change() {
    if (ops_left == 0) throw PowerCut();
    if (ops_left > 0) ops_left--;
  }
};
class File {
  struct H { Disk* d; std::string path; size_t pos = 0; bool dir = false;
             std::vector<std::string> names; };
  std::shared_ptr<H> h;
  std::vector<uint8_t>& data() const { return h->d->files[h->path]; }
public:
  File() {}
  File(Disk* d, const std::string& p, bool dir) : h(new H{d, p}) {
    h->dir = dir;
    if (dir) for (auto& f : d->files) h->names.push_back(f.first);
  }
  explicit operator bool() const { return (bool)h; }
  bool isDirectory() const { return h && h->dir; }
  String getNextFileName() {
    if (!h || h->pos >= h->names.size()) return String("");
    return String(h->names[h->pos++].c_str());
  }
  size_t size() const { return h->dir ? 0 : data().size(); }
  bool seek(size_t p) { h->pos = p; return p <= data().size(); }
  int read(uint8_t* b, size_t n) {
    if (h->dir) return 0;
    auto& v = data();
    size_t end = v.size();
    auto it = h->d->read_stops.find(h->path);
    if (it != h->d->read_stops.end() && it->second < end) end = it->second;
    if (h->pos >= end) return 0;
    if (n > end - h->pos) n = end - h->pos;
    memcpy(b, v.data() + h->pos, n);
    h->pos += n;
    return (int)n;
  }
  size_t write(const uint8_t* b, size_t n) {
    h->d->change();
    auto& v = data();
    if (v.size() < h->pos + n) v.resize(h->pos + n);
    memcpy(v.data() + h->pos, b, n);
    h->pos += n;
    return n;
  }
  void close() { h.reset(); }
};
class FS {
public:
  Disk disk;
  File open(const char* p, const char* mode = "r", bool = false) {
    const std::string path = p;
    if (mode[0] == 'r') {
      if (!disk.files.count(path)) return File(&disk, path, true);
      int& f = disk.open_fails[path];
      if (f) { if (f > 0) f--; return disk.fail_as_dir ? File(&disk, path, true) : File(); }
      return File(&disk, path, false);
    }
    disk.change();
    if (mode[0] == 'w') disk.files[path].clear();
    File out(&disk, path, false);
    if (mode[0] == 'a') out.seek(out.size());
    return out;
  }
  bool exists(const char* p) { File f = open(p, "r"); return f && !f.isDirectory(); }
  bool mkdir(const char*) { return false; }
  bool remove(const char* p) { disk.change(); return disk.files.erase(p) != 0; }
  bool rename(const char* a, const char* b) {
    disk.change();
    if (!disk.files.count(a) || disk.files.count(b)) return false;
    disk.files[b] = disk.files[a];
    disk.files.erase(a);
    return true;
  }
};
struct SPIFFSFS : FS {
  bool format() { return true; }
  size_t usedBytes() { return 0; }
  size_t totalBytes() { return 0; }
};
}  // namespace fs
using fs::File;
inline fs::SPIFFSFS SPIFFS;
inline fs::SPIFFSFS SD;
