// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk on the Cardputer Zero (WADA_GTK_ZERO): Settings > Wi-Fi and Bluetooth,
// as the LVGL Wi-Fi page and the device's Bluetooth page have them, over what Linux runs:
// NetworkManager (nmcli) and BlueZ (bluetoothctl). The live state comes from zero_hw's
// snapshot, as on wadamesh-zero; the lists and every change from the tools, run on worker
// threads (argv, never a shell: names and passwords are anyone's) with the results posted
// back to the main loop.
#include "pages.h"

#if defined(WADA_GTK_ZERO)

#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>

#include "i18n.h"
#include "sysnet_parse.h"
#include "ui_icons.h"
#include "zero_hw.h"

extern char** environ;

namespace wd {
namespace {
using namespace sysnet;

gint64 nowMs() { return g_get_monotonic_time() / 1000; }

std::string subst(const std::string& f, const std::string& v) {
  const size_t at = f.find("%s");
  return at == std::string::npos ? f : f.substr(0, at) + v + f.substr(at + 2);
}

// ---- Running the tools ------------------------------------------------------------------
// The environment the tools get: ours, with their messages in the C locale (what is parsed).
std::vector<std::string> s_env;
std::vector<char*> s_envp;
std::string s_secretDir;   // where a password goes for nmcli to read: the user's runtime directory
void initEnv() {   // on the main thread, before the first worker runs
  if (!s_envp.empty()) return;
  const char* rt = getenv("XDG_RUNTIME_DIR");
  s_secretDir = rt && *rt && g_file_test(rt, G_FILE_TEST_IS_DIR) ? rt : g_get_tmp_dir();
  for (char** e = environ; e && *e; ++e) {
    const std::string v = *e;
    if (!v.compare(0, 7, "LC_ALL=") || !v.compare(0, 5, "LANG=") || !v.compare(0, 9, "LANGUAGE=") ||
        !v.compare(0, 12, "LC_MESSAGES="))
      continue;
    s_env.push_back(v);
  }
  s_env.push_back("LC_ALL=C.UTF-8");
  for (std::string& v : s_env) s_envp.push_back(&v[0]);
  s_envp.push_back(nullptr);
}

class Proc {
public:
  ~Proc() { finish(0); }
  // stdin a pipe (send()) or /dev/null; stderr with stdout or apart.
  bool start(const std::vector<std::string>& argv, bool input, bool merge) {
    int o[2] = {-1, -1}, e[2] = {-1, -1}, i[2] = {-1, -1};
    if (pipe2(o, O_CLOEXEC) || (!merge && pipe2(e, O_CLOEXEC)) || (input && pipe2(i, O_CLOEXEC))) {
      for (int fd : {o[0], o[1], e[0], e[1], i[0], i[1]})
        if (fd >= 0) close(fd);
      return false;
    }
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    if (input) posix_spawn_file_actions_adddup2(&fa, i[0], 0);
    else posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, o[1], 1);
    posix_spawn_file_actions_adddup2(&fa, merge ? o[1] : e[1], 2);
    posix_spawnattr_t at;
    posix_spawnattr_init(&at);
    sigset_t none, def;
    sigemptyset(&none);
    sigemptyset(&def);
    sigaddset(&def, SIGPIPE);   // main_gtk ignores it; the tools should not
    posix_spawnattr_setsigmask(&at, &none);
    posix_spawnattr_setsigdefault(&at, &def);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    std::vector<char*> av;
    for (const std::string& a : argv) av.push_back(const_cast<char*>(a.c_str()));
    av.push_back(nullptr);
    const int rc = posix_spawnp(&pid_, av[0], &fa, &at, av.data(), s_envp.data());
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    for (int fd : {o[1], e[1], i[0]})
      if (fd >= 0) close(fd);
    out_ = o[0];
    err_ = e[0];
    in_ = i[1];
    if (rc != 0) {
      pid_ = -1;
      closeAll();
      return false;
    }
    return true;
  }
  // Waits up to ms for output; false once both streams have ended.
  bool pump(int ms, std::string& out, std::string& err) {
    pollfd fds[2];
    int n = 0;
    if (out_ >= 0) fds[n++] = {out_, POLLIN, 0};
    if (err_ >= 0) fds[n++] = {err_, POLLIN, 0};
    if (n == 0) return false;
    if (poll(fds, (nfds_t)n, ms) <= 0) return true;
    for (int k = 0; k < n; ++k) {
      if (!fds[k].revents) continue;
      char buf[4096];
      const ssize_t r = read(fds[k].fd, buf, sizeof buf);
      const bool isOut = fds[k].fd == out_;
      if (r > 0) {
        (isOut ? out : err).append(buf, (size_t)r);
      } else if (r == 0 || errno != EINTR) {
        close(fds[k].fd);
        (isOut ? out_ : err_) = -1;
      }
    }
    return out_ >= 0 || err_ >= 0;
  }
  void send(const std::string& line) {
    if (in_ < 0) return;
    const std::string l = line + "\n";
    if (write(in_, l.data(), l.size()) < 0) {
      close(in_);
      in_ = -1;
    }
  }
  // Ends it: its input closed, grace ms to exit, then TERM and KILL. Its exit code, or -1.
  int finish(int graceMs) {
    if (in_ >= 0) close(in_);
    in_ = -1;
    if (pid_ < 0) {
      closeAll();
      return -1;
    }
    int st = 0;
    pid_t w = 0;
    const gint64 end = nowMs() + graceMs;
    while ((w = waitpid(pid_, &st, WNOHANG)) == 0 && nowMs() < end) g_usleep(20000);
    if (w == 0) {
      kill(pid_, SIGTERM);
      const gint64 end2 = nowMs() + 500;
      while ((w = waitpid(pid_, &st, WNOHANG)) == 0 && nowMs() < end2) g_usleep(20000);
      if (w == 0) {
        kill(pid_, SIGKILL);
        w = waitpid(pid_, &st, 0);
      }
    }
    pid_ = -1;
    closeAll();
    return w > 0 && WIFEXITED(st) ? WEXITSTATUS(st) : -1;
  }

private:
  pid_t pid_ = -1;
  int in_ = -1, out_ = -1, err_ = -1;
  void closeAll() {
    for (int* fd : {&in_, &out_, &err_})
      if (*fd >= 0) {
        close(*fd);
        *fd = -1;
      }
  }
};

struct Run {
  bool found = true, timedOut = false;
  int code = -1;
  std::string out, err;
  bool ok() const { return found && !timedOut && code == 0; }
};
Run run(const std::vector<std::string>& argv, int timeoutMs) {
  Run r;
  Proc p;
  if (!p.start(argv, false, false)) {
    r.found = false;
    return r;
  }
  const gint64 end = nowMs() + timeoutMs;
  while (p.pump(200, r.out, r.err))
    if (nowMs() > end) {
      r.timedOut = true;
      break;
    }
  r.code = p.finish(r.timedOut ? 0 : 3000);
  return r;
}
// rfkill lives in /usr/sbin, which a desktop user's PATH may not have.
Run rfkillUnblock(const char* what) {
  Run r = run({"rfkill", "unblock", what}, 5000);
  if (!r.found) r = run({"/usr/sbin/rfkill", "unblock", what}, 5000);
  return r;
}

// What went wrong, for a toast: the tool's own words.
std::string errText(const Run& r, const char* prog) {
  if (!r.found) return std::string(prog) + ": " + tr("not found");
  if (r.timedOut) return std::string(prog) + ": " + tr("timed out");
  std::string t = trim(stripAnsi(r.err.empty() ? r.out : r.err));
  if (t.empty()) t = std::string(prog) + ": " + tr("Error");
  if (t.size() > 300) t = t.substr(0, 300) + "…";
  return t;
}

// ---- Workers and the main loop ---------------------------------------------------------
// One per radio: its jobs run in order, off the main loop. The thread lives as long as
// the app does.
class Worker {
public:
  void post(std::function<void()> job) {
    std::lock_guard<std::mutex> l(m_);
    if (!started_) {
      started_ = true;
      std::thread([this] { loop(); }).detach();
    }
    ++pending_;
    q_.push_back(std::move(job));
    cv_.notify_one();
  }
  bool busy() const { return pending_ > 0; }

private:
  std::mutex m_;
  std::condition_variable cv_;
  std::deque<std::function<void()>> q_;
  std::atomic<int> pending_{0};
  bool started_ = false;
  void loop() {
    for (;;) {
      std::function<void()> job;
      {
        std::unique_lock<std::mutex> l(m_);
        cv_.wait(l, [this] { return !q_.empty(); });
        job = std::move(q_.front());
        q_.pop_front();
      }
      job();
      --pending_;
    }
  }
};
Worker& wifiWorker() {
  static Worker* w = new Worker();
  return *w;
}
Worker& btWorker() {
  static Worker* w = new Worker();
  return *w;
}

void toMain(std::function<void()> fn) {
  g_idle_add_full(
      G_PRIORITY_DEFAULT_IDLE,
      [](gpointer d) -> gboolean {
        (*static_cast<std::function<void()>*>(d))();
        return G_SOURCE_REMOVE;
      },
      new std::function<void()>(std::move(fn)), [](gpointer d) { delete static_cast<std::function<void()>*>(d); });
}

// ---- Shared widgets --------------------------------------------------------------------
// A signal level as four bars (the LVGL list's wifi glyph with its strength); -1: out of range.
class Bars : public Gtk::DrawingArea {
public:
  explicit Bars(int signal) : sig_(signal) {
    set_size_request(S.sc(18), S.sc(16));
    set_valign(Gtk::ALIGN_CENTER);
  }

protected:
  bool on_draw(const Cr& cr) override {
    const int lvl = sig_ < 0 ? 0 : sig_ >= 75 ? 4 : sig_ >= 50 ? 3 : sig_ >= 25 ? 2 : 1;
    const double w = get_allocated_width(), h = get_allocated_height();
    const double bw = w / 5.5, gap = bw / 2;
    for (int i = 0; i < 4; ++i) {
      const double bh = h * (i + 1) / 4.0;
      rrect(cr, i * (bw + gap), h - bh, bw, bh, std::min(bw / 2, 1.5));
      color(cr, i < lvl ? T.glow : T.text, i < lvl ? 1.0 : 0.22);
      cr->fill();
    }
    return true;
  }

private:
  int sig_;
};

// A network's or a device's row: what leads it, its name, its state, a lock, a chevron.
Gtk::Button* itemRow(Gtk::Box& card, Gtk::Widget* lead, const std::string& name, const std::string& value,
                     const char* valueCls, bool lock, bool chevron) {
  auto* b = Gtk::manage(new Gtk::Button());
  addClass(*b, "act");
  b->set_size_request(-1, S.sc(38));
  auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(9)));
  if (lead) h->pack_start(*lead, false, false);
  auto* n = label(name, "f14");
  n->set_ellipsize(Pango::ELLIPSIZE_END);
  h->pack_start(*n, true, true);
  if (!value.empty()) h->pack_start(*label(value, valueCls ? valueCls : "sub"), false, false);
  if (lock) h->pack_start(*iconLabel(UI_ICON_LOCK, "ter"), false, false);
  if (chevron) h->pack_start(*iconLabel(UI_ICON_CHEVRON_RIGHT, "ter"), false, false);
  b->add(*h);
  card.pack_start(*b, false, false);
  return b;
}

