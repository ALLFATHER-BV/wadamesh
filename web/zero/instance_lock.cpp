// SPDX-License-Identifier: GPL-3.0-or-later
// One WADAMESH at a time on a data folder (#980): see instance_lock.h.
#include "instance_lock.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <fstream>
#include <string>

namespace {

std::string lockPath(const char* data_dir) {
  std::string d = data_dir && data_dir[0] ? data_dir : ".";
  return d + "/instance.lock";
}

void mkdirs(const char* data_dir) {
  if (!data_dir || !data_dir[0]) return;
  std::string p = data_dir;
  for (size_t i = 1; i <= p.size(); ++i)
    if (i == p.size() || p[i] == '/') mkdir(p.substr(0, i).c_str(), 0755);
}

void sleepMs(uint32_t ms) {
  struct timespec ts{ (time_t)(ms / 1000), (long)(ms % 1000) * 1000000L };
  nanosleep(&ts, nullptr);
}

bool readHolder(const std::string& path, WadaInstanceHolder* h) {
  WadaInstanceHolder r{};
  const int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
  if (fd < 0) { if (h) *h = r; return false; }
  char buf[64] = {0};
  const ssize_t n = pread(fd, buf, sizeof buf - 1, 0);
  close(fd);
  if (n > 0) {
    buf[n] = '\0';
    char kind[16] = {0};
    long pid = 0;
    if (sscanf(buf, "%15s %ld", kind, &pid) >= 1) { memcpy(r.kind, kind, sizeof r.kind); r.pid = pid; }
  }
  if (h) *h = r;
  return r.kind[0] != '\0';
}

void writeHolder(int fd, const char* kind) {
  char buf[64];
  const int n = snprintf(buf, sizeof buf, "%s %ld\n", kind && kind[0] ? kind : "?", (long)getpid());
  if (ftruncate(fd, 0) == 0) (void)!pwrite(fd, buf, (size_t)n, 0);
}

// A lock this program held before it exec'd itself (WADA_LOCK_FD): the same open file,
// so locking it again just keeps it.
int adoptInherited(const std::string& path, const char* kind) {
  const char* e = getenv("WADA_LOCK_FD");
  if (!e || !e[0]) return -1;
  const int fd = atoi(e);
  unsetenv("WADA_LOCK_FD");
  struct stat a{}, b{};
  if (fd < 0 || fstat(fd, &a) != 0 || stat(path.c_str(), &b) != 0) return -1;
  if (a.st_dev != b.st_dev || a.st_ino != b.st_ino) return -1;
  if (flock(fd, LOCK_EX | LOCK_NB) != 0) return -1;
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  writeHolder(fd, kind);
  return fd;
}

}  // namespace

int wadaInstanceLock(const char* data_dir, const char* kind, WadaInstanceHolder* holder) {
  if (holder) *holder = WadaInstanceHolder{};
  mkdirs(data_dir);
  const std::string path = lockPath(data_dir);
  const int inherited = adoptInherited(path, kind);
  if (inherited >= 0) return inherited;
  const int fd = open(path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0664);
  if (fd < 0) {
    fprintf(stderr, "[lock] %s: %s\n", path.c_str(), strerror(errno));
    return -2;
  }
  if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
    writeHolder(fd, kind);
    return fd;
  }
  close(fd);
  // The holder writes its name right after taking the lock: give a new one a moment.
  for (int i = 0; i < 10; ++i) {
    WadaInstanceHolder h{};
    if (readHolder(path, &h) && h.pid > 0 && (kill((pid_t)h.pid, 0) == 0 || errno == EPERM)) {
      if (holder) *holder = h;
      return -1;
    }
    sleepMs(50);
  }
  readHolder(path, holder);
  return -1;
}

int wadaInstanceLockWait(const char* data_dir, const char* kind, uint32_t timeout_ms,
                         WadaInstanceHolder* holder) {
  uint32_t waited = 0;
  for (;;) {
    const int fd = wadaInstanceLock(data_dir, kind, holder);
    if (fd != -1) return fd;
    if (timeout_ms && waited >= timeout_ms) return -1;
    sleepMs(100);
    waited += 100;
  }
}

bool wadaInstanceHeld(const char* data_dir, WadaInstanceHolder* holder) {
  if (holder) *holder = WadaInstanceHolder{};
  const std::string path = lockPath(data_dir);
  const int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
  if (fd < 0) return false;
  const bool held = flock(fd, LOCK_SH | LOCK_NB) != 0;
  close(fd);
  if (held) readHolder(path, holder);
  return held;
}

