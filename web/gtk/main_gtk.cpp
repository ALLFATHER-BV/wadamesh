// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): main(). The app itself (board.cpp's boot and loop, UITask with
// its LVGL screens kept off the display) runs on the GTK main loop, under the native
// screens of web/gtk; window.cpp pumps it.
//
//   wadamesh-gtk [--tcp HOST[:PORT] | --serial PATH] [--read-only]
//     --tcp HOST[:PORT]  a MeshCore companion node over TCP (default port 5000); the
//                        Cardputer Zero's own radio is --tcp 127.0.0.1:5000
//     --serial PATH      the same over USB
//     --read-only        never change the node's settings, contacts, channels or clock
//     neither (or --demo): the demo mesh
//   $WADA_DATA_DIR    the settings and the history (default ~/.local/share/wadamesh). The
//                     Cardputer Zero's LCD copy keeps them in /var/lib/wadamesh-zero.
//   $WADA_GTK_ZOOM    the zoom (default 1; 1.25 on a screen 1000 px or more tall)
//   $WADA_FULLSCREEN  1: start maximized
//   $WADA_FONT_DIR    the fonts (default <program>/fonts, then <program>/../share/wadamesh/fonts)
//
// One WADAMESH at a time. It does not open beside a copy on the Cardputer's own screen
// that the launcher (APPLaunch) or a terminal started. A desktop copy on the same
// settings or node comes to the front instead when it is open on this display; one open
// on another display (the HDMI screen, a remote desktop) can be closed from here, and
// saves as it goes. The boot service's copy steps aside while this one runs and comes
// back after, as with wadamesh-hdmi. The instance lock (instance_lock.h) says who runs;
// on Linux the process table does too, for the builds that predate the lock.
//
// Exit status: 0 once closed, with the history saved (also when the display goes away
// under it, as when a remote desktop stops), or 75 (EX_TEMPFAIL) when it did not open
// because another copy has WADAMESH: a launcher script then leaves the radio alone.
#include <dirent.h>
#include <errno.h>
#include <fontconfig/fontconfig.h>
#include <glib-unix.h>
#include <gtk/gtk.h>
#include <limits.h>
#include <locale.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#endif
#if defined(__GLIBC__) || defined(__APPLE__)
#include <execinfo.h>
#define WD_BACKTRACE 1
#endif

#include <algorithm>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "BackendSelect.h"
#include "WebPlatform.h"
#include "instance_lock.h"
#include "pages.h"

#ifdef GDK_WINDOWING_X11   // last: Xlib's macros (None, Bool, Status...) stay out of the headers above
#include <dlfcn.h>
#include <gdk/gdkx.h>
#endif

const std::string& wadaHostDataDir();   // compat/src/fs_host.cpp
extern void (*g_wada_restart_hook)();    // compat/src/arduino_host.cpp: ESP.restart() calls it