Gtk::Dialog* sheet(const std::string& title) {
  auto* d = new Gtk::Dialog(title, *win(), true);
  d->set_default_size(S.z(380), -1);
  auto* ca = d->get_content_area();
  ca->set_spacing(S.sc(10));
  ca->set_border_width(S.sc(12));
  return d;
}
void closeOnResponse(Gtk::Dialog* d) {
  d->signal_response().connect([d](int) {
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
}
Gtk::Entry* field(Gtk::Box& box, const char* title, bool secret) {
  box.pack_start(*label(tr(title), "sub"), false, false);
  auto* e = Gtk::manage(new Gtk::Entry());
  if (secret) {
    e->set_visibility(false);
    e->set_input_purpose(Gtk::INPUT_PURPOSE_PASSWORD);
  }
  e->set_activates_default(true);
  box.pack_start(*e, false, false);
  return e;
}
void showToggle(Gtk::Box& box, Gtk::Entry& pw) {
  auto* show = Gtk::manage(new Gtk::CheckButton(tr("Show password")));
  show->signal_toggled().connect([show, &pw] { pw.set_visibility(show->get_active()); });
  box.pack_start(*show, false, false);
}

// A panel's switch and its status line (the top card), and the rebuilt rest below it.
class Panel : public Gtk::Box {
public:
  Panel() : Gtk::Box(Gtk::ORIENTATION_VERTICAL) {}
  ~Panel() override {
    *alive_ = false;
    poll_.disconnect();
  }

protected:
  std::shared_ptr<bool> alive_ = std::make_shared<bool>(true);
  sigc::connection poll_;
  Gtk::Switch* sw_ = nullptr;
  Gtk::Label* status_ = nullptr;
  Gtk::Box* lists_ = nullptr;
  bool syncing_ = false;
  int busy_ = 0;
  gint64 holdUntil_ = 0;   // the switch is left as the user set it until then

  void setSwitch(bool on, bool usable) {
    if (busy_ || nowMs() < holdUntil_) return;
    syncing_ = true;
    if (sw_->get_active() != on) sw_->set_active(on);
    syncing_ = false;
    sw_->set_sensitive(usable);
  }
  void clearLists() {
    if (auto* sw = dynamic_cast<Gtk::ScrolledWindow*>(get_ancestor(GTK_TYPE_SCROLLED_WINDOW))) keepScroll(*sw);
    for (Gtk::Widget* w : lists_->get_children()) {
      lists_->remove(*w);
      delete w;
    }
  }
};

// ---- Wi-Fi -------------------------------------------------------------------------------
// Joining a secured network without its password on a command line (where any user could
// read it): a profile with no secret, then `nmcli con up ... passwd-file`, the password in a
// file only we can read, gone once nmcli has it. A profile that did not connect is removed,
// as `nmcli dev wifi connect` removes its own.
// A WEP key as hex (10 or 26 digits) or ASCII (5 or 13 characters), else a passphrase.
bool wepIsKey(const std::string& k) {
  if (k.size() == 5 || k.size() == 13) return true;
  return (k.size() == 10 || k.size() == 26) &&
         std::all_of(k.begin(), k.end(), [](char c) { return isxdigit((unsigned char)c); });
}
// The file nmcli's passwd-file reads: "setting.property:secret", the secret backslash-escaped
// (nmcli strips unescaped spaces at its ends). Created 0600; its path, or "" (errno set).
std::string writeSecret(const char* prop, const std::string& secret) {
  std::string path = s_secretDir + "/wadamesh-wifi-XXXXXX";
  const int fd = mkstemp(&path[0]);
  if (fd < 0) return "";
  const std::string line = std::string(prop) + ":" + passwdFileEscape(secret) + "\n";
  const bool ok = write(fd, line.data(), line.size()) == (ssize_t)line.size();
  const int saved = errno;
  close(fd);
  if (!ok) {
    unlink(path.c_str());
    errno = saved ? saved : EIO;
    return "";
  }
  return path;
}
Run failed(const std::string& why) {
  Run r;
  r.code = 1;
  r.err = why;
  return r;
}
Run joinSecured(const std::string& ssid, const std::string& pw, bool hidden, const std::string& security) {
  if (security.find("802.1X") != std::string::npos)
    return failed(tr("This network needs a user name (802.1X): set it up in the system's network settings."));
  // The key management from the scan's SECURITY: WPA3 alone is SAE, WEP its own; a hidden
  // network isn't in the scan, so WPA-PSK, as most are.
  const bool wpa12 = security.find("WPA1") != std::string::npos || security.find("WPA2") != std::string::npos;
  const bool wep = security.find("WEP") != std::string::npos;
  const char* km = wep ? "none" : (!wpa12 && security.find("WPA3") != std::string::npos) ? "sae" : "wpa-psk";
  char* id = g_uuid_string_random();
  const std::string uuid = id;
  g_free(id);
  std::vector<std::string> add = {"nmcli", "con", "add", "type", "wifi", "con-name", ssid, "ssid", ssid,
                                  "connection.uuid", uuid, "wifi-sec.key-mgmt", km};
  if (hidden) add.insert(add.end(), {"802-11-wireless.hidden", "yes"});
  if (wep) add.insert(add.end(), {"wifi-sec.wep-key-type", wepIsKey(pw) ? "1" : "2"});
  Run r = run(add, 15000);
  if (!r.ok()) return r;
  const std::string file = writeSecret(wep ? "802-11-wireless-security.wep-key0" : "802-11-wireless-security.psk", pw);
  if (file.empty()) {
    r = failed(std::string("nmcli: ") + strerror(errno));
  } else {
    r = run({"nmcli", "-w", "40", "con", "up", "uuid", uuid, "passwd-file", file}, 50000);
    unlink(file.c_str());
  }
  if (!r.ok()) run({"nmcli", "con", "delete", "uuid", uuid}, 15000);
  return r;
}
struct WifiState {
  bool found = true, radioOn = false, canControl = true;
  std::vector<WifiProfile> profiles;
  std::vector<WifiAp> aps;
  std::string err;
};

WifiState loadWifi(bool rescan) {
  WifiState s;
  const Run radio = run({"nmcli", "-t", "radio", "wifi"}, 8000);
  if (!radio.found) {
    s.found = false;
    s.err = errText(radio, "nmcli");
    return s;
  }
  if (!radio.ok()) s.err = errText(radio, "nmcli");
  s.radioOn = trim(radio.out) == "enabled";
  const Run perm = run({"nmcli", "-t", "general", "permissions"}, 8000);
  if (perm.ok()) {
    const std::string p = nmPermission(perm.out, "network-control");
    s.canControl = p.empty() || p == "yes" || p == "auth";
  }
  const Run cons = run({"nmcli", "-t", "-e", "yes", "-f", "NAME,UUID,TYPE,TIMESTAMP,AUTOCONNECT,ACTIVE", "con", "show"}, 8000);
  s.profiles = parseWifiProfiles(cons.out);
  // A profile's name need not be its network's (Raspberry Pi Imager calls it "preconfigured").
  for (WifiProfile& p : s.profiles) {
    const Run ssid = run({"nmcli", "-g", "802-11-wireless.ssid", "con", "show", "uuid", p.uuid}, 8000);
    p.ssid = ssid.ok() ? nmUnescape(trim(ssid.out)) : "";
    if (p.ssid.empty()) p.ssid = p.name;
  }
  if (s.radioOn) {
    std::vector<std::string> list = {"nmcli", "-t", "-e", "yes", "-f", "IN-USE,SSID,SECURITY,SIGNAL", "dev", "wifi",
                                     "list", "--rescan", rescan ? "yes" : "auto"};
    Run l = run(list, 30000);
    if (!l.ok()) {   // a scan refused (too soon, or not allowed): what NetworkManager already saw
      list.back() = "no";
      l = run(list, 10000);
    }
    if (l.ok()) s.aps = parseWifiList(l.out);
    else if (s.err.empty()) s.err = errText(l, "nmcli");
  }
  return s;
}

class WifiPanel : public Panel {
public:
  WifiPanel() {
    set_spacing(0);
    auto* c = cardBox(*this, nullptr);
    const ZeroWifi w = zeroHw().wifi;
    sw_ = switchRow(*c, "Wi-Fi", nullptr, w.present && !w.blocked, w.present && !w.hard_blocked,
                    [this](bool on) { power(on); }, "k:wifi");
    status_ = label("", "sub", true);
    c->pack_start(*status_, false, false);
    lists_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL));
    pack_start(*lists_, false, false);
    tickStatus();
    poll_ = Glib::signal_timeout().connect(
        [this] {
          tickStatus();
          return true;
        },
        2000);
    load(true);
  }

private:
  WifiState st_;
  bool have_ = false, scanning_ = false;
  std::string seenSsid_;
  bool seenUp_ = false;

  void tickStatus() {
    const ZeroWifi w = zeroHw().wifi;
    std::string s;
    if (!w.present) s = tr("No Wi-Fi adapter found.");
    else if (busy_) s = tr("Connecting…");
    else if (w.hard_blocked) s = tr("Turned off by a hardware switch");
    else if (w.blocked) s = tr("Wi-Fi off");
    else if (w.connected) {
      s = subst(tr("Connected to %s"), w.ssid.empty() ? w.iface : w.ssid) + "\n" + w.iface + "  " + w.ip;
      if (w.dbm) s += "  \xC2\xB7  " + std::to_string(w.dbm) + " dBm";
    } else s = tr("Not connected");
    status_->set_text(s);
    setSwitch(w.present && !w.blocked, w.present && !w.hard_blocked);
    if (w.connected != seenUp_ || w.ssid != seenSsid_) {
      seenUp_ = w.connected;
      seenSsid_ = w.ssid;
      if (have_ && !busy_ && !scanning_) load(false);
    }
  }

  void load(bool rescan) {
    scanning_ = true;
    showLists();
    auto alive = alive_;
    wifiWorker().post([this, alive, rescan] {
      WifiState s = loadWifi(rescan);
      toMain([this, alive, s] {
        if (!*alive) return;
        st_ = s;
        have_ = true;
        scanning_ = false;
        showLists();
      });
    });
  }

  // A change (job) on the worker, then the lists again; what went wrong in a toast.
  void act(std::function<Run()> job) {
    ++busy_;
    lists_->set_sensitive(false);
    tickStatus();
    auto alive = alive_;
    wifiWorker().post([this, alive, job] {
      const Run r = job();
      zeroHwPoke();
      WifiState s = loadWifi(false);
      const std::string err = r.ok() ? "" : errText(r, "nmcli");
      toMain([this, alive, s, err] {
        if (!err.empty() && win()) win()->toast(err, true, 4500);
        if (!*alive) return;
        --busy_;
        holdUntil_ = nowMs() + 3000;
        st_ = s;
        have_ = true;
        lists_->set_sensitive(true);
        showLists();
        tickStatus();
      });
    });
  }

  void power(bool on) {
    if (syncing_) return;
    holdUntil_ = nowMs() + 3000;
    act([on] {
      if (on) rfkillUnblock("wifi");   // a soft block NetworkManager's switch would not lift
      return run({"nmcli", "radio", "wifi", on ? "on" : "off"}, 15000);
    });
  }

  void connectSaved(const WifiProfile& p) {
    const std::string uuid = p.uuid;
    act([uuid] { return run({"nmcli", "-w", "40", "con", "up", "uuid", uuid}, 50000); });
  }
  void connectNew(const std::string& ssid, const std::string& pw, bool hidden, const std::string& security) {
    act([ssid, pw, hidden, security] {
      if (!pw.empty()) return joinSecured(ssid, pw, hidden, security);
      std::vector<std::string> a = {"nmcli", "-w", "40", "dev", "wifi", "connect", ssid};
      if (hidden) a.insert(a.end(), {"hidden", "yes"});
      return run(a, 50000);
    });
  }

  int signalOf(const std::string& ssid) const {
    for (const WifiAp& a : st_.aps)
      if (a.ssid == ssid) return a.signal;
    return -1;
  }

  void showLists() {
    clearLists();
    Gtk::Box& col = *lists_;
    if (!have_) {
      note(col, tr("Loading..."));
      col.show_all();
      return;
    }
    if (!st_.found) {
      warn(col, st_.err);
      col.show_all();
      return;
    }
    if (!st_.canControl) warn(col, tr("NetworkManager does not let this user change the network."));
    if (!st_.err.empty()) note(col, st_.err);
    if (!st_.radioOn) {
      if (!st_.profiles.empty()) savedCard(col);
      note(col, tr("Turn Wi-Fi on first"));
      col.show_all();
      return;
    }
    if (!st_.profiles.empty()) savedCard(col);
    auto* c = cardBox(col, st_.profiles.empty() ? "Networks" : "Other networks", S.z(4));
    c->set_spacing(0);
    int shown = 0;
    for (const WifiAp& a : st_.aps) {
      if (std::any_of(st_.profiles.begin(), st_.profiles.end(), [&](const WifiProfile& p) { return p.ssid == a.ssid; }))
        continue;
      ++shown;
      auto* r = itemRow(*c, Gtk::manage(new Bars(a.signal)), a.ssid, a.inUse ? tr("Connected") : "",
                        a.inUse ? "okc" : nullptr, a.secured(), false);
      const WifiAp ap = a;
      r->signal_clicked().connect([this, ap] { later([this, ap] { join(ap); }); });
    }
    if (!shown) {
      auto* l = label(tr(scanning_ ? "Scanning…" : "No other networks found"), "sub");
      l->set_margin_start(S.sc(8));
      l->set_margin_top(S.sc(6));
      l->set_margin_bottom(S.sc(6));
      l->set_xalign(0);
      c->pack_start(*l, false, false);
    }
    auto* again = actionRow(*c, UI_ICON_REFRESH_CW, tr("Scan again"), scanning_ ? tr("Scanning…") : "", false);
    again->set_sensitive(!scanning_);
    again->signal_clicked().connect([this] { later([this] { load(true); }); });
    auto* other = actionRow(*c, UI_ICON_PLUS, tr("Other (hidden) network…"), "", true);
    other->signal_clicked().connect([this] { later([this] { hidden(); }); });
    col.show_all();
  }

  void savedCard(Gtk::Box& col) {
    auto* c = cardBox(col, "Saved networks", S.z(4));
    c->set_spacing(0);
    for (const WifiProfile& p : st_.profiles) {
      const int sig = st_.radioOn ? signalOf(p.ssid) : -1;
      std::string v;
      const char* cls = nullptr;
      if (p.active) {
        v = tr("Connected");
        cls = "okc";
      } else if (!p.autoconnect) {
        v = tr("Auto-Join") + ": " + tr("Off");
      }
      auto* r = itemRow(*c, Gtk::manage(new Bars(sig)), p.ssid, v, cls, false, true);
      const WifiProfile prof = p;
      r->signal_clicked().connect([this, prof] { later([this, prof] { details(prof); }); });
    }
  }

  void warn(Gtk::Box& col, const std::string& text) {
    auto* l = label(text, "warn", true);
    l->set_margin_bottom(S.z(10));
    col.pack_start(*l, false, false);
  }

  // A saved network (the LVGL page's saved-network sheet): Auto-Join, Connect or
  // Disconnect, Forget.
  void details(const WifiProfile& p) {
    if (!win()) return;
    auto* d = sheet(p.ssid);
    auto* ca = d->get_content_area();
    const int sig = signalOf(p.ssid);
    std::string info = tr(p.active ? "Connected" : "Saved network");
    if (sig >= 0) info += "  \xC2\xB7  " + tr("Signal") + " " + std::to_string(sig) + "%";
    if (p.name != p.ssid) info += "\n" + p.name;
    ca->pack_start(*label(info, "sub", true), false, false);
    const std::string uuid = p.uuid;
    auto alive = alive_;
    switchRow(*ca, "Auto-Join", nullptr, p.autoconnect, true,
              [this, alive, uuid](bool on) {
                if (!*alive) return;
                act([uuid, on] {
                  return run({"nmcli", "con", "modify", "uuid", uuid, "connection.autoconnect", on ? "yes" : "no"}, 10000);
                });
              },
              "k:autojoin");
    Gtk::Widget* forget = d->add_button(tr("Forget network"), 1);
    addClass(*forget, "destructive-action");
    Gtk::Widget* go = d->add_button(tr(p.active ? "Disconnect" : "Connect"), 2);
    addClass(*go, "accent");
    d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
    const WifiProfile prof = p;
    const std::string ssid = p.ssid;
    d->signal_response().connect([this, alive, prof, ssid](int r) {
      if (!*alive) return;
      if (r == 2) {
        if (prof.active) act([prof] { return run({"nmcli", "con", "down", "uuid", prof.uuid}, 20000); });
        else connectSaved(prof);
      } else if (r == 1) {
        later([this, alive, prof, ssid] {
          if (!*alive || !win()) return;
          confirm(*win(), subst(tr("Forget %s?"), ssid), tr("Forget"), true, [this, alive, prof] {
            if (*alive) act([prof] { return run({"nmcli", "con", "delete", "uuid", prof.uuid}, 15000); });
          });
        });
      }
    });
    closeOnResponse(d);
    d->show_all();
  }

  // An access point from the list: an open one joins at once, a secured one asks for its
  // password first (the LVGL join sheet).
  void join(const WifiAp& ap) {
    if (!ap.secured()) {
      connectNew(ap.ssid, "", false, ap.security);
      return;
    }
    if (!win()) return;
    auto* d = sheet(tr("Join network"));
    auto* ca = d->get_content_area();
    ca->pack_start(*label(ap.ssid, "f16 semi", true), false, false);
    auto* pw = field(*ca, "Password", true);
    showToggle(*ca, *pw);
    d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
    Gtk::Widget* ok = d->add_button(tr("Join"), Gtk::RESPONSE_OK);
    addClass(*ok, "accent");
    d->set_default_response(Gtk::RESPONSE_OK);
    auto alive = alive_;
    const std::string ssid = ap.ssid, security = ap.security;
    d->signal_response().connect([this, alive, pw, ssid, security](int r) {
      if (r == Gtk::RESPONSE_OK && *alive) connectNew(ssid, pw->get_text(), false, security);
    });
    closeOnResponse(d);
    d->show_all();
    pw->grab_focus();
  }

  void hidden() {
    if (!win()) return;
    auto* d = sheet(tr("Hidden network"));
    auto* ca = d->get_content_area();
    auto* name = field(*ca, "Network name (SSID)", false);
    auto* pw = field(*ca, "Password (empty = open)", true);
    showToggle(*ca, *pw);
    d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
    Gtk::Widget* ok = d->add_button(tr("Join"), Gtk::RESPONSE_OK);
    addClass(*ok, "accent");
    d->set_default_response(Gtk::RESPONSE_OK);
    auto alive = alive_;
    d->signal_response().connect([this, alive, name, pw](int r) {
      if (r != Gtk::RESPONSE_OK || !*alive) return;
      const std::string ssid = name->get_text();
      if (ssid.empty()) {
        if (win()) win()->toast(tr("Enter a network name"), true);
        return;
      }
      connectNew(ssid, pw->get_text(), true, "");
    });
    closeOnResponse(d);
    d->show_all();
    name->grab_focus();
  }
};