void wadaInstanceLockKeepOnExec(int fd) {
  if (fd < 0) return;
  fcntl(fd, F_SETFD, 0);
  char b[16];
  snprintf(b, sizeof b, "%d", fd);
  setenv("WADA_LOCK_FD", b, 1);
}

std::vector<std::string> wadaProcArgv(long pid) {
  std::vector<std::string> a;
#if defined(__linux__)
  std::ifstream f("/proc/" + std::to_string(pid) + "/cmdline", std::ios::binary);
  for (std::string s; std::getline(f, s, '\0');) a.push_back(s);
#else
  (void)pid;
#endif
  return a;
}

std::string wadaProcProg(const std::vector<std::string>& a) {
  auto base = [](const std::string& p) {
    const size_t s = p.rfind('/');
    return s == std::string::npos ? p : p.substr(s + 1);
  };
  if (a.empty()) return {};
  const std::string b = base(a[0]);
  if (b != "sh" && b != "dash" && b != "bash") return b;
  for (size_t i = 1; i < a.size(); ++i) {
    if (a[i].empty() || a[i][0] == '-') continue;
    const std::string s = base(a[i]);
    return s.substr(0, s.find(' '));
  }
  return b;
}

std::string wadaProcProg(long pid) { return wadaProcProg(wadaProcArgv(pid)); }

long wadaProcParent(long pid) {
#if defined(__linux__)
  std::ifstream f("/proc/" + std::to_string(pid) + "/stat");
  std::string s;
  std::getline(f, s);
  const size_t r = s.rfind(')');   // after the name, which may hold anything
  char state = 0;
  long ppid = 0;
  if (r == std::string::npos || sscanf(s.c_str() + r + 1, " %c %ld", &state, &ppid) != 2) return 0;
  return ppid;
#else
  (void)pid;
  return 0;
#endif
}

std::string wadaProcDataDir(long pid) {
#if defined(__linux__)
  const std::string proc = "/proc/" + std::to_string(pid);
  std::ifstream f(proc + "/environ", std::ios::binary);
  std::string dir, xdg, home;
  bool any = false, seen_dir = false, seen_xdg = false, seen_home = false;
  auto take = [](const std::string& s, const char* key, bool& seen, std::string& out) {
    const size_t n = strlen(key);
    if (seen || s.compare(0, n, key) != 0) return;
    seen = true;   // the first one, as getenv() finds it
    out = s.substr(n);
  };
  for (std::string s; std::getline(f, s, '\0');) {
    any = true;
    take(s, "WADA_DATA_DIR=", seen_dir, dir);
    take(s, "XDG_DATA_HOME=", seen_xdg, xdg);
    take(s, "HOME=", seen_home, home);
  }
  if (!any) return {};
  if (dir.empty() && wadaProcProg(pid) == "wadamesh-desktop") dir = "wadamesh-data";
  if (dir.empty()) dir = (!xdg.empty() && xdg[0] == '/' ? xdg : home + "/.local/share") + "/wadamesh";
  return wadaRealPath(dir[0] == '/' ? dir : proc + "/cwd/" + dir);
#else
  (void)pid;
  return {};
#endif
}

bool wadaProcHoldsLock(long pid) {
  const std::string d = wadaProcDataDir(pid);
  if (d.empty()) return true;
  WadaInstanceHolder h{};
  return wadaInstanceHeld(d.c_str(), &h) && h.pid == pid;
}

std::string wadaRealPath(const std::string& p) {
  char r[PATH_MAX];
  return realpath(p.c_str(), r) ? r : p;
}

std::string wadaLinkKey(const std::string& kind, const std::string& arg) {
  if (kind == "tcp") return "tcp " + (arg.find(':') == std::string::npos ? arg + ":5000" : arg);
  if (kind == "serial") return "serial " + wadaRealPath(arg);
  return "";
}

std::string wadaLinkOf(const std::vector<std::string>& a) {
  std::string link;   // the last one named, as the programs read their options
  for (size_t i = 1; i < a.size(); ++i) {
    if ((a[i] == "--tcp" || a[i] == "--serial") && i + 1 < a.size()) {
      link = wadaLinkKey(a[i].substr(2), a[i + 1]);
      ++i;
    } else if (a[i] == "--demo") {
      link.clear();
    }
  }
  return link;
}
