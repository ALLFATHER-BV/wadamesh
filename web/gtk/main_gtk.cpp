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
// that the launcher (APPLaunch) or a terminal started, nor beside another desktop copy;
// the boot service's copy steps aside while it runs and comes back after, as with
// wadamesh-hdmi. The instance lock (instance_lock.h) says who runs; on Linux the
// process table does too, for an LCD build that predates the lock.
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
#endif
#if defined(__GLIBC__) || defined(__APPLE__)
#include <execinfo.h>
#define WD_BACKTRACE 1
#endif

#include <fstream>
#include <memory>
#include <string>
#include <vector>

#include "BackendSelect.h"
#include "WebPlatform.h"
#include "instance_lock.h"
#include "pages.h"

const std::string& wadaHostDataDir();   // compat/src/fs_host.cpp
extern void (*g_wada_restart_hook)();    // compat/src/arduino_host.cpp: ESP.restart() calls it

namespace {

constexpr const char* kLcdDataDir = "/var/lib/wadamesh-zero";   // the Cardputer Zero's copies
constexpr const char* kPauseFile = "/run/wadamesh-zero/pause";  // wadamesh-zero-run waits while it is there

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
Gtk::Application* s_app = nullptr;

void unpause() {
  if (s_paused) unlink(kPauseFile);
  s_paused = false;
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
// starting it again until this copy is closed (no sudo: the same user runs both).
bool pauseService(const std::vector<long>& pids, std::string& why) {
  struct stat st;
  if (stat(kPauseFile, &st) != 0) {
    FILE* f = fopen(kPauseFile, "w");
    if (!f) {
      why = std::string("could not be paused (") + kPauseFile + ": " + strerror(errno) + ").";
      return false;
    }
    fclose(f);
    s_paused = true;
  }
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

#if defined(__linux__)
std::vector<std::string> argvOf(long pid) {
  std::vector<std::string> a;
  std::ifstream f("/proc/" + std::to_string(pid) + "/cmdline", std::ios::binary);
  for (std::string s; std::getline(f, s, '\0');) a.push_back(s);
  return a;
}

std::string base(const std::string& p) {
  const size_t s = p.rfind('/');
  return s == std::string::npos ? p : p.substr(s + 1);
}

// What a process runs: the program, or the script a shell runs ("sh wadamesh-launch").
std::string progOf(long pid) {
  const std::vector<std::string> a = argvOf(pid);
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

// The other WADAMESH programs that run now, from the process table.
Refusal scanPeers(std::vector<long>& service) {
  Refusal r;
  const long self = getpid();
  DIR* dp = opendir("/proc");
  if (!dp) return r;
  while (dirent* de = readdir(dp)) {
    char* end = nullptr;
    const long pid = strtol(de->d_name, &end, 10);
    if (!end || *end || pid <= 0 || pid == self) continue;
    const std::string prog = progOf(pid);
    if (prog == "wadamesh-launch") {
      r = lcdOpen();
    } else if (prog == "wadamesh-desktop" || prog == "wadamesh-gtk") {
      if (r.primary.empty()) r = desktopOpen();
    } else if (prog == "wadamesh-zero") {
      const std::string parent = progOf(parentOf(pid));
      if (parent == "wadamesh-zero-run") service.push_back(pid);
      else r = lcdOpen();   // the launcher's copy, or one started by hand
    }
  }
  closedir(dp);
  return r;
}
#else
bool alive(long pid) { return kill((pid_t)pid, 0) == 0; }
#endif

// Takes WADAMESH over for this copy, or says who has it.
Refusal claim(const std::string& dir, bool shared) {
#if defined(__linux__)
  if (shared) {
    std::vector<long> service;
    Refusal r = scanPeers(service);
    if (!r.primary.empty()) return r;
    std::string why;
    if (!service.empty() && !pauseService(service, why))
      return {"WADAMESH is running on the Cardputer's screen", "The boot service's copy " + why};
  }
#else
  (void)shared;
#endif
  WadaInstanceHolder h{};
  s_lock = wadaInstanceLock(dir.c_str(), "desktop", &h);
  if (s_lock == -1 && !strcmp(h.kind, "service") && h.pid > 0) {   // an LCD build that locks
    std::string why;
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
  addFonts();
  printf("[gtk] WADAMESH (GTK): %s%s, data in %s\n", choice.kind == "demo" ? "the demo mesh" : (choice.kind + " " + choice.arg).c_str(),
         choice.read_only ? ", read-only" : "", dataDir.c_str());

  // NON_UNIQUE: the checks in claim() keep WADAMESH to one copy, the LCD ones included.
  Glib::set_application_name("WADAMESH");
  g_set_prgname("wadamesh");
  auto app = Gtk::Application::create("io.github.ALLFATHER_BV.wadamesh", Gio::APPLICATION_NON_UNIQUE);
  s_app = app.get();
  for (int sig : {SIGINT, SIGTERM, SIGHUP}) g_unix_signal_add(sig, onSignal, GINT_TO_POINTER(sig));

  std::unique_ptr<Gtk::MessageDialog> refusal;
  std::unique_ptr<wd::MainWindow> window;
  bool begun = false;
  // A notification's click (window.cpp): its conversation.
  app->add_action_with_parameter("open-thread", Glib::VARIANT_TYPE_INT32, [&](const Glib::VariantBase& v) {
    if (!window) return;
    if (v.is_of_type(Glib::VARIANT_TYPE_INT32))
      window->openThreadFromNotification(Glib::VariantBase::cast_dynamic<Glib::Variant<gint32>>(v).get());
    else
      window->present();
  });
  app->signal_activate().connect([&] {
    if (window) {
      window->present();
      return;
    }
    if (refusal) return;
    const Refusal r = claim(dataDir, choice.kind != "demo" || dataDir == kLcdDataDir);
    if (!r.primary.empty()) {
      printf("[gtk] not opening: %s\n", r.primary.c_str());
      refusal = std::make_unique<Gtk::MessageDialog>(r.primary, false, Gtk::MESSAGE_INFO, Gtk::BUTTONS_OK);
      refusal->set_title("WADAMESH");
      refusal->set_secondary_text(r.secondary);
      refusal->signal_response().connect([&](int) { app->quit(); });
      app->add_window(*refusal);
      refusal->show();
      return;
    }
    g_wada_link_hook = onLink;
    g_wada_restart_hook = restart;
    wadaBoardBegin(choice);
    begun = true;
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
  });
  const int rc = app->run();
  if (!begun) {
    unpause();
    return rc;
  }
  // Closing the window is the device's power-off: save what it saves on that path.
  printf("[gtk] saving and exiting\n");
  if (window) {
    window->hide();
    gdk_display_flush(gdk_display_get_default());
  }
  wadaDeskPersist();
  wadaBoardFlush();
  unpause();
  fflush(stdout);
  _exit(0);   // the app's host threads may still be sleeping: do not unwind them
}