// ---- Bluetooth ---------------------------------------------------------------------------
struct BtState {
  bool found = true, scanned = false;
  BtAdapter ad;
  std::vector<BtDevice> paired, connected, others;
  std::string err;
};

// bluetoothctl may say it failed and still exit 0.
bool btOk(const Run& r) {
  if (!r.ok()) return false;
  const std::string t = stripAnsi(r.out + r.err);
  return t.find("Failed") == std::string::npos && t.find("not available") == std::string::npos &&
         t.find("No default controller") == std::string::npos;
}
std::string btErr(const Run& r) {
  if (!r.found || r.timedOut) return errText(r, "bluetoothctl");
  for (const std::string& l : splitLines(stripAnsi(r.out + "\n" + r.err)))
    if (l.find("Failed") != std::string::npos || l.find("not available") != std::string::npos ||
        l.find("No default controller") != std::string::npos || l.find("rror") != std::string::npos)
      return trim(l);
  return errText(r, "bluetoothctl");
}

std::vector<BtDevice> btDevices(const char* which) {
  Run r = run({"bluetoothctl", "devices", which}, 8000);
  if (!r.ok() && !strcmp(which, "Paired")) r = run({"bluetoothctl", "paired-devices"}, 8000);   // BlueZ < 5.65
  return parseBtDevices(r.out);
}