namespace {

constexpr const char* kLcdDataDir = "/var/lib/wadamesh-zero";   // the Cardputer Zero's copies
constexpr const char* kPauseFile = "/run/wadamesh-zero/pause";  // wadamesh-zero-run waits while it is there
constexpr int kNotOpened = 75;   // EX_TEMPFAIL: another copy has WADAMESH

const char* kUsage =
    "usage: wadamesh-gtk [--tcp HOST[:PORT] | --serial PATH | --demo] [--read-only]\n"
    "  --tcp HOST[:PORT]  a MeshCore companion node over TCP (port 5000 if not given)\n"
    "  --serial PATH      a MeshCore companion node over USB\n"
    "  --demo             the demo mesh (the default)\n"
    "  --read-only        never change the node's settings, contacts, channels or clock\n"
    "  $WADA_DATA_DIR     settings and history (default ~/.local/share/wadamesh)\n";

std::string s_exe;            // this program, for a restart
char** s_argv = nullptr;
int s_lock = -1;              // the instance lock, held until exit
volatile bool s_paused = false;   // the pause file is ours to take away again
bool s_begun = false;         // the app runs: the way out saves its history
int s_status = 0;             // the exit status when it never began (kNotOpened)
Gtk::Application* s_app = nullptr;
std::function<void()> s_raise;   // SIGUSR1: another copy on this display asks for this one

void unpause() {
  if (s_paused) unlink(kPauseFile);
  s_paused = false;
}

// The way out: what the device saves when it powers off, then the boot service's copy
// may come back. Also when the display goes away under the app, where GDK would
// _exit(1) on the spot.
[[noreturn]] void saveAndExit(int status) {
  static bool once = false;
  if (!once) {
    once = true;
    if (s_begun) {
      printf("[gtk] saving and exiting\n");
      wadaDeskPersist();
      wadaBoardFlush();
    }
    unpause();
  }
  fflush(stdout);
  fflush(stderr);
  _exit(status);   // the app's host threads may still be sleeping: do not unwind them
}

// GDK's last words on a lost display, just before its _exit(1): X11's IO error (in
// case onXIOError is not in place) and Wayland's.
bool displayLost(const std::string& m) {
  for (const char* s : {"Fatal IO error", "lost its connection to the display", "Error flushing display",
                        "Error reading events from display", "dispatching to Wayland display",
                        "Lost connection to Wayland compositor"})
    if (m.find(s) != std::string::npos) return true;
  return false;
}

// Every GLib message comes through here. GTK logs with the structured API, which
// g_log_set_handler() never sees.
GLogWriterOutput logWriter(GLogLevelFlags level, const GLogField* fields, gsize n, gpointer data) {
  std::string domain, msg;
  for (gsize i = 0; i < n; ++i) {
    std::string* to = !strcmp(fields[i].key, "GLIB_DOMAIN") ? &domain : !strcmp(fields[i].key, "MESSAGE") ? &msg : nullptr;
    if (to && fields[i].value) {
      const char* v = (const char*)fields[i].value;
      to->assign(v, fields[i].length < 0 ? strlen(v) : (size_t)fields[i].length);
    }
  }
  if (domain == "Gdk" && displayLost(msg)) {
    fprintf(stderr, "[gtk] the display went away: %s\n", msg.c_str());
    saveAndExit(s_begun ? 0 : kNotOpened);
  }
  return g_log_writer_default(level, fields, n, data);
}

#ifdef GDK_WINDOWING_X11
// A lost X server (a remote desktop that stops, say). GDK's handler only logs a debug
// line and _exit(1)s, so this one stands in for it.
int onXIOError(Display*) {
  fprintf(stderr, "[gtk] the X display went away\n");
  saveAndExit(s_begun ? 0 : kNotOpened);
}
#endif

// Once GDK has the display: its handler for a lost X server gives way to ours. Xlib's
// own setter, from the libX11 GDK loaded, so the app needs no link to it.
void watchDisplay() {
#ifdef GDK_WINDOWING_X11
  static bool done = false;
  GdkDisplay* d = gdk_display_get_default();
  if (done || !d || !GDK_IS_X11_DISPLAY(d)) return;
  done = true;
  using Handler = int (*)(Display*);
  if (auto set = reinterpret_cast<Handler (*)(Handler)>(dlsym(RTLD_DEFAULT, "XSetIOErrorHandler")))
    set(onXIOError);
#endif
}

// To the front. A window manager's focus stealing prevention lets an app's own request
// through only with a fresh time: X11's server time.
void presentNow(Gtk::Window& w) {
  w.deiconify();
  guint32 t = GDK_CURRENT_TIME;
#ifdef GDK_WINDOWING_X11
  GdkWindow* gw = gtk_widget_get_window(GTK_WIDGET(w.gobj()));
  if (gw && GDK_IS_X11_WINDOW(gw)) t = gdk_x11_get_server_time(gw);
#endif
  w.present(t);
}

gboolean onRaise(gpointer) {
  printf("[gtk] to the front, for another copy\n");
  if (s_raise) s_raise();
  return G_SOURCE_CONTINUE;
}

#if WD_BACKTRACE
// A crash prints its backtrace (binary + offset), so a report from the device can be
// resolved with addr2line against the unstripped build.
void crashHandler(int sig) {
  if (s_paused) unlink(kPauseFile);   // the LCD copy comes back
  void* frames[48];
  const int n = backtrace(frames, 48);
  fprintf(stderr, "[gtk] crash: signal %d, backtrace:\n", sig);
  backtrace_symbols_fd(frames, n, 2);
  signal(sig, SIG_DFL);
  raise(sig);
}
#endif

gboolean onSignal(gpointer sig) {
  printf("[gtk] signal %d\n", GPOINTER_TO_INT(sig));
  if (s_app) s_app->quit();
  return G_SOURCE_CONTINUE;
}

std::string exePath() {
  char buf[PATH_MAX];
#if defined(__APPLE__)
  uint32_t n = sizeof buf;
  if (_NSGetExecutablePath(buf, &n) != 0) return {};
  char real[PATH_MAX];
  return realpath(buf, real) ? real : buf;
#else
  const ssize_t n = readlink("/proc/self/exe", buf, sizeof buf - 1);
  if (n <= 0) return {};
  buf[n] = '\0';
  return buf;
#endif
}

std::string dirOf(const std::string& p) {
  const size_t s = p.rfind('/');
  return s == std::string::npos ? std::string(".") : p.substr(0, s);
}

bool isFile(const std::string& p) {
  struct stat st;
  return stat(p.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

bool endsWith(const std::string& s, const char* tail) {
  const size_t n = strlen(tail);
  return s.size() >= n && s.compare(s.size() - n, n, tail) == 0;
}

// The app's fonts (Montserrat, the lucide icons), for this process only.
void addFonts() {
  std::vector<std::string> dirs;
  if (const char* e = getenv("WADA_FONT_DIR")) dirs.push_back(e);
  const std::string exe = dirOf(s_exe);
  dirs.push_back(exe + "/fonts");
  dirs.push_back(exe + "/../share/wadamesh/fonts");
  dirs.push_back("/usr/share/wadamesh/fonts");
  for (const std::string& d : dirs) {
    if (!isFile(d + "/Montserrat-Medium.ttf")) continue;
    int n = 0;
    if (DIR* dp = opendir(d.c_str())) {
      while (dirent* de = readdir(dp)) {
        const std::string f = d + "/" + de->d_name;
        if ((endsWith(f, ".ttf") || endsWith(f, ".otf")) && FcConfigAppFontAddFile(nullptr, (const FcChar8*)f.c_str()))
          ++n;
      }
      closedir(dp);
    }
    printf("[gtk] %d fonts from %s\n", n, d.c_str());
    return;
  }
  fprintf(stderr, "[gtk] the fonts (Montserrat, lucide) are missing: set WADA_FONT_DIR\n");
}

// Why this copy may not run, for the dialog; empty when it may.
struct Refusal {
  std::string primary, secondary;
};

Refusal lcdOpen() {
  return {"WADAMESH is open on the Cardputer's screen",
          "Close it there first (hold Esc to go back to the launcher), then open WADAMESH here again. "
          "The two would share one radio link and one set of settings."};
}
Refusal desktopOpen() {
  return {"WADAMESH is already open",
          "Only one copy runs at a time: two would share one radio link and one set of settings."};
}

bool alive(long pid);

// The boot service's copy steps aside: the pause file keeps wadamesh-zero-run from
// starting it again until this copy is closed (no sudo: the same user runs both). A
// pause file already there is taken over: no other copy runs now, so it was left behind.
bool pauseService(const std::vector<long>& pids, std::string& why) {
  struct stat st;
  if (stat(kPauseFile, &st) != 0) {
    FILE* f = fopen(kPauseFile, "w");
    if (!f) {
      why = std::string("could not be paused (") + kPauseFile + ": " + strerror(errno) + ").";
      return false;
    }
    fclose(f);
  }
  s_paused = true;
  if (pids.empty()) return true;
  for (long pid : pids) {
    if (kill((pid_t)pid, SIGTERM) != 0 && errno != ESRCH) {
      why = std::string("could not be stopped (") + strerror(errno) + ").";
      unpause();
      return false;
    }
  }
  for (int i = 0; i < 100; ++i) {   // ten seconds to save and let go of the radio
    bool any = false;
    for (long pid : pids) any = any || alive(pid);
    if (!any) {
      printf("[gtk] the LCD copy stepped aside\n");
      usleep(300 * 1000);
      return true;
    }
    usleep(100 * 1000);
  }
  why = "did not stop in time.";
  unpause();
  return false;
}

// Another desktop copy of WADAMESH.
struct Peer {
  long pid = 0;
  std::string prog, display, dataDir, link;   // display: displayKey(); link: linkKey()
  bool raisable = false;   // a wadamesh-gtk that comes to the front on SIGUSR1
  long launcher = 0;       // the script that started it (wadamesh-hdmi), which tidies up after it
};

// Who has WADAMESH now.
struct Survey {
  bool lcd = false;             // a copy on the Cardputer's screen: the launcher's, or one started by hand
  bool serviceLoop = false;     // the boot service (wadamesh-zero-run), which starts its copy again
  std::vector<long> service;    // the boot service's copy
  std::vector<Peer> desktops;   // desktop copies on these settings or this node
};

using Env = std::function<std::string(const char*)>;

#if defined(__linux__)
std::string ownEnv(const char* k) {
  const char* v = getenv(k);
  return v ? v : "";
}
#endif

std::string canonical(const std::string& p) {
  char r[PATH_MAX];
  return realpath(p.c_str(), r) ? r : p;
}

// A node, to compare: "tcp HOST:PORT" or "serial PATH"; "" for the demo mesh.
std::string linkKey(const std::string& kind, const std::string& arg) {
  if (kind == "tcp") return "tcp " + (arg.find(':') == std::string::npos ? arg + ":5000" : arg);
  if (kind == "serial") return "serial " + canonical(arg);
  return "";
}

#if defined(__linux__)
std::vector<std::string> argvOf(long pid) {
  std::vector<std::string> a;
  std::ifstream f("/proc/" + std::to_string(pid) + "/cmdline", std::ios::binary);
  for (std::string s; std::getline(f, s, '\0');) a.push_back(s);
  return a;
}

std::map<std::string, std::string> envOf(long pid) {
  std::map<std::string, std::string> e;
  std::ifstream f("/proc/" + std::to_string(pid) + "/environ", std::ios::binary);
  for (std::string s; std::getline(f, s, '\0');)
    if (const size_t eq = s.find('='); eq != std::string::npos) e.emplace(s.substr(0, eq), s.substr(eq + 1));
  return e;
}

std::string base(const std::string& p) {
  const size_t s = p.rfind('/');
  return s == std::string::npos ? p : p.substr(s + 1);
}

// What a process runs: the program, or the script a shell runs ("sh wadamesh-launch").
std::string progFrom(const std::vector<std::string>& a) {
  if (a.empty()) return {};
  const std::string b = base(a[0]);
  if (b != "sh" && b != "dash" && b != "bash") return b;
  for (size_t i = 1; i < a.size(); ++i) {
    if (a[i].empty() || a[i][0] == '-') continue;
    std::string s = base(a[i]);
    return s.substr(0, s.find(' '));
  }
  return b;
}
std::string progOf(long pid) { return progFrom(argvOf(pid)); }

long parentOf(long pid) {
  std::ifstream f("/proc/" + std::to_string(pid) + "/stat");
  std::string s;
  std::getline(f, s);
  const size_t r = s.rfind(')');
  char state = 0;
  long ppid = 0;
  if (r == std::string::npos || sscanf(s.c_str() + r + 1, " %c %ld", &state, &ppid) != 2) return 0;
  return ppid;
}

bool alive(long pid) { return !argvOf(pid).empty(); }   // a zombie has no command line

// Whether a process has a handler for sig (SigCgt in /proc).
bool catches(long pid, int sig) {
  std::ifstream f("/proc/" + std::to_string(pid) + "/status");
  for (std::string l; std::getline(f, l);)
    if (l.compare(0, 7, "SigCgt:") == 0) return (strtoull(l.c_str() + 7, nullptr, 16) >> (sig - 1)) & 1;
  return false;
}

// X11 in an X session: a remote desktop (DISPLAY without WAYLAND_DISPLAY), or ssh -X.
// GDK tries Wayland first, and its default socket, wayland-0, may be another screen's
// compositor (the HDMI desktop's), out of sight from here.
bool preferX11(const Env& env) {
  if (env("DISPLAY").empty()) return false;
  return (env("WAYLAND_DISPLAY").empty() && env("WAYLAND_SOCKET").empty()) || env("XDG_SESSION_TYPE") == "x11";
}

// The display a copy with this environment is on, as "x11 :10" or "wayland
// /run/user/1000/wayland-0": the one GDK picks (with preferX11), or SDL2 for the
// SDL2 wadamesh-desktop.
std::string displayKey(const Env& env, bool sdl) {
  std::string be = env(sdl ? "SDL_VIDEODRIVER" : "GDK_BACKEND");
  be = be.substr(0, be.find(','));
  if (be != "x11" && be != "wayland") be = (sdl ? !env("DISPLAY").empty() : preferX11(env)) ? "x11" : "wayland";
  if (be == "x11") {
    std::string d = env("DISPLAY");
    const size_t c = d.rfind(':');
    if (c != std::string::npos) {
      const size_t dot = d.find('.', c);
      if (dot != std::string::npos) d.erase(dot);       // the screen
      if (d.compare(0, c, "unix") == 0) d.erase(0, c);  // unix:10 is :10
    }
    return "x11 " + d;
  }
  std::string w = env("WAYLAND_DISPLAY");
  if (w.empty()) w = "wayland-0";
  if (w[0] != '/') w = env("XDG_RUNTIME_DIR") + "/" + w;
  return "wayland " + w;
}

Peer peerOf(long pid) {
  Peer p;
  p.pid = pid;
  const std::vector<std::string> a = argvOf(pid);
  const std::map<std::string, std::string> e = envOf(pid);
  const Env env = [&e](const char* k) {
    const auto it = e.find(k);
    return it == e.end() ? std::string() : it->second;
  };
  p.prog = progFrom(a);
  const bool sdl = p.prog == "wadamesh-desktop";
  p.display = displayKey(env, sdl);
  for (size_t i = 1; i + 1 < a.size() && p.link.empty(); ++i)
    if (a[i] == "--tcp" || a[i] == "--serial") p.link = linkKey(a[i].substr(2), a[i + 1]);
  // The data folder: main()'s default here, the SDL2 app's own (relative to where it runs).
  std::string d = env("WADA_DATA_DIR");
  if (d.empty() && sdl) d = "wadamesh-data";
  if (d.empty()) {
    const std::string x = env("XDG_DATA_HOME");
    d = (!x.empty() && x[0] == '/' ? x : env("HOME") + "/.local/share") + "/wadamesh";
  }
  p.dataDir = canonical(d[0] == '/' ? d : "/proc/" + std::to_string(pid) + "/cwd/" + d);
  p.raisable = p.prog == "wadamesh-gtk" && catches(pid, SIGUSR1);
  const long parent = parentOf(pid);
  if (progOf(parent).compare(0, 9, "wadamesh-") == 0) p.launcher = parent;
  return p;
}
#else
bool alive(long pid) { return kill((pid_t)pid, 0) == 0 || errno == EPERM; }

Peer peerOf(long pid) {   // from the lock: a wadamesh-gtk on this display, on the same node as far as is known
  Peer p;
  p.pid = pid;
  p.prog = "wadamesh-gtk";
#if defined(__APPLE__)
  struct kinfo_proc kp {};
  size_t len = sizeof kp;
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, (int)pid};
  if (sysctl(mib, 4, &kp, &len, nullptr, 0) == 0 && len > 0)
    p.raisable = !strcmp(kp.kp_proc.p_comm, "wadamesh-gtk") && (kp.kp_proc.p_sigcatch & sigmask(SIGUSR1));
#endif
  return p;
}
#endif

// The display this copy opens.
std::string ownDisplay() {
#if defined(__linux__)
  return displayKey(ownEnv, false);
#else
  return {};
#endif
}

// For a message: "display :10", "Wayland display wayland-1".
std::string displayName(const std::string& key) {
  if (key.compare(0, 4, "x11 ") == 0) return "display " + key.substr(4);
  if (key.compare(0, 8, "wayland ") == 0) return "Wayland display " + key.substr(key.rfind('/') + 1);
  return "another display";
}

// Who has WADAMESH on the data folder `dir` (canonical) or the node `link`, besides this
// copy. The process table only for a shared copy (the radio, or the LCD copies' folder):
// the demo mesh in a folder of its own meets only copies that lock it.
Survey survey(const std::string& dir, bool shared, const std::string& link) {
  Survey s;
  const long self = getpid();
  auto add = [&s](Peer p) {
    for (const Peer& q : s.desktops)
      if (q.pid == p.pid) return;
    s.desktops.push_back(std::move(p));
  };
#if defined(__linux__)
  DIR* dp = shared ? opendir("/proc") : nullptr;
  while (dirent* de = dp ? readdir(dp) : nullptr) {
    char* end = nullptr;
    const long pid = strtol(de->d_name, &end, 10);
    if (!end || *end || pid <= 0 || pid == self) continue;
    const std::string prog = progOf(pid);
    if (prog == "wadamesh-launch") {
      s.lcd = true;
    } else if (prog == "wadamesh-zero-run") {
      s.serviceLoop = true;
    } else if (prog == "wadamesh-zero") {
      if (progOf(parentOf(pid)) == "wadamesh-zero-run") s.service.push_back(pid);
      else s.lcd = true;   // the launcher's copy, or one started by hand
    } else if (prog == "wadamesh-gtk" || prog == "wadamesh-desktop") {
      Peer p = peerOf(pid);
      if (p.dataDir == dir || (!link.empty() && p.link == link)) add(std::move(p));
    }
  }
  if (dp) closedir(dp);
#else
  (void)shared;
  (void)link;
#endif
  WadaInstanceHolder h{};
  if (wadaInstanceHeld(dir.c_str(), &h) && h.pid > 0 && h.pid != self) {
    if (!strcmp(h.kind, "desktop")) {
      add(peerOf(h.pid));
    } else if (!strcmp(h.kind, "service")) {
      if (std::find(s.service.begin(), s.service.end(), h.pid) == s.service.end()) s.service.push_back(h.pid);
    } else {
      s.lcd = true;   // the launcher's copy, or one started by hand
    }
  }
  return s;
}

// Takes WADAMESH for this copy once no other copy has it: the boot service's copy steps
// aside and the lock says this one runs. Or says who took it in the meantime.
Refusal claim(const std::string& dir, const Survey& s) {
  std::string why;
  if ((s.serviceLoop || !s.service.empty()) && !pauseService(s.service, why))
    return {"WADAMESH is running on the Cardputer's screen", "The boot service's copy " + why};
  WadaInstanceHolder h{};
  s_lock = wadaInstanceLock(dir.c_str(), "desktop", &h);
  if (s_lock == -1 && !strcmp(h.kind, "service") && h.pid > 0) {   // an LCD build that locks
    if (!pauseService({h.pid}, why)) return {"WADAMESH is running on the Cardputer's screen", "The boot service's copy " + why};
    s_lock = wadaInstanceLockWait(dir.c_str(), "desktop", 10000, &h);
  }
  if (s_lock == -1) {
    unpause();
    printf("[gtk] held by %s %ld\n", h.kind[0] ? h.kind : "?", h.pid);
    return !strcmp(h.kind, "desktop") ? desktopOpen() : lcdOpen();
  }
  if (s_lock == -2) fprintf(stderr, "[gtk] no instance lock in %s: running unguarded\n", dir.c_str());
  return {};
}

// ESP.restart() (a factory reset, say): come back as a fresh process, the way the
// device reboots. The lock and the pause stay held across it.
void restart() {
  fprintf(stderr, "[gtk] restart\n");
  if (s_lock >= 0) wadaInstanceLockKeepOnExec(s_lock);
  if (s_paused) setenv("WADA_GTK_PAUSED", "1", 1);
  fflush(stdout);
  fflush(stderr);
  if (!s_exe.empty()) execv(s_exe.c_str(), s_argv);
  fprintf(stderr, "[gtk] restart failed: %s\n", strerror(errno));
  unpause();
}

void onLink(int state, const char* name, const char* via, const char* key) {
  wd::g_link.up = state != 0;
  wd::g_link.node = state && name ? wd::utf8(name) : "";
  wd::g_link.via = state && via ? via : "";
  wd::g_link.key = state && key ? key : "";
  printf("[gtk] link %s%s%s\n", state ? "up: " : "connecting", wd::g_link.node.c_str(),
         state ? (" via " + wd::g_link.via).c_str() : "");
  if (wd::MainWindow* w = wd::win()) {
    w->barsChanged();
    w->poke();
  }
}

}  // namespace

int main(int argc, char** argv) {
  g_log_set_writer_func(logWriter, nullptr, nullptr);   // before anything logs
  // GTK would take the whole locale from the environment. The app reads and writes
  // numbers with strtod() and printf("%f") (settings, positions), so they stay C, and
  // so do day and month names, which sit among the app's own words.
  setlocale(LC_ALL, "");
  setlocale(LC_NUMERIC, "C");
  setlocale(LC_TIME, "C");
  gtk_disable_setlocale();
  setvbuf(stdout, nullptr, _IOLBF, 0);
  signal(SIGPIPE, SIG_IGN);
#if WD_BACKTRACE
  for (int sig : {SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE}) signal(sig, crashHandler);
#endif
  s_argv = argv;
  s_exe = exePath();
  if (const char* e = getenv("WADA_GTK_PAUSED")) {   // restarted: the pause is still ours
    s_paused = e[0] == '1';
    unsetenv("WADA_GTK_PAUSED");
  }

  WadaBackendChoice choice;   // the demo unless a node is named
  for (int i = 1; i < argc; ++i) {
    const std::string a = argv[i];
    if (a == "--tcp" && i + 1 < argc) { choice.kind = "tcp"; choice.arg = argv[++i]; }
    else if (a == "--serial" && i + 1 < argc) { choice.kind = "serial"; choice.arg = argv[++i]; }
    else if (a == "--demo") { choice.kind = "demo"; choice.arg.clear(); }
    else if (a == "--read-only") choice.read_only = true;
    else if (a == "-h" || a == "--help") { fputs(kUsage, stdout); return 0; }
    else { fprintf(stderr, "wadamesh-gtk: unknown option %s\n%s", a.c_str(), kUsage); return 2; }
  }
  const char* dd = getenv("WADA_DATA_DIR");
  if (!dd || !*dd) setenv("WADA_DATA_DIR", (Glib::get_user_data_dir() + "/wadamesh").c_str(), 1);
  const std::string dataDir = wadaHostDataDir();   // (made if need be)
#if defined(__APPLE__)
  setenv("PANGOCAIRO_BACKEND", "fc", 0);   // the app's fonts are fontconfig's
#else
  // Everything is drawn with cairo. Without this GTK's X11 backend loads Mesa (and LLVM,
  // 40+ MB) just to look for GL visuals, which the Zero can't spare.
  setenv("GDK_GL", "disable", 0);
#endif
#if defined(__linux__)
  if (!getenv("GDK_BACKEND") && preferX11(ownEnv)) gdk_set_allowed_backends("x11,*");
#endif
  addFonts();
  printf("[gtk] WADAMESH (GTK): %s%s, data in %s\n", choice.kind == "demo" ? "the demo mesh" : (choice.kind + " " + choice.arg).c_str(),
         choice.read_only ? ", read-only" : "", dataDir.c_str());
  const std::string dirKey = canonical(dataDir), link = linkKey(choice.kind, choice.arg), here = ownDisplay();
  const bool shared = !link.empty() || dirKey == canonical(kLcdDataDir);

  // NON_UNIQUE: survey() and claim() keep WADAMESH to one copy, the LCD ones included.
  Glib::set_application_name("WADAMESH");
  g_set_prgname("wadamesh");
  auto app = Gtk::Application::create("io.github.ALLFATHER_BV.wadamesh", Gio::APPLICATION_NON_UNIQUE);
  s_app = app.get();
  for (int sig : {SIGINT, SIGTERM, SIGHUP}) g_unix_signal_add(sig, onSignal, GINT_TO_POINTER(sig));
  g_unix_signal_add(SIGUSR1, onRaise, nullptr);

  std::unique_ptr<Gtk::MessageDialog> notice;   // why this copy does not open, or whether it takes over
  std::unique_ptr<wd::MainWindow> window;
  std::function<void()> decide;
  s_raise = [&] {
    if (window) presentNow(*window);
    else if (notice) presentNow(*notice);
  };
  // A notification's click (window.cpp): its conversation.
  app->add_action_with_parameter("open-thread", Glib::VARIANT_TYPE_INT32, [&](const Glib::VariantBase& v) {
    if (!window) return;
    if (v.is_of_type(Glib::VARIANT_TYPE_INT32))
      window->openThreadFromNotification(Glib::VariantBase::cast_dynamic<Glib::Variant<gint32>>(v).get());
    else
      window->present();
  });
  auto notOpened = [&] {
    s_status = kNotOpened;
    app->quit();
  };
  auto refuse = [&](const Refusal& r) {
    printf("[gtk] not opening: %s\n", r.primary.c_str());
    notice = std::make_unique<Gtk::MessageDialog>(r.primary, false, Gtk::MESSAGE_INFO, Gtk::BUTTONS_OK);
    notice->set_title("WADAMESH");
    notice->set_secondary_text(r.secondary);
    notice->signal_response().connect([&](int) { notOpened(); });
    app->add_window(*notice);
    notice->show();
  };
  auto start = [&] {
    g_wada_link_hook = onLink;
    g_wada_restart_hook = restart;
    wadaBoardBegin(choice);
    s_begun = true;
    if (choice.kind == "demo") onLink(1, wadaDeskNodeName(), "demo", "");   // no link to wait for
    wd::initZoom(gdk_screen_get_default());
    wd::refresh();
    window = std::make_unique<wd::MainWindow>();
    window->signal_delete_event().connect([&](GdkEventAny*) {
      app->quit();
      return true;
    });
    app->add_window(*window);
    if (const char* fs = getenv("WADA_FULLSCREEN"); fs && atoi(fs) > 0) window->maximize();
    window->present();
  };
  // Another desktop copy has WADAMESH: close it (it saves first) and open here, or not.
  auto takeOver = [&](const std::vector<Peer>& peers) {
    const Peer& p = peers.front();
    const bool same = p.display == here;
    printf("[gtk] open in pid %ld (%s on %s)\n", p.pid, p.prog.c_str(), p.display.empty() ? "this display" : p.display.c_str());
    notice = std::make_unique<Gtk::MessageDialog>(same ? "WADAMESH is already open" : "WADAMESH is open on another desktop",
                                                  false, Gtk::MESSAGE_QUESTION, Gtk::BUTTONS_NONE);
    notice->set_title("WADAMESH");
    notice->set_secondary_text(
        (same ? std::string("It's open in another window here.") : "It's open on " + displayName(p.display) + ".") +
        " Close it there and open WADAMESH here instead? It saves before it closes.\n\n"
        "Only one copy runs at a time: two would share one radio link and one set of settings.");
    notice->add_button("_Cancel", Gtk::RESPONSE_CANCEL);
    notice->add_button("_Open Here", Gtk::RESPONSE_ACCEPT);
    notice->set_default_response(Gtk::RESPONSE_ACCEPT);
    notice->signal_response().connect([&, peers](int response) {
      if (response != Gtk::RESPONSE_ACCEPT) {
        notOpened();
        return;
      }
      for (const Peer& q : peers) {
        if (kill((pid_t)q.pid, SIGTERM) == 0 || errno == ESRCH) continue;
        const std::string why = strerror(errno);
        Glib::signal_idle().connect_once([&, why] {   // not from inside the dialog's own signal
          notice.reset();
          refuse({"WADAMESH can't be closed from here", "It is open as another user (" + why + "). Close it there first."});
        });
        return;
      }
      printf("[gtk] closing it there\n");
      notice->set_secondary_text("Closing it there…");
      notice->set_response_sensitive(Gtk::RESPONSE_ACCEPT, false);
      notice->set_response_sensitive(Gtk::RESPONSE_CANCEL, false);
      const gint64 since = g_get_monotonic_time();
      Glib::signal_timeout().connect([&, peers, since] {
        const gint64 ms = (g_get_monotonic_time() - since) / 1000;
        bool open = false, tidying = false;   // tidying: its launcher script, after it
        for (const Peer& q : peers) {
          open = open || alive(q.pid);
          tidying = tidying || (q.launcher > 0 && alive(q.launcher));
        }
        if ((open && ms < 15000) || (!open && tidying && ms < 20000)) return true;
        notice.reset();
        if (open) refuse({"WADAMESH did not close there", "It may still be busy. Try again in a moment."});
        else decide();
        return false;
      }, 100);
    });
    app->add_window(*notice);
    notice->show();
  };
  // Who has WADAMESH, and so what this copy does: open, bring the open one to the front,
  // offer to take over from it, or say why not.
  decide = [&] {
    const Survey s = survey(dirKey, shared, link);
    if (s.lcd) {
      refuse(lcdOpen());
      return;
    }
    for (const Peer& p : s.desktops) {
#if defined(__linux__)
      const bool sameNode = p.link == link;
#else
      const bool sameNode = true;   // not known: the lock only says a desktop copy has the folder
#endif
      if (p.raisable && p.display == here && sameNode && kill((pid_t)p.pid, SIGUSR1) == 0) {
        printf("[gtk] already open here (pid %ld): brought to the front\n", p.pid);
        notOpened();
        return;
      }
    }
    if (!s.desktops.empty()) {
      takeOver(s.desktops);
      return;
    }
    const Refusal r = claim(dirKey, s);
    if (!r.primary.empty()) refuse(r);
    else start();
  };
  app->signal_activate().connect([&] {
    watchDisplay();
    if (window) presentNow(*window);
    else if (notice) presentNow(*notice);
    else decide();
  });
  const int rc = app->run();
  if (!s_begun) {
    unpause();
    return s_status ? s_status : rc;
  }
  // Closing the window is the device's power-off: save what it saves on that path.
  if (window) {
    window->hide();
    gdk_display_flush(gdk_display_get_default());
  }
  saveAndExit(0);
}