BtState loadBt(bool scan) {
  BtState s;
  const Run show = run({"bluetoothctl", "show"}, 8000);
  if (!show.found) {
    s.found = false;
    s.err = errText(show, "bluetoothctl");
    return s;
  }
  s.ad = parseBtShow(show.out);
  if (!s.ad.present) {
    if (!show.ok() && show.err.find("No default controller") == std::string::npos &&
        show.out.find("No default controller") == std::string::npos)
      s.err = btErr(show);
    return s;
  }
  if (!s.ad.powered) return s;
  if (scan) {
    // Discovery stops when bluetoothctl exits; what it found stays listed a while (BlueZ's
    // TemporaryTimeout), long enough to read it and pair.
    const Run sc = run({"bluetoothctl", "--timeout", "12", "scan", "on"}, 25000);
    if (!sc.found) s.err = errText(sc, "bluetoothctl");
    s.scanned = true;
  }
  s.paired = btDevices("Paired");
  s.connected = btDevices("Connected");
  if (scan)
    for (const BtDevice& d : btDevices("")) {
      if (!d.named) continue;
      if (std::any_of(s.paired.begin(), s.paired.end(), [&](const BtDevice& p) { return p.mac == d.mac; })) continue;
      s.others.push_back(d);
    }
  return s;
}

// ---- Pairing: an interactive bluetoothctl, its agent's prompts answered from a dialog ----
enum { PE_STATUS, PE_CODE, PE_CONFIRM, PE_ENTER, PE_OK, PE_FAIL };
struct PairIo {
  std::mutex m;
  std::string answer;
  bool has = false;
  std::atomic<bool> cancel{false};
  void give(const std::string& a) {
    std::lock_guard<std::mutex> l(m);
    answer = a;
    has = true;
  }
  bool take(std::string& a) {
    std::lock_guard<std::mutex> l(m);
    if (!has) return false;
    a = answer;
    has = false;
    return true;
  }
};
std::atomic<bool> s_pairing{false};

void pairSession(const std::string& mac, PairIo& io, const std::function<void(int, std::string)>& emit) {
  Proc p;
  if (!p.start({"bluetoothctl"}, true, true)) {
    emit(PE_FAIL, "bluetoothctl: " + tr("not found"));
    return;
  }
  std::string raw, none, text;
  size_t pos = 0;
  // Until it has reached bluetoothd and registered its agent.
  const gint64 ready = nowMs() + 4000;
  while (nowMs() < ready && p.pump(100, raw, none)) {
    text = stripAnsi(raw);
    if (text.find("Agent registered") != std::string::npos || text.find("Controller ") != std::string::npos) break;
  }
  g_usleep(300000);
  p.send("agent KeyboardDisplay");
  p.send("default-agent");
  p.send("pair " + mac);
  enum { PAIRING, WAITDEV, CONNECTING } st = PAIRING;
  bool rescanned = false, asking = false, paired = false, ok = false;
  gint64 waitEnd = 0;
  const gint64 end = nowMs() + 90000;
  std::string result;
  auto succeed = [&] {
    paired = true;
    p.send("trust " + mac);
    p.send("connect " + mac);
    st = CONNECTING;
    waitEnd = nowMs() + 20000;
    emit(PE_STATUS, tr("Connecting…"));
  };
  for (bool done = false; !done;) {
    if (io.cancel) break;
    if (nowMs() > end) {
      result = tr("timed out");
      break;
    }
    std::string a;
    if (asking && io.take(a)) {
      p.send(a);
      asking = false;
      emit(PE_STATUS, tr("Pairing…"));
    }
    if (!p.pump(100, raw, none)) {
      ok = paired;
      if (!paired) result = tr("bluetoothctl ended");
      break;
    }
    text = stripAnsi(raw);
    if (st == WAITDEV) {
      if (text.find("Device " + mac, pos) != std::string::npos) {
        pos = text.size();
        p.send("scan off");
        p.send("pair " + mac);
        st = PAIRING;
        emit(PE_STATUS, tr("Pairing…"));
      } else if (nowMs() > waitEnd) {
        result = subst(tr("%s not available"), mac);
        break;
      }
      continue;
    }
    if (st == CONNECTING && nowMs() > waitEnd) {
      ok = true;
      result = tr("Paired, but not connected");
      break;
    }
    static const char* const kKeys[] = {"Confirm passkey ", "Passkey: ",          "Enter PIN code",
                                        "Enter passkey",    "PIN code: ",         "Accept pairing (yes/no)",
                                        "Authorize service", "Pairing successful", "Failed to pair: ",
                                        "not available",    "Connection successful", "Failed to connect",
                                        "No default controller", "Paired: yes"};
    enum { K_CONFIRM, K_PASSKEY, K_ENTERPIN, K_ENTERKEY, K_PIN, K_ACCEPT, K_AUTH, K_PAIROK, K_PAIRFAIL, K_NA,
           K_CONNOK, K_CONNFAIL, K_NOCTRL, K_PAIREDYES, K_COUNT };
    while (!done) {
      size_t at = std::string::npos;
      int key = -1;
      for (int k = 0; k < K_COUNT; ++k) {
        const size_t f = text.find(kKeys[k], pos);
        if (f < at) {
          at = f;
          key = k;
        }
      }
      if (key < 0) break;
      const size_t after = at + strlen(kKeys[key]);
      const size_t eol = text.find('\n', after);
      const size_t bol = text.rfind('\n', at) == std::string::npos ? 0 : text.rfind('\n', at) + 1;
      const std::string line = trim(text.substr(bol, eol == std::string::npos ? std::string::npos : eol - bol));
      std::string digits;
      size_t dend = 0;
      bool wait = false;   // the rest of it has not come yet
      switch (key) {
        case K_CONFIRM:
        case K_PASSKEY:
          if (!digitsAt(text, after, digits, dend)) {
            wait = true;
            break;
          }
          if (key == K_CONFIRM) asking = true;
          emit(key == K_CONFIRM ? PE_CONFIRM : PE_CODE, digits);
          pos = dend;
          break;
        case K_ENTERPIN:
        case K_ENTERKEY:
          asking = true;
          emit(PE_ENTER, key == K_ENTERPIN ? "PIN" : "passkey");
          pos = after;
          break;
        case K_PIN:
          if (eol == std::string::npos) {
            wait = true;
            break;
          }
          emit(PE_CODE, trim(text.substr(after, eol - after)));
          pos = eol;
          break;
        case K_ACCEPT:
        case K_AUTH:
          p.send("yes");
          pos = after;
          break;
        case K_PAIROK:
          pos = after;
          if (st == PAIRING) succeed();
          break;
        case K_PAIREDYES:
          pos = after;
          if (st == PAIRING && line.find(mac) != std::string::npos) succeed();
          break;
        case K_PAIRFAIL:
          if (eol == std::string::npos) {
            wait = true;
            break;
          }
          pos = eol;
          if (line.find("AlreadyExists") != std::string::npos) {
            if (st == PAIRING) succeed();
          } else {
            result = line;
            done = true;
          }
          break;
        case K_NA:
          pos = after;
          if (st == PAIRING && !rescanned) {
            rescanned = true;
            p.send("scan on");
            st = WAITDEV;
            waitEnd = nowMs() + 15000;
            emit(PE_STATUS, tr("Searching…"));
          } else if (st == PAIRING) {
            result = line;
            done = true;
          }
          break;
        case K_CONNOK:
          pos = after;
          if (st == CONNECTING) {
            ok = true;
            done = true;
          }
          break;
        case K_CONNFAIL:
          pos = after;
          if (st == CONNECTING) {
            ok = true;
            result = tr("Paired, but not connected");
            done = true;
          }
          break;
        case K_NOCTRL:
          result = line;
          done = true;
          break;
      }
      if (wait || st == WAITDEV) break;
    }
  }
  if (!ok && !paired && st == WAITDEV) p.send("scan off");
  p.send("quit");
  p.finish(1500);
  if (io.cancel && !ok) result.clear();
  emit(ok ? PE_OK : PE_FAIL, result);
}

// The pairing's dialog: what the agent asks or shows. It outlives the page if need be.
struct PairUi : std::enable_shared_from_this<PairUi> {
  std::shared_ptr<PairIo> io = std::make_shared<PairIo>();
  std::string name;
  std::function<void()> done;
  Gtk::Dialog* d = nullptr;
  Gtk::Label *status = nullptr, *code = nullptr;
  Gtk::Entry* entry = nullptr;
  Gtk::Widget* yes = nullptr;
  int asking = -1;

  void open() {
    d = sheet(subst(tr("Pair with %s:"), name));
    d->set_title(name);
    auto* ca = d->get_content_area();
    ca->pack_start(*label(subst(tr("Pair with %s:"), name), "f14 semi", true), false, false);
    status = label(tr("Pairing…"), "sub", true);
    ca->pack_start(*status, false, false);
    code = label("", "title");
    code->set_selectable(true);
    ca->pack_start(*code, false, false);
    entry = Gtk::manage(new Gtk::Entry());
    entry->set_activates_default(true);
    ca->pack_start(*entry, false, false);
    d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
    yes = d->add_button(tr("Pair"), Gtk::RESPONSE_OK);
    addClass(*yes, "accent");
    d->set_default_response(Gtk::RESPONSE_OK);
    auto self = shared_from_this();
    d->signal_response().connect([self](int r) { self->response(r); });
    d->show_all();
    code->hide();
    entry->hide();
    yes->hide();
  }
  void response(int r) {
    if (r == Gtk::RESPONSE_OK && asking >= 0) {
      io->give(asking == PE_CONFIRM ? "yes" : entry->get_text());
      asking = -1;
      yes->hide();
      entry->hide();
      status->set_text(tr("Pairing…"));
      return;
    }
    if (r == Gtk::RESPONSE_OK) return;
    if (asking >= 0) io->give(asking == PE_CONFIRM ? "no" : "");
    io->cancel = true;
    close();
  }
  void close() {
    if (!d) return;
    Gtk::Dialog* dd = d;
    d = nullptr;
    dd->hide();
    Glib::signal_idle().connect_once([dd] { delete dd; });
  }
  void event(int ev, const std::string& t) {
    if (ev == PE_OK || ev == PE_FAIL) {
      s_pairing = false;
      close();
      if (win()) {
        if (ev == PE_OK) win()->toast(name + ": " + (t.empty() ? tr("Connected") : t), false, 3500);
        else if (!io->cancel) win()->toast(subst(tr("Pair with %s:"), name) + " " + (t.empty() ? tr("Error") : t), true, 5000);
      }
      if (done) done();
      return;
    }
    if (!d) return;
    switch (ev) {
      case PE_STATUS: status->set_text(t); break;
      case PE_CODE:
        status->set_text(tr("Type this code on the keyboard, then press Enter:"));
        code->set_text(t);
        code->show();
        break;
      case PE_CONFIRM:
        status->set_text(tr("Does the other device show this code?"));
        code->set_text(t);
        code->show();
        asking = PE_CONFIRM;
        yes->show();
        yes->grab_focus();
        break;
      case PE_ENTER:
        status->set_text(tr(t == "PIN" ? "Enter the device's PIN:" : "Enter the passkey the device shows:"));
        code->hide();
        entry->set_text("");
        entry->show();
        entry->grab_focus();
        asking = PE_ENTER;
        yes->show();
        break;
    }
  }
};

void startPair(const std::string& mac, const std::string& name, std::function<void()> done) {
  if (!win()) return;
  if (s_pairing.exchange(true)) {
    win()->toast(tr("Pairing…"), true);
    return;
  }
  auto ui = std::make_shared<PairUi>();
  ui->name = name;
  ui->done = std::move(done);
  ui->open();
  btWorker().post([ui, mac] {
    pairSession(mac, *ui->io, [ui](int ev, std::string t) { toMain([ui, ev, t] { ui->event(ev, t); }); });
    zeroHwPoke();
  });
}

class BtPanel : public Panel {
public:
  BtPanel() {
    auto* c = cardBox(*this, nullptr);
    const ZeroBluetooth b = zeroHw().bt;
    sw_ = switchRow(*c, "Bluetooth", nullptr, b.present && !b.blocked && b.powered, b.present && !b.hard_blocked,
                    [this](bool on) { power(on); }, "k:bt");
    status_ = label("", "sub", true);
    c->pack_start(*status_, false, false);
    c->pack_start(*label(tr("Keyboards paired here work in the WADAMESH app too."), "ter", true), false, false);
    lists_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL));
    pack_start(*lists_, false, false);
    tickStatus();
    poll_ = Glib::signal_timeout().connect(
        [this] {
          tickStatus();
          return true;
        },
        2000);
    load(false);
  }

private:
  BtState st_;
  bool have_ = false, scanning_ = false, loading_ = false;
  std::string seen_;

  void tickStatus() {
    const ZeroBluetooth b = zeroHw().bt;
    std::string s;
    if (!b.present) s = tr("No Bluetooth on this device");
    else if (busy_) s = tr("Loading...");
    else if (b.hard_blocked) s = tr("Turned off by a hardware switch");
    else if (b.blocked || !b.powered) s = tr("Bluetooth off");
    else if (!b.connected.empty()) {
      s = tr("Connected") + ": ";
      for (size_t i = 0; i < b.connected.size(); ++i) s += (i ? ", " : "") + b.connected[i];
    } else s = tr("Bluetooth on");
    status_->set_text(s);
    setSwitch(b.present && !b.blocked && b.powered, b.present && !b.hard_blocked);
    std::string key = std::string(b.powered && !b.blocked ? "1" : "0");
    for (const std::string& n : b.connected) key += "|" + n;
    if (key != seen_) {
      seen_ = key;
      if (have_ && !busy_ && !scanning_ && !loading_ && !s_pairing) load(false);
    }
  }

  void load(bool scan) {
    if (scan) scanning_ = true;
    loading_ = true;
    showLists();
    auto alive = alive_;
    btWorker().post([this, alive, scan] {
      BtState s = loadBt(scan);
      toMain([this, alive, s, scan] {
        if (!*alive) return;
        // A reload keeps what the last scan found, less what is paired now.
        std::vector<BtDevice> others = st_.others;
        const bool scanned = st_.scanned;
        st_ = s;
        if (!scan && scanned) {
          st_.scanned = true;
          for (const BtDevice& d : others)
            if (std::none_of(st_.paired.begin(), st_.paired.end(), [&](const BtDevice& p) { return p.mac == d.mac; }))
              st_.others.push_back(d);
        }
        have_ = true;
        loading_ = false;
        if (scan) scanning_ = false;
        showLists();
      });
    });
  }

  void act(std::function<Run()> job) {
    ++busy_;
    lists_->set_sensitive(false);
    tickStatus();
    auto alive = alive_;
    btWorker().post([this, alive, job] {
      const Run r = job();
      zeroHwPoke();
      BtState s = loadBt(false);
      const std::string err = btOk(r) ? "" : btErr(r);
      toMain([this, alive, s, err] {
        if (!err.empty() && win()) win()->toast(err, true, 4500);
        if (!*alive) return;
        --busy_;
        holdUntil_ = nowMs() + 3000;
        std::vector<BtDevice> others = st_.others;
        const bool scanned = st_.scanned;
        st_ = s;
        st_.scanned = scanned;
        for (const BtDevice& d : others)
          if (std::none_of(st_.paired.begin(), st_.paired.end(), [&](const BtDevice& p) { return p.mac == d.mac; }))
            st_.others.push_back(d);
        have_ = true;
        lists_->set_sensitive(true);
        showLists();
        tickStatus();
      });
    });
  }

  void power(bool on) {
    if (syncing_) return;
    holdUntil_ = nowMs() + 3000;
    act([on] {
      if (on) rfkillUnblock("bluetooth");
      Run r = run({"bluetoothctl", "power", on ? "on" : "off"}, 15000);
      if (on && !btOk(r)) {   // the adapter can take a moment to come up after the unblock
        g_usleep(1500000);
        r = run({"bluetoothctl", "power", "on"}, 15000);
      }
      return r;
    });
  }

  bool isConnected(const std::string& mac) const {
    return std::any_of(st_.connected.begin(), st_.connected.end(), [&](const BtDevice& d) { return d.mac == mac; });
  }

  void showLists() {
    clearLists();
    Gtk::Box& col = *lists_;
    if (!have_) {
      note(col, tr("Loading..."));
      col.show_all();
      return;
    }
    if (!st_.found || !st_.err.empty()) note(col, st_.err);
    if (!st_.found) {
      col.show_all();
      return;
    }
    if (!st_.ad.present) {
      note(col, tr("No Bluetooth on this device"));
      col.show_all();
      return;
    }
    if (!st_.ad.powered) {
      note(col, tr("Turn Bluetooth on to use a keyboard."));
      col.show_all();
      return;
    }
    if (!st_.paired.empty()) {
      auto* c = cardBox(col, "Paired devices", S.z(4));
      c->set_spacing(0);
      for (const BtDevice& d : st_.paired) {
        const bool conn = isConnected(d.mac);
        auto* r = itemRow(*c, iconLabel(UI_ICON_BLUETOOTH, conn ? "glow" : "ter"), d.named ? d.name : d.mac,
                          conn ? tr("Connected") : "", conn ? "okc" : nullptr, false, true);
        const BtDevice dev = d;
        r->signal_clicked().connect([this, dev, conn] { later([this, dev, conn] { details(dev, conn); }); });
      }
    }
    auto* c = cardBox(col, st_.paired.empty() ? "Devices" : "Other devices", S.z(4));
    c->set_spacing(0);
    for (const BtDevice& d : st_.others) {
      auto* r = itemRow(*c, iconLabel(UI_ICON_BLUETOOTH, "ter"), d.name, tr("Pair"), "glow", false, false);
      const BtDevice dev = d;
      auto alive = alive_;
      r->signal_clicked().connect([this, alive, dev] {
        later([this, alive, dev] {
          if (!*alive) return;
          startPair(dev.mac, dev.name, [this, alive] {
            if (*alive) load(false);
          });
        });
      });
    }
    if (st_.scanned && st_.others.empty() && !scanning_) {
      auto* l = label(tr("No devices found"), "sub");
      l->set_xalign(0);
      l->set_margin_start(S.sc(8));
      l->set_margin_top(S.sc(6));
      l->set_margin_bottom(S.sc(6));
      c->pack_start(*l, false, false);
    }
    auto* scan = actionRow(*c, UI_ICON_SEARCH, tr(scanning_ ? "Searching…" : st_.scanned ? "Search again" : "Scan"),
                           "", false);
    scan->set_sensitive(!scanning_);
    scan->signal_clicked().connect([this] { later([this] { load(true); }); });
    col.show_all();
  }

  // A paired device: Connect or Disconnect, Forget.
  void details(const BtDevice& dev, bool conn) {
    if (!win()) return;
    auto* d = sheet(dev.named ? dev.name : dev.mac);
    d->get_content_area()->pack_start(*label((conn ? tr("Connected") + "\n" : std::string()) + dev.mac, "sub", true),
                                      false, false);
    Gtk::Widget* forget = d->add_button(tr("Forget"), 1);
    addClass(*forget, "destructive-action");
    Gtk::Widget* go = d->add_button(tr(conn ? "Disconnect" : "Connect"), 2);
    addClass(*go, "accent");
    d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
    auto alive = alive_;
    const std::string mac = dev.mac, name = dev.named ? dev.name : dev.mac;
    d->signal_response().connect([this, alive, mac, name, conn](int r) {
      if (!*alive) return;
      if (r == 2) {
        act([mac, conn] { return run({"bluetoothctl", conn ? "disconnect" : "connect", mac}, 30000); });
      } else if (r == 1) {
        later([this, alive, mac, name] {
          if (!*alive || !win()) return;
          confirm(*win(), subst(tr("Forget %s?"), name), tr("Forget"), true, [this, alive, mac] {
            if (*alive) act([mac] { return run({"bluetoothctl", "remove", mac}, 15000); });
          });
        });
      }
    });
    closeOnResponse(d);
    d->show_all();
  }
};

bool onPath(const char* prog) { return !Glib::find_program_in_path(prog).empty(); }

}  // namespace

bool sysWifiAvailable() {
  static const bool yes = onPath("nmcli");
  return yes;
}
bool sysBtAvailable() {
  static const bool yes = onPath("bluetoothctl");
  return yes;
}

std::string sysWifiBrief() {
  const ZeroWifi w = zeroHw().wifi;
  if (!w.present) return "";
  if (w.blocked) return tr("Off");
  if (w.connected) return w.ssid.empty() ? tr("Connected") : w.ssid;
  return tr("Not connected");
}
std::string sysBtBrief() {
  const ZeroBluetooth b = zeroHw().bt;
  if (!b.present) return "";
  if (b.blocked || !b.powered) return tr("Off");
  if (b.connected.size() == 1) return b.connected[0];
  if (!b.connected.empty()) return std::to_string(b.connected.size()) + " " + tr("connected");
  return tr("On");
}

void sysWifiPage(Gtk::Box& col) {
  initEnv();
  col.pack_start(*Gtk::manage(new WifiPanel()), false, false);
}
void sysBtPage(Gtk::Box& col) {
  initEnv();
  col.pack_start(*Gtk::manage(new BtPanel()), false, false);
}

}  // namespace wd

#endif  // WADA_GTK_ZERO
