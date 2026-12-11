// SPDX-License-Identifier: GPL-3.0-or-later
// The pages a contact's menu opens beyond the menu itself, as the device's action
// sheet opens them: Telemetry (openTelemetryWindow), Admin (the repeater and room
// console) and Sightline (the line-of-sight analyser).
#include "pages.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>

#include "i18n.h"
#include "ui_icons.h"

namespace wd {
namespace {

Gtk::Dialog* pageDialog(const std::string& title, int w, int h) {
  auto* d = new Gtk::Dialog(title, *win(), false);
  d->set_default_size(S.z(w), S.z(h));
  Gtk::Box* box = d->get_content_area();
  box->set_spacing(S.sc(8));
  box->set_border_width(S.sc(12));
  d->signal_response().connect([d](int) {
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  return d;
}

Gtk::SpinButton* spin(int lo, int hi, int v) {
  auto* s = Gtk::manage(new Gtk::SpinButton(Gtk::Adjustment::create(v, lo, hi, 1, 10), 1, 0));
  s->set_numeric(true);
  s->set_width_chars(4);
  return s;
}

// ---- Telemetry ---------------------------------------------------------------------
// The chart series shown, for the session (s_telem_show_*).
bool s_showBatt = true, s_showTemp = true, s_showHum = true;
constexpr uint32_t kBattInk = 0x4F9DF7, kTempInk = 0xF5A623, kHumInk = 0x35C9C9;

// Battery volts on the left (3.4 .. 4.7 V), temperature and humidity on the right
// (-20 .. 100), the device's chart ranges.
class TelemChart : public Painted {
public:
  std::vector<WadaDeskTelemPoint> pts;

protected:
  int heightFor(int) override { return S.sc(150); }
  void paint(const Cr& cr, int w, int h) override {
    const int lpad = S.z(36), rpad = S.z(30), tpad = S.z(8), bpad = S.z(8);
    const double x0 = lpad, x1 = w - rpad, y0 = tpad, y1 = h - bpad;
    rrect(cr, x0, y0, x1 - x0, y1 - y0, S.z(6));
    color(cr, T.panel);
    cr->fill_preserve();
    color(cr, T.border);
    cr->set_line_width(1);
    cr->stroke();
    // The grid and the axes' numbers, five rows.
    for (int i = 0; i <= 4; ++i) {
      const double y = std::round(y0 + (y1 - y0) * i / 4.0) + 0.5;
      if (i > 0 && i < 4) {
        cr->move_to(x0, y);
        cr->line_to(x1, y);
        color(cr, T.text, 0.10);
        cr->stroke();
      }
      char l[16], r[16];
      snprintf(l, sizeof l, "%.1f", 4.7 - 1.3 * i / 4.0);
      snprintf(r, sizeof r, "%d", 100 - 30 * i);
      auto ll = layout(*this, l, f12());
      wd::draw(cr, ll, x0 - S.z(4) - layoutW(ll), y - layoutH(ll) / 2.0, T.sub);
      auto rl = layout(*this, r, f12());
      wd::draw(cr, rl, x1 + S.z(4), y - layoutH(rl) / 2.0, T.sub);
    }
    const int n = (int)pts.size();
    if (n == 0) return;
    auto xAt = [&](int i) { return n == 1 ? (x0 + x1) / 2 : x0 + S.z(4) + (x1 - x0 - S.z(8)) * i / (n - 1.0); };
    auto series = [&](uint32_t ink, auto value, double lo, double hi) {
      bool pen = false;
      cr->set_line_width(std::max(1.5, S.z(2) * 1.0));
      for (int i = 0; i < n; ++i) {
        double v;
        if (!value(pts[i], v)) { pen = false; continue; }
        v = std::clamp(v, lo, hi);
        const double y = y1 - (v - lo) / (hi - lo) * (y1 - y0);
        if (pen) cr->line_to(xAt(i), y);
        else cr->move_to(xAt(i), y);
        pen = true;
      }
      color(cr, ink);
      cr->stroke();
      for (int i = 0; i < n; ++i) {   // the points, as LVGL's indicators
        double v;
        if (!value(pts[i], v)) continue;
        v = std::clamp(v, lo, hi);
        cr->arc(xAt(i), y1 - (v - lo) / (hi - lo) * (y1 - y0), S.z(2), 0, 2 * M_PI);
        cr->fill();
      }
    };
    cr->save();
    rrect(cr, x0, y0, x1 - x0, y1 - y0, S.z(6));
    cr->clip();
    if (s_showBatt)
      series(kBattInk, [](const WadaDeskTelemPoint& p, double& v) { v = p.mv; return p.mv > 0; }, 3400, 4700);
    if (s_showTemp)
      series(kTempInk, [](const WadaDeskTelemPoint& p, double& v) { v = p.temp; return !std::isnan(p.temp); }, -20, 100);
    if (s_showHum)
      series(kHumInk, [](const WadaDeskTelemPoint& p, double& v) { v = p.hum; return p.hum >= 0; }, -20, 100);
    cr->restore();
  }
};

class TelemWindow {
public:
  explicit TelemWindow(int idx) {
    WadaDeskTelem t;
    wadaDeskTelem(t);
    d_ = pageDialog(tr("Telemetry") + ": " + utf8(t.name), 460, 440);
    d_->signal_hide().connect([this] {
      tick_.disconnect();
      Glib::signal_idle().connect_once([this] { delete this; });
    });
    (void)idx;
    Gtk::Box* box = d_->get_content_area();

    auto* top = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    state_ = label("", "sub", true);
    state_->set_hexpand(true);
    state_->set_xalign(0);
    top->pack_start(*state_, true, true);
    auto* req = iconButton(UI_ICON_REFRESH_CW, tr("Request"));
    req->signal_clicked().connect([this] {
      wadaDeskTelemRequest();
      sync(true);
    });
    top->pack_start(*req, false, false);
    auto* gear = iconButton(UI_ICON_SETTINGS, tr("Telemetry settings"));
    gear->signal_clicked().connect([this] { settings(); });
    top->pack_start(*gear, false, false);
    box->pack_start(*top, false, false);

    reading_ = label("", "f14", true);
    reading_->set_xalign(0);
    reading_->set_selectable(true);
    box->pack_start(*reading_, false, false);

    chart_ = Gtk::manage(new TelemChart());
    box->pack_start(*chart_, false, false);
    legend_ = label("", "sub");
    legend_->set_xalign(0);
    box->pack_start(*legend_, false, false);
    none_ = label(tr("No telemetry in this window.\nRequest one, or widen the range below."), "sub", true);
    none_->set_xalign(0);
    box->pack_start(*none_, false, false);

    box->pack_start(*label(tr("Time range (hours ago)"), "sub"), false, false);
    auto* range = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    past_ = spin(1, 9999, past_h_);
    now_ = spin(0, 9998, now_h_);
    range->pack_start(*label(tr("from"), "sub"), false, false);
    range->pack_start(*past_, false, false);
    range->pack_start(*label(tr("h  to"), "sub"), false, false);
    range->pack_start(*now_, false, false);
    range->pack_start(*label("h", "sub"), false, false);
    auto* show = Gtk::manage(new Gtk::Button(tr("Show")));
    show->signal_clicked().connect([this] {   // telemWinApplyCb
      now_h_ = std::max(0, (int)now_->get_value());
      past_h_ = std::max(now_h_ + 1, (int)past_->get_value());
      past_->set_value(past_h_);
      load();
    });
    range->pack_start(*show, false, false);
    box->pack_start(*range, false, false);

    d_->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
    d_->show_all();
    load();
    sync(true);
    tick_ = Glib::signal_timeout().connect([this] {
      sync(false);
      return true;
    }, 500);
  }

private:
  void load() {
    std::vector<WadaDeskTelemPoint> p(300);
    p.resize(std::max(0, wadaDeskTelemHistory(now_h_, past_h_, p.data(), (int)p.size())));
    const bool any = !p.empty();
    chart_->pts = std::move(p);
    chart_->set_visible(any);
    legend_->set_visible(any);
    none_->set_visible(!any);
    legendText();
    chart_->queue_draw();
  }
  void legendText() {
    WadaDeskTelem t;
    wadaDeskTelem(t);
    std::string m;
    auto dot = [&](uint32_t ink, const std::string& s) {
      m += "<span foreground=\"" + hex(ink) + "\">\u25CF</span> " + esc(s) + "   ";
    };
    if (s_showBatt) dot(kBattInk, "V");
    if (s_showTemp) dot(kTempInk, std::string("\u00B0") + t.temp_unit);
    if (s_showHum) dot(kHumInk, "%RH");
    if (m.empty()) m = esc(tr("(nothing shown \u2014 enable a series in settings)"));
    legend_->set_markup(m);
  }
  void sync(bool force) {
    WadaDeskTelem t;
    wadaDeskTelem(t);
    if (!force && t.state == state_v_ && t.reading == reading_v_) return;
    const bool landed = t.state == WADA_DESK_TELEM_RECEIVED && state_v_ != WADA_DESK_TELEM_RECEIVED;
    state_v_ = t.state;
    reading_v_ = t.reading;
    state_->set_text(t.state == WADA_DESK_TELEM_REQUESTING ? tr("requesting\u2026")
                     : t.state == WADA_DESK_TELEM_FAILED   ? tr("last request failed")
                                                           : "");
    setClass(*state_, "danger", t.state == WADA_DESK_TELEM_FAILED);
    reading_->set_text(t.state == WADA_DESK_TELEM_RECEIVED ? utf8(t.reading) : "");
    reading_->set_visible(t.state == WADA_DESK_TELEM_RECEIVED && t.reading[0]);
    if (landed) load();   // the reply is in the log now
  }

  // openTelemetryConfigWindow: the series, the auto-poll and Clear history.
  void settings() {
    WadaDeskTelem t;
    wadaDeskTelem(t);
    auto* d = new Gtk::Dialog(tr("Telemetry settings"), *d_, true);
    d->set_default_size(S.z(340), -1);
    Gtk::Box* box = d->get_content_area();
    box->set_spacing(S.sc(8));
    box->set_border_width(S.sc(12));
    box->pack_start(*label(tr("Show on chart"), "sub"), false, false);
    auto check = [&](const char* name, bool* flag) {
      auto* c = Gtk::manage(new Gtk::CheckButton(tr(name)));
      c->set_active(*flag);
      c->signal_toggled().connect([this, c, flag] {
        *flag = c->get_active();
        legendText();
        chart_->queue_draw();
      });
      box->pack_start(*c, false, false);
    };
    check("Battery (V)", &s_showBatt);
    check("Temperature", &s_showTemp);
    check("Humidity", &s_showHum);
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    auto* mins = spin(0, 1440, t.poll_min);
    row->pack_start(*label(tr("Auto-poll every"), "sub"), false, false);
    row->pack_start(*mins, false, false);
    row->pack_start(*label(tr("min (0=off)"), "sub"), false, false);
    box->pack_start(*row, false, false);
    auto* row2 = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    auto* left = spin(1, 9999, t.poll_left);
    row2->pack_start(*label(tr("Requests left"), "sub"), false, false);
    row2->pack_start(*left, false, false);
    row2->pack_start(*label(tr("then stop"), "sub"), false, false);
    box->pack_start(*row2, false, false);
    auto* apply = Gtk::manage(new Gtk::Button(tr("Apply auto-poll")));
    apply->signal_clicked().connect([mins, left] {
      wadaDeskTelemSetPoll((int)mins->get_value(), (int)left->get_value());
    });
    box->pack_start(*apply, false, false);
    auto* clear = Gtk::manage(new Gtk::Button(tr("Clear history")));
    addClass(*clear, "dangerbtn");
    clear->signal_clicked().connect([this, d] {
      confirm(*d, tr("Clear telemetry history for this node?"), tr("Clear"), true, [this] {
        wadaDeskTelemClear();
        load();
      });
    });
    box->pack_start(*clear, false, false);
    d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
    d->signal_response().connect([d](int) {
      d->hide();
      Glib::signal_idle().connect_once([d] { delete d; });
    });
    d->show_all();
  }

  Gtk::Dialog* d_;
  Gtk::Label *state_, *reading_, *legend_, *none_;
  TelemChart* chart_;
  Gtk::SpinButton *past_, *now_;
  int now_h_ = 0, past_h_ = 24;
  int state_v_ = -1;
  std::string reading_v_;
  sigc::connection tick_;
};

// ---- Admin (RepeaterAdminApp.h) ----------------------------------------------------
// The device's admin app, page for page; its requests and values stay in the bridge.
constexpr int kRaStatRows = 13;   // Battery .. Posts; then Firmware
const char* const kRaStatNames[kRaStatRows] = {
  "Battery", "Uptime", "Noise floor", "Last signal", "Received", "Sent", "Flood in / out",
  "Direct in / out", "Airtime TX / RX", "Queue", "Duplicates", "Errors", "Posts",
};

// The console (openAdminConsole): the log, a command line and the picker's templates.
class AdminConsole {
public:
  AdminConsole(Gtk::Window& parent, const std::string& name, AdminConsole** owner) : owner_(owner) {
    wadaDeskAdminConsoleOpen();
    d_ = new Gtk::Dialog(tr("Console") + ": " + name, parent, false);
    d_->set_default_size(S.z(460), S.z(440));
    Gtk::Box* box = d_->get_content_area();
    box->set_spacing(S.sc(8));
    box->set_border_width(S.sc(12));
    auto* sc = Gtk::manage(new Gtk::ScrolledWindow());
    sc->set_policy(Gtk::POLICY_AUTOMATIC, Gtk::POLICY_AUTOMATIC);
    sc->set_vexpand(true);
    log_ = Gtk::manage(new Gtk::TextView());
    log_->set_editable(false);
    log_->set_cursor_visible(false);
    log_->set_monospace(true);
    log_->set_wrap_mode(Gtk::WRAP_WORD_CHAR);
    sc->add(*log_);
    box->pack_start(*sc, true, true);
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    auto* pick = iconButton(UI_ICON_ELLIPSIS, tr("Commands"));
    cmd_ = Gtk::manage(new Gtk::Entry());
    cmd_->set_placeholder_text(tr("Command"));
    cmd_->set_hexpand(true);
    auto* send = Gtk::manage(new Gtk::Button(tr("Send")));
    addClass(*send, "primary");
    auto submit = [this] {
      const std::string t = cmd_->get_text();
      if (t.empty()) return;
      wadaDeskAdminConsoleSend(t.c_str());
      cmd_->set_text("");
      sync();
    };
    cmd_->signal_activate().connect(submit);
    send->signal_clicked().connect(submit);
    pick->signal_clicked().connect([this, pick] {   // openAdminCmdPicker
      std::vector<MenuItem> items;
      for (int i = 0; i < wadaDeskAdminCommands(); ++i) {
        const char* label = "";
        const char* cmd = wadaDeskAdminCommand(i, &label);
        MenuItem it;
        it.text = label;
        if (!cmd) it.sensitive = false;
        else it.fn = [this, c = std::string(cmd)] {
          cmd_->set_text(c);
          cmd_->grab_focus();
          cmd_->set_position(-1);
        };
        items.push_back(it);
      }
      popupMenu(*pick, items);
    });
    row->pack_start(*pick, false, false);
    row->pack_start(*cmd_, true, true);
    row->pack_start(*send, false, false);
    box->pack_start(*row, false, false);
    d_->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
    d_->signal_response().connect([this](int) { d_->hide(); });
    d_->signal_hide().connect([this] {
      tick_.disconnect();
      wadaDeskAdminConsoleClose();
      if (owner_ && *owner_ == this) *owner_ = nullptr;
      Glib::signal_idle().connect_once([this] {
        delete d_;
        delete this;
      });
    });
    d_->show_all();
    cmd_->grab_focus();
    sync();
    tick_ = Glib::signal_timeout().connect([this] {
      sync();
      return true;
    }, 300);
  }
  void close() { d_->response(Gtk::RESPONSE_CLOSE); }

private:
  void sync() {
    std::string t(1200, '\0');
    wadaDeskAdminConsoleLog(&t[0], t.size());
    t.resize(strlen(t.c_str()));
    if (t == shown_) return;
    shown_ = t;
    auto buf = log_->get_buffer();
    buf->set_text(utf8(t.c_str()));
    Glib::signal_idle().connect_once([this] {
      auto b = log_->get_buffer();
      auto end = b->create_mark(b->end());
      log_->scroll_to(end);
      b->delete_mark(end);
    });
  }

  Gtk::Dialog* d_;
  Gtk::TextView* log_;
  Gtk::Entry* cmd_;
  AdminConsole** owner_;
  std::string shown_;
  sigc::connection tick_;
};

class AdminWindow;
AdminWindow* s_admin = nullptr;

class AdminWindow {
public:
  AdminWindow() {
    s_admin = this;
    WadaDeskAdmin a;
    wadaDeskAdmin(a);
    name_ = utf8(a.name);
    room_ = a.is_room;
    idx_ = a.mesh_idx;
    d_ = pageDialog(tr("Admin") + ": " + name_, 480, 620);
    d_->signal_hide().connect([this] {
      tick_.disconnect();
      if (console_) console_->close();
      wadaDeskAdminClose();
      s_admin = nullptr;
      Glib::signal_idle().connect_once([this] { delete this; });
    });
    Gtk::Box* box = d_->get_content_area();
    auto* head = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    back_ = iconButton(UI_ICON_CHEVRON_LEFT, tr("Back"));
    back_->signal_clicked().connect([this] { show(WADA_DESK_RA_OVERVIEW); });
    head->pack_start(*back_, false, false);
    title_ = label("", "f16");
    title_->set_xalign(0);
    title_->set_ellipsize(Pango::ELLIPSIZE_END);
    head->pack_start(*title_, true, true);
    box->pack_start(*head, false, false);
    scroll_ = Gtk::manage(new Gtk::ScrolledWindow());
    scroll_->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
    scroll_->set_vexpand(true);
    box->pack_start(*scroll_, true, true);
    d_->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
    d_->show_all();
    role_ = a.role;
    show(a.role >= 0 ? WADA_DESK_RA_OVERVIEW : WADA_DESK_RA_LOGIN);
    // A remembered password goes straight on, as raBuildLogin does.
    if (a.role < 0 && a.has_saved_pw && !a.logging_in) wadaDeskAdminLogin(nullptr, true);
    tick_ = Glib::signal_timeout().connect([this] {
      sync();
      return true;
    }, 300);
  }
  void close() { d_->response(Gtk::RESPONSE_CLOSE); }

private:
  bool admin() const { return role_ == 3; }

  // raBuildView: a page in place of the last, what it shows read as it opens.
  void show(uint8_t v) {
    if (v != WADA_DESK_RA_LOGIN && role_ < 0) v = WADA_DESK_RA_LOGIN;
    if (v > WADA_DESK_RA_NEIGHBOURS && v != WADA_DESK_RA_LOGIN && !admin()) v = WADA_DESK_RA_OVERVIEW;
    view_ = v;
    wadaDeskAdminView(v);
    rows_.clear();
    for (auto*& l : stat_) l = nullptr;
    updated_ = owner_ = act_ = note_ = text_ = nullptr;
    ownerBox_ = list_ = nullptr;
    listSig_.clear();
    if (Gtk::Widget* old = scroll_->get_child()) {
      scroll_->remove();
      delete old;
    }
    auto* col = new Clamp(S.z(440));
    col->set_margin_top(S.z(6));
    col->set_margin_start(S.z(4));
    col->set_margin_end(S.z(4));
    static const char* const titles[] = {
      nullptr, nullptr, "Neighbours", "Clients", "Identity & location", "Radio", "Repeating & limits",
      "Adverts", "Passwords & access", "Regions", "Actions",
    };
    title_->set_text(titles[v] ? tr(titles[v]) : name_);
    back_->set_visible(v != WADA_DESK_RA_LOGIN && v != WADA_DESK_RA_OVERVIEW);
    switch (v) {
      case WADA_DESK_RA_LOGIN: buildLogin(*col); break;
      case WADA_DESK_RA_OVERVIEW: buildOverview(*col); break;
      case WADA_DESK_RA_NEIGHBOURS: buildNeighbours(*col); break;
      case WADA_DESK_RA_CLIENTS: buildClients(*col); break;
      case WADA_DESK_RA_IDENTITY: buildIdentity(*col); break;
      case WADA_DESK_RA_RADIO: buildRadio(*col); break;
      case WADA_DESK_RA_FORWARD: fieldCard(*col, "Repeating", WADA_DESK_RA_F_REPEAT, WADA_DESK_RA_F_RXDELAY); break;
      case WADA_DESK_RA_ADVERTS: buildAdverts(*col); break;
      case WADA_DESK_RA_ACCESS: buildAccess(*col); break;
      case WADA_DESK_RA_REGIONS: buildRegions(*col); break;
      case WADA_DESK_RA_ACTIONS: buildActions(*col); break;
      default: break;
    }
    scroll_->add(*Gtk::manage(col));
    scroll_->show_all();
    back_->set_visible(v != WADA_DESK_RA_LOGIN && v != WADA_DESK_RA_OVERVIEW);
    if (ownerBox_) ownerBox_->set_visible(!ownerShown_.empty());
    scroll_->get_vadjustment()->set_value(0);
    sync();
  }

  Gtk::Label* subLabel(Gtk::Box& card, const std::string& t, const char* cls = "sub") {
    auto* l = label(t, cls, true);
    l->set_xalign(0);
    card.pack_start(*l, false, false);
    return l;
  }
  Gtk::Label* info(Gtk::Box& card, const char* title) {   // setInfoRow
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
    row->set_homogeneous(true);
    auto* t = label(tr(title), "f14");
    t->set_xalign(0);
    t->set_ellipsize(Pango::ELLIPSIZE_END);
    row->pack_start(*t, true, true);
    auto* v = label("-", "f14 sub");
    v->set_xalign(1);
    v->set_ellipsize(Pango::ELLIPSIZE_END);
    v->set_selectable(true);
    row->pack_start(*v, true, true);
    card.pack_start(*row, false, false);
    return v;
  }
  void nav(Gtk::Box& card, const char* glyph, const char* name, std::function<void()> fn) {
    actionRow(card, glyph, tr(name), "")->signal_clicked().connect(fn);
  }
  void go(Gtk::Box& card, const char* glyph, const char* name, uint8_t v) {
    nav(card, glyph, name, [this, v] { later([this, v] { show(v); }); });
  }
  void button(Gtk::Box& card, const char* glyph, const char* name, std::function<void()> fn,
              const char* cls = "") {
    wideButton(card, glyph, tr(name), cls)->signal_clicked().connect(fn);
  }

  // raFieldRow: the name, the value, a chevron when it can be changed.
  void fieldRow(Gtk::Box& card, int f) {
    WadaDeskAdminField fd;
    if (!wadaDeskAdminField(f, fd) || !fd.shown) return;
    auto* b = Gtk::manage(new Gtk::Button());
    addClass(*b, "act");
    b->set_size_request(-1, S.sc(38));
    auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(9)));
    auto* n = label(fd.title, "f14");
    n->set_xalign(0);
    n->set_ellipsize(Pango::ELLIPSIZE_END);
    h->pack_start(*n, true, true);
    auto* v = label("", "sub");
    v->set_ellipsize(Pango::ELLIPSIZE_END);
    v->set_max_width_chars(28);
    h->pack_start(*v, false, false);
    if (fd.editable) h->pack_start(*iconLabel(UI_ICON_CHEVRON_RIGHT, "ter"), false, false);
    b->add(*h);
    if (fd.editable) b->signal_clicked().connect([this, f] { edit(f); });
    else b->set_relief(Gtk::RELIEF_NONE);
    card.pack_start(*b, false, false);
    rows_.push_back({f, v});
  }
  void fieldCard(Gtk::Box& col, const char* title, int from, int to) {   // raBuildFieldGroup
    Gtk::Box* c = cardBox(col, title);
    for (int f = from; f <= to; ++f) fieldRow(*c, f);
  }

  // Login
  void buildLogin(Gtk::Box& col) {
    WadaDeskAdmin a;
    wadaDeskAdmin(a);
    Gtk::Box* c = cardBox(col, "Log in");
    subLabel(*c, tr(room_ ? "Admin password for full control, or the room password."
                          : "Admin password for full control. A guest sees status and neighbours."));
    auto* pw = Gtk::manage(new Gtk::Entry());
    pw->set_visibility(false);
    pw->set_max_length(15);
    pw->set_placeholder_text(a.has_saved_pw ? tr("Remembered") : tr("Up to 15 characters"));
    c->pack_start(*label(tr("Password"), "f14"), false, false);
    c->pack_start(*pw, false, false);
    auto* remember = Gtk::manage(new Gtk::CheckButton(tr("Remember password")));
    remember->set_active(true);
    c->pack_start(*remember, false, false);
    auto login = [pw, remember] {
      const std::string t = pw->get_text();
      WadaDeskAdmin s;
      wadaDeskAdmin(s);
      wadaDeskAdminLogin(t.empty() && s.has_saved_pw ? nullptr : t.c_str(), remember->get_active());
    };
    pw->signal_activate().connect(login);
    button(*c, UI_ICON_LOCK_OPEN, "Log in", login, "primary");
    button(*c, UI_ICON_USER, "Log in as guest", [remember] { wadaDeskAdminLogin("", remember->get_active()); });
    note_ = subLabel(*c, "");
    pw->grab_focus();
  }

  // Overview
  void buildOverview(Gtk::Box& col) {
    Gtk::Box* c = cardBox(col, "Status");
    for (int i = 0; i < kRaStatRows; ++i)
      if (i != 12 || room_) stat_[i] = info(*c, kRaStatNames[i]);
    updated_ = subLabel(*c, "", "ter");
    button(*c, UI_ICON_REFRESH_CW, "Refresh", [] { wadaDeskAdminRefreshStatus(); });
    Gtk::Box* fw = cardBox(col, "Firmware");
    stat_[13] = subLabel(*fw, "-", "f14");
    stat_[13]->set_selectable(true);
    ownerBox_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL));
    owner_ = subLabel(*cardBox(*ownerBox_, "Owner"), "", "f14");
    owner_->set_selectable(true);
    col.pack_start(*ownerBox_, false, false);

    Gtk::Box* m = cardBox(col, "Manage");
    if (!room_) go(*m, UI_ICON_RADAR, "Neighbours", WADA_DESK_RA_NEIGHBOURS);
    nav(*m, UI_ICON_THERMOMETER, "Telemetry", [this] { if (idx_ >= 0) telemetryWindow(idx_); });
    if (admin()) {
      go(*m, UI_ICON_USERS, "Clients", WADA_DESK_RA_CLIENTS);
      Gtk::Box* st = cardBox(col, "Settings");
      go(*st, UI_ICON_MAP_PIN, "Identity & location", WADA_DESK_RA_IDENTITY);
      go(*st, UI_ICON_RADIO, "Radio", WADA_DESK_RA_RADIO);
      if (!room_) go(*st, UI_ICON_ROUTE, "Repeating & limits", WADA_DESK_RA_FORWARD);
      go(*st, UI_ICON_RADIO_TOWER, "Adverts", WADA_DESK_RA_ADVERTS);
      go(*st, UI_ICON_LOCK, "Passwords & access", WADA_DESK_RA_ACCESS);
      if (!room_) go(*st, UI_ICON_GLOBE, "Regions", WADA_DESK_RA_REGIONS);
      Gtk::Box* ac = cardBox(col, "Advanced");
      go(*ac, UI_ICON_ZAP, "Actions", WADA_DESK_RA_ACTIONS);
      nav(*ac, UI_ICON_SQUARE_TERMINAL, "Console", [this] {
        if (console_) console_->close();
        console_ = new AdminConsole(*d_, name_, &console_);
      });
      nav(*ac, UI_ICON_LOCK_OPEN, "Log in again", [this] { relogin(); });
    } else {
      Gtk::Box* g = cardBox(col, nullptr);
      note(*g, tr(role_ == 0 ? "Logged in as a guest: you can read the status and neighbours. Log in with the admin password to change settings."
                             : "Logged in without admin rights. Log in with the admin password to change settings."));
      button(*g, UI_ICON_LOCK_OPEN, "Log in as admin", [this] { relogin(); });
    }
  }
  void relogin() {
    wadaDeskAdminRelogin();
    role_ = -1;
    later([this] { show(WADA_DESK_RA_LOGIN); });
  }

  // Neighbours / Clients
  void buildNeighbours(Gtk::Box& col) {
    WadaDeskAdmin a;
    wadaDeskAdmin(a);
    Gtk::Box* c = cardBox(col, nullptr);
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
    row->pack_start(*label(tr("Order"), "f14"), true, true);
    auto* order = Gtk::manage(new Gtk::ComboBoxText());
    order->append(tr("Newest"));
    order->append(tr("Strongest"));
    order->set_active(a.nb_strongest ? 1 : 0);
    order->signal_changed().connect([order] { wadaDeskAdminNeighboursReload(order->get_active_row_number() == 1); });
    row->pack_start(*order, false, false);
    c->pack_start(*row, false, false);
    note(*c, tr("Repeaters this node hears directly, with the signal it hears them at."));
    Gtk::Box* lc = cardBox(col, "Neighbours");
    list_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(6)));
    lc->pack_start(*list_, false, false);
    button(*lc, UI_ICON_REFRESH_CW, "Refresh", [order] {
      wadaDeskAdminNeighboursReload(order->get_active_row_number() == 1);
    });
  }
  void buildClients(Gtk::Box& col) {
    Gtk::Box* lc = cardBox(col, "Clients");
    if (room_) note(*lc, tr("A room server lists only its admins here."));
    list_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(6)));
    lc->pack_start(*list_, false, false);
    button(*lc, UI_ICON_REFRESH_CW, "Refresh", [] { wadaDeskAdminClientsReload(); });
  }
  void syncList() {
    if (!list_) return;
    std::vector<WadaDeskAdminRow> r(64);
    int total = 0;
    uint8_t state = 0;
    const bool nb = view_ == WADA_DESK_RA_NEIGHBOURS;
    r.resize(std::max(0, nb ? wadaDeskAdminNeighbours(r.data(), (int)r.size(), &total, &state)
                            : wadaDeskAdminClients(r.data(), (int)r.size(), &state)));
    std::string sig = std::to_string(state) + "/" + std::to_string(total);
    for (auto& x : r) sig += std::string("|") + x.name + x.meta + std::to_string(x.mesh_idx);
    if (sig == listSig_) return;
    listSig_ = sig;
    for (Gtk::Widget* w : list_->get_children()) delete w;
    if (r.empty()) {
      const char* t = state == WADA_DESK_RA_LIST_READING ? "Reading..."
                    : nb ? (state == WADA_DESK_RA_LIST_LOADED ? "No neighbours heard yet." : "No reply")
                         : "Nobody on the list.";
      subLabel(*list_, tr(t), "f14 sub");
    }
    for (int i = 0; i < (int)r.size(); ++i) {
      const WadaDeskAdminRow x = r[i];
      std::string nm = utf8(x.name);
      if (x.me) nm += " (" + tr("you") + ")";
      Gtk::Button* b = actionRow(*list_, nb ? UI_ICON_ANTENNA : x.me ? UI_ICON_STAR : UI_ICON_USER, nm,
                                 utf8(x.meta), !nb);
      if (nb) b->signal_clicked().connect([this, b, x] { neighbourTap(*b, x.mesh_idx); });
      else b->signal_clicked().connect([this, b, i, x, nm] { clientMenu(*b, i, x.role, nm); });
    }
    if (nb && state != WADA_DESK_RA_LIST_READING && (int)r.size() < total && r.size() < 64) {
      char l[64];
      snprintf(l, sizeof l, TR("Load more (%d of %u)"), (int)r.size(), (unsigned)total);
      wideButton(*list_, UI_ICON_PLUS, l, "")->signal_clicked().connect([] { wadaDeskAdminNeighboursMore(); });
    }
    list_->show_all();
  }
  // raNbTapCb: one of our contacts opens its menu.
  void neighbourTap(Gtk::Widget& at, int meshIdx) {
    if (meshIdx >= 0) {
      std::vector<WadaDeskContact> c(wadaDeskContactCount() + 1);
      const int n = wadaDeskContacts(WADA_DESK_CT_ALL, WADA_DESK_SORT_AZ, false, "", c.data(), (int)c.size(), nullptr);
      for (int i = 0; i < n; ++i)
        if (c[i].mesh_idx == meshIdx) {
          contactMenu(at, c[i], false);
          return;
        }
    }
    if (win()) win()->toast(tr("Not in your contacts"));
  }
  // raAclTapCb: a client's role, or removing it.
  void clientMenu(Gtk::Widget& at, int i, uint8_t role, const std::string& name) {
    const bool known = wadaDeskAdminClientKnown(i);
    std::vector<MenuItem> items;
    MenuItem h;
    h.text = known ? name : name + " \u2014 " + tr("Not in your contacts, so only removing is possible here.");
    h.sensitive = false;
    items.push_back(h);
    static const uint8_t k_role[3] = {3, 2, 1};
    static const char* const k_name[3] = {"Admin", "Read-write", "Read-only"};
    for (int k = 0; k < 3; ++k) {
      MenuItem it;
      it.text = tr(k_name[k]);
      it.radio = role == k_role[k] ? 1 : 0;
      it.sensitive = known;
      it.fn = [i, r = k_role[k]] { wadaDeskAdminSetRole(i, r); };
      items.push_back(it);
    }
    MenuItem sep;
    sep.separator = true;
    items.push_back(sep);
    MenuItem rm;
    rm.text = tr("Remove access");
    rm.fn = [this, i] {
      confirm(*d_, tr("Remove this client's access?"), tr("Remove"), true, [i] { wadaDeskAdminSetRole(i, 0); });
    };
    items.push_back(rm);
    popupMenu(at, items);
  }

  // Settings groups
  void buildIdentity(Gtk::Box& col) {
    Gtk::Box* c = cardBox(col, "Identity");
    fieldRow(*c, WADA_DESK_RA_F_NAME);
    fieldRow(*c, WADA_DESK_RA_F_OWNER);
    Gtk::Box* l = cardBox(col, "Location");
    fieldRow(*l, WADA_DESK_RA_F_LAT);
    fieldRow(*l, WADA_DESK_RA_F_LON);
    button(*l, UI_ICON_CROSSHAIR, "Use my position", [this] {
      confirm(*d_, tr("Set the node's position to this device's position?"), tr("Set"), false, [] {
        if (!wadaDeskAdminUseMyPosition() && win()) win()->toast(tr("This device has no position"));
      });
    });
    note(*l, tr("The position goes out in the node's adverts."));
  }
  void buildAdverts(Gtk::Box& col) {
    fieldCard(col, "Advert intervals", WADA_DESK_RA_F_ADV, WADA_DESK_RA_F_FADV);
    Gtk::Box* c = cardBox(col, "Send now");
    button(*c, UI_ICON_RADIO_TOWER, "Send flood advert", [] { wadaDeskAdminAct("advert"); });
    button(*c, UI_ICON_RADIO, "Send zero-hop advert", [] { wadaDeskAdminAct("advert.zerohop"); });
  }
  void buildAccess(Gtk::Box& col) {
    Gtk::Box* c = cardBox(col, "Passwords");
    fieldRow(*c, WADA_DESK_RA_F_GUESTPW);
    actionRow(*c, UI_ICON_LOCK, tr("Admin password"), tr("Change"))->signal_clicked().connect([this] { adminPassword(); });
    if (room_) fieldRow(*cardBox(col, "Access"), WADA_DESK_RA_F_ALLOWRO);
    go(*cardBox(col, nullptr), UI_ICON_USERS, "Clients", WADA_DESK_RA_CLIENTS);
  }
  void buildRegions(Gtk::Box& col) {
    Gtk::Box* c = cardBox(col, "Regions");
    note(*c, tr("The node's region tree: ^ marks its home region, F that it repeats floods for that region. Edit regions in the Console."));
    text_ = subLabel(*c, "", "f14");
    text_->set_selectable(true);
    textField_ = WADA_DESK_RA_F_REGIONS;
    button(*c, UI_ICON_REFRESH_CW, "Read again", [] { wadaDeskAdminRead(WADA_DESK_RA_F_REGIONS); });
  }
  void buildActions(Gtk::Box& col) {
    Gtk::Box* ck = cardBox(col, "Clock");
    text_ = subLabel(*ck, "", "f14");
    textField_ = WADA_DESK_RA_F_CLOCK;
    char mine[64];
    wadaDeskAdminDeviceClock(mine, sizeof mine);
    subLabel(*ck, tr("This device") + ": " + mine);
    button(*ck, UI_ICON_REFRESH_CW, "Read again", [] { wadaDeskAdminRead(WADA_DESK_RA_F_CLOCK); });
    button(*ck, UI_ICON_TIMER, "Sync clock to this device", [] { wadaDeskAdminAct("clock sync"); });
    note(*ck, tr("A node clock only moves forward: syncing cannot set it back."));

    Gtk::Box* m = cardBox(col, "Mesh");
    auto act = [this](Gtk::Box& card, const char* glyph, const char* name, const char* cmd, const char* ask,
                      const char* yes, bool danger) {
      Gtk::Button* b = actionRow(card, glyph, tr(name), "", false);
      if (danger) addClass(*b, "danger");
      b->signal_clicked().connect([this, cmd, ask, yes] {   // raActCb
        if (ask) confirm(*d_, tr(ask), tr(yes), true, [cmd] { wadaDeskAdminAct(cmd); });
        else wadaDeskAdminAct(cmd);
      });
    };
    act(*m, UI_ICON_RADIO_TOWER, "Send flood advert", "advert", nullptr, nullptr, false);
    act(*m, UI_ICON_RADIO, "Send zero-hop advert", "advert.zerohop", nullptr, nullptr, false);
    if (!room_) act(*m, UI_ICON_RADAR, "Discover neighbours", "discover.neighbors", nullptr, nullptr, false);
    act(*m, UI_ICON_CHART_NO_AXES_COLUMN, "Reset counters", "clear stats", "Reset the node's packet counters?",
        "Reset", false);
    Gtk::Box* dv = cardBox(col, "Device");
    act(*dv, UI_ICON_REFRESH_CW, "Reboot", "reboot",
        "Reboot the node? It is off the air for about 10 s and forgets guest logins.", "Reboot", true);
    act(*dv, UI_ICON_ARROW_UP, "Start firmware update", "start ota",
        "Start a firmware update on the node? It opens its own Wi-Fi access point until it is updated or rebooted, and stops repeating meanwhile.",
        "Start", true);
    note(*dv, tr("Firmware update: the node opens a Wi-Fi access point; join it and upload the new firmware in a browser, as the node's own instructions say."));
    act_ = subLabel(*cardBox(col, "Last reply"), "-");
    act_->set_selectable(true);
  }

  // Radio: the current values, then an editor that goes out only through a confirm.
  void buildRadio(Gtk::Box& col) {
    Gtk::Box* c = cardBox(col, "Current");
    fieldRow(*c, WADA_DESK_RA_F_RADIO);
    fieldRow(*c, WADA_DESK_RA_F_TX);
    button(*c, UI_ICON_REFRESH_CW, "Read again", [] {
      wadaDeskAdminRead(WADA_DESK_RA_F_RADIO);
      wadaDeskAdminRead(WADA_DESK_RA_F_TX);
    });
    Gtk::Box* ed = cardBox(col, "Change radio settings");
    note(*ed, tr("Wrong radio settings can cut this node off: you then reach it only on the new settings, or not at all. Try them first; the node goes back by itself."));
    auto labeled = [&](const char* t, Gtk::Widget& w) {
      auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
      row->pack_start(*label(tr(t), "f14"), true, true);
      row->pack_start(w, false, false);
      ed->pack_start(*row, false, false);
    };
    freq_ = Gtk::manage(new Gtk::Entry());
    freq_->set_width_chars(10);
    freq_->set_max_length(10);
    labeled("Frequency (MHz)", *freq_);
    bw_ = Gtk::manage(new Gtk::ComboBoxText());
    const float* bws = nullptr;
    const int nbw = wadaDeskAdminBandwidths(&bws);
    for (int i = 0; i < nbw; ++i) {
      char b[24];
      snprintf(b, sizeof b, "%g kHz", (double)bws[i]);
      bw_->append(b);
    }
    labeled("Bandwidth", *bw_);
    sf_ = Gtk::manage(new Gtk::ComboBoxText());
    for (int i = 5; i <= 12; ++i) sf_->append("SF" + std::to_string(i));
    labeled("Spreading factor", *sf_);
    cr_ = Gtk::manage(new Gtk::ComboBoxText());
    for (int i = 5; i <= 8; ++i) cr_->append("4/" + std::to_string(i));
    labeled("Coding rate", *cr_);
    float f = 0, b = 0;
    int s = 0, r = 0;
    if (!wadaDeskAdminRadioNow(f, b, s, r)) wadaDeskAdminRadioMine(f, b, s, r);
    radioFill(f, b, s, r);
    button(*ed, UI_ICON_COPY, "Use this device's settings", [this] {
      float f = 0, b = 0;
      int s = 0, r = 0;
      wadaDeskAdminRadioMine(f, b, s, r);
      radioFill(f, b, s, r);
    });
    button(*ed, UI_ICON_TIMER, "Try for 10 minutes", [this] { radioAsk(10); });
    button(*ed, UI_ICON_CHECK, "Save (after a reboot)", [this] { radioAsk(0); }, "dangerbtn");
  }
  void radioFill(float f, float b, int s, int r) {
    char t[24];
    snprintf(t, sizeof t, "%.3f", (double)f);
    freq_->set_text(t);
    const float* bws = nullptr;
    const int nbw = wadaDeskAdminBandwidths(&bws);
    for (int i = 0; i < nbw; ++i)
      if (b > bws[i] - 0.05f && b < bws[i] + 0.05f) bw_->set_active(i);
    if (s >= 5 && s <= 12) sf_->set_active(s - 5);
    if (r >= 5 && r <= 8) cr_->set_active(r - 5);
  }
  static std::string radioText(float f, float b, int s, int r) {
    char t[64];
    snprintf(t, sizeof t, "%.3f MHz, %g kHz, SF%d, CR%d", (double)f, (double)b, s, r);
    return t;
  }
  void radioAsk(int tryMins) {   // raRadioAsk
    const std::string ft = freq_->get_text();
    char* end = nullptr;
    const float f = strtof(ft.c_str(), &end);
    if (ft.empty() || !end || *end || f < 150.0f || f > 2500.0f || bw_->get_active_row_number() < 0) {
      if (win()) win()->toast(tr("Frequency: 150 to 2500 MHz"));
      return;
    }
    const float* bws = nullptr;
    wadaDeskAdminBandwidths(&bws);
    const float b = bws[bw_->get_active_row_number()];
    const int s = 5 + std::max(0, sf_->get_active_row_number());
    const int r = 5 + std::max(0, cr_->get_active_row_number());
    float cf = 0, cb = 0;
    int cs = 0, cc = 0;
    const std::string was = wadaDeskAdminRadioNow(cf, cb, cs, cc) ? radioText(cf, cb, cs, cc) : "?";
    const std::string now = radioText(f, b, s, r);
    char msg[400];
    if (tryMins)
      snprintf(msg, sizeof msg, TR("Try new radio settings for %u minutes?\nNow: %s\nTry: %s\nThe node goes back by itself. Until then you reach it only on the new settings."),
               (unsigned)tryMins, was.c_str(), now.c_str());
    else
      snprintf(msg, sizeof msg, TR("Save new radio settings?\nNow: %s\nNew: %s\nThey apply after a reboot. Wrong values can cut this node off for good."),
               was.c_str(), now.c_str());
    confirm(*d_, msg, tr(tryMins ? "Try" : "Save"), true, [f, b, s, r, tryMins] { wadaDeskAdminRadio(f, b, s, r, tryMins); });
  }

  // raOpenEdit: a field's editor.
  void edit(int f) {
    WadaDeskAdminField fd;
    if (!wadaDeskAdminField(f, fd) || !fd.editable) return;
    auto* d = new Gtk::Dialog(fd.title, *d_, true);
    d->set_default_size(S.z(340), -1);
    Gtk::Box* box = d->get_content_area();
    box->set_spacing(S.sc(8));
    box->set_border_width(S.sc(12));
    if (fd.help[0]) {
      auto* h = label(fd.help, "sub", true);
      h->set_xalign(0);
      box->pack_start(*h, false, false);
    }
    auto pick = std::make_shared<int>(fd.pick);
    Gtk::Entry* entry = nullptr;
    Gtk::TextView* tv = nullptr;
    if (fd.kind == WADA_DESK_RA_K_BOOL || fd.kind == WADA_DESK_RA_K_CHOICE) {
      Gtk::RadioButton::Group g;
      for (int i = 0; i < fd.n_choices; ++i) {
        auto* rb = Gtk::manage(new Gtk::RadioButton(g, fd.choices[i]));
        rb->set_active(i == fd.pick);
        rb->signal_toggled().connect([rb, pick, i] { if (rb->get_active()) *pick = i; });
        box->pack_start(*rb, false, false);
      }
    } else if (f == WADA_DESK_RA_F_OWNER) {
      tv = Gtk::manage(new Gtk::TextView());
      tv->set_wrap_mode(Gtk::WRAP_WORD_CHAR);
      tv->get_buffer()->set_text(utf8(fd.raw));
      tv->set_size_request(-1, S.z(90));
      box->pack_start(*tv, true, true);
    } else {
      entry = Gtk::manage(new Gtk::Entry());
      entry->set_max_length(fd.maxlen);
      entry->set_text(utf8(fd.raw));
      entry->set_visibility(!fd.secret);
      entry->set_activates_default(true);
      if (fd.kind == WADA_DESK_RA_K_INT || fd.kind == WADA_DESK_RA_K_FLOAT) entry->set_input_purpose(Gtk::INPUT_PURPOSE_NUMBER);
      box->pack_start(*entry, false, false);
    }
    d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
    d->add_button(tr("Save"), Gtk::RESPONSE_OK);
    d->set_default_response(Gtk::RESPONSE_OK);
    d->signal_response().connect([d, f, pick, entry, tv](int r) {
      if (r == Gtk::RESPONSE_OK) {
        if (entry || tv) {
          const std::string v = entry ? std::string(entry->get_text()) : std::string(tv->get_buffer()->get_text());
          if (!wadaDeskAdminSetText(f, v.c_str())) return;   // toasted why; the editor stays
        } else if (*pick >= 0) {
          wadaDeskAdminSetPick(f, *pick);
        }
      }
      d->hide();
      Glib::signal_idle().connect_once([d] { delete d; });
    });
    d->show_all();
  }

  // raAdminPwCb: the admin password, typed twice.
  void adminPassword() {
    auto* d = new Gtk::Dialog(tr("Admin password"), *d_, true);
    d->set_default_size(S.z(320), -1);
    Gtk::Box* box = d->get_content_area();
    box->set_spacing(S.sc(8));
    box->set_border_width(S.sc(12));
    box->pack_start(*label(tr("Up to 15 characters"), "sub"), false, false);
    auto field = [&](const char* t) {
      box->pack_start(*label(tr(t), "f14"), false, false);
      auto* e = Gtk::manage(new Gtk::Entry());
      e->set_visibility(false);
      e->set_max_length(15);
      box->pack_start(*e, false, false);
      return e;
    };
    Gtk::Entry* a = field("New password");
    Gtk::Entry* b = field("Again");
    d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
    d->add_button(tr("Save"), Gtk::RESPONSE_OK);
    d->signal_response().connect([this, d, a, b](int r) {
      if (r == Gtk::RESPONSE_OK) {
        const std::string pa = a->get_text(), pb = b->get_text();
        const char* why = pa.empty() ? "Enter a password"
                        : pa != pb ? "The passwords do not match"
                        : pa.find(' ') != std::string::npos ? "No spaces" : nullptr;
        if (why) {
          if (win()) win()->toast(tr(why));
          return;
        }
        confirm(*d_, tr("Change the admin password? If you lose it you can no longer manage this node over the mesh."),
                tr("Change"), true, [pa] { wadaDeskAdminPassword(pa.c_str()); });
      }
      d->hide();
      Glib::signal_idle().connect_once([d] { delete d; });
    });
    d->show_all();
  }

  // raTimerCb / the reply hooks' renders: what changed since the last look.
  void sync() {
    WadaDeskAdmin a;
    wadaDeskAdmin(a);
    if (a.role != role_) {
      const int was = role_;
      role_ = a.role;
      if (role_ >= 0 && (view_ == WADA_DESK_RA_LOGIN || was >= 0)) later([this] { show(WADA_DESK_RA_OVERVIEW); });
      else if (role_ < 0 && view_ != WADA_DESK_RA_LOGIN) later([this] { show(WADA_DESK_RA_LOGIN); });
    }
    if (wadaDeskAdminTakeRebootOffer())
      confirm(*d_, tr("Saved. The node uses the new radio settings after a reboot. Reboot it now?"), tr("Reboot"), true,
              [] { wadaDeskAdminAct("reboot"); });
    if (note_) note_->set_text(utf8(a.note));
    for (int i = 0; i < WADA_DESK_RA_STATS; ++i)
      if (stat_[i]) stat_[i]->set_text(utf8(a.stat[i]));
    if (updated_) updated_->set_text(utf8(a.updated));
    if (owner_ && ownerShown_ != a.owner) {
      ownerShown_ = a.owner;
      owner_->set_text(utf8(a.owner));
      ownerBox_->set_visible(!ownerShown_.empty());
    }
    if (act_) act_->set_text(a.act_result[0] ? utf8(a.act_result) : "-");
    for (auto& r : rows_) {
      WadaDeskAdminField fd;
      if (!wadaDeskAdminField(r.first, fd)) continue;
      r.second->set_text(utf8(fd.text));
      r.second->set_tooltip_text(utf8(fd.text));
      setClass(*r.second, "danger", fd.error);
    }
    if (text_) {
      WadaDeskAdminField fd;
      if (wadaDeskAdminField(textField_, fd)) text_->set_text(utf8(fd.text));
    }
    syncList();
  }

  Gtk::Dialog* d_;
  Gtk::Button* back_;
  Gtk::Label* title_;
  Gtk::ScrolledWindow* scroll_;
  std::string name_;
  bool room_;
  int idx_;
  int role_ = -1;
  uint8_t view_ = WADA_DESK_RA_LOGIN;
  std::vector<std::pair<int, Gtk::Label*>> rows_;
  Gtk::Label* stat_[WADA_DESK_RA_STATS] = {};
  Gtk::Label *updated_ = nullptr, *owner_ = nullptr, *act_ = nullptr, *note_ = nullptr, *text_ = nullptr;
  int textField_ = 0;
  Gtk::Box *ownerBox_ = nullptr, *list_ = nullptr;
  std::string ownerShown_, listSig_;
  Gtk::Entry* freq_ = nullptr;
  Gtk::ComboBoxText *bw_ = nullptr, *sf_ = nullptr, *cr_ = nullptr;
  AdminConsole* console_ = nullptr;
  sigc::connection tick_;
};

// ---- Sightline (openLosModal) ------------------------------------------------------
// The path's cross-section: the terrain (with the earth's bulge), the straight sight
// line between the antennas, and a dot where it blocks or grazes; as losDrawPlot.
class LosChart : public Painted {
public:
  WadaDeskLos los{};

protected:
  int heightFor(int) override { return S.sc(150); }
  void paint(const Cr& cr, int w, int h) override {
    rrect(cr, 0.5, 0.5, w - 1, h - 1, S.z(4));
    color(cr, T.panel);
    cr->fill_preserve();
    color(cr, T.border);
    cr->set_line_width(1);
    cr->stroke();
    const int n = WADA_DESK_LOS_SAMPLES;
    double lo = 1e9, hi = -1e9;
    auto bump = [&](double v) { lo = std::min(lo, v); hi = std::max(hi, v); };
    for (int i = 0; i < n; ++i) bump(los.terrain[i]);
    bump(los.h0);
    bump(los.hN);
    if (hi - lo < 1.0) hi = lo + 1.0;
    const double pad = S.z(6);
    auto X = [&](int i) { return pad + (w - 2 * pad) * i / (n - 1.0); };
    auto Y = [&](double v) { return h - pad - (v - lo) / (hi - lo) * (h - 2 * pad); };
    cr->set_line_width(std::max(1.5, S.z(2) * 1.0));
    cr->set_line_join(Cairo::LINE_JOIN_ROUND);
    cr->set_line_cap(Cairo::LINE_CAP_ROUND);
    for (int i = 0; i < n; ++i) {
      if (i) cr->line_to(X(i), Y(los.terrain[i]));
      else cr->move_to(X(i), Y(los.terrain[i]));
    }
    color(cr, 0x6FBF73);
    cr->stroke();
    cr->move_to(X(0), Y(los.h0));
    cr->line_to(X(n - 1), Y(los.hN));
    color(cr, los.sight_fg);
    cr->stroke();
    if (los.worst >= 0 && los.worst < n) {
      cr->arc(X(los.worst), Y(los.terrain[los.worst]), S.z(3), 0, 2 * M_PI);
      color(cr, 0xD7574E);
      cr->fill();
    }
  }
};

class LosWindow;
LosWindow* s_los = nullptr;

class LosWindow {
public:
  LosWindow() {
    s_los = this;
    WadaDeskLos l;
    wadaDeskLos(l);
    d_ = pageDialog(tr("Sightline") + ": " + utf8(l.name), 420, 360);
    d_->signal_hide().connect([this] {
      tick_.disconnect();
      wadaDeskLosClose();
      if (s_los == this) s_los = nullptr;
      Glib::signal_idle().connect_once([this] { delete this; });
    });
    Gtk::Box* box = d_->get_content_area();
    msg_ = label("", "sub", true);
    msg_->set_xalign(0);
    box->pack_start(*msg_, false, false);
    chart_ = Gtk::manage(new LosChart());
    box->pack_start(*chart_, false, false);

    // Antenna heights under each end of the graph: you on the left, them on the right.
    ants_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(4)));
    auto cluster = [&](bool self, Gtk::Label*& value) {
      auto* minus = Gtk::manage(new Gtk::Button("−"));
      minus->set_tooltip_text(self ? tr("Lower your antenna") : tr("Lower their antenna"));
      minus->signal_clicked().connect([this, self] { antenna(self, -1); });
      value = label("", "f14");
      value->set_width_chars(5);
      auto* plus = Gtk::manage(new Gtk::Button("+"));
      plus->set_tooltip_text(self ? tr("Raise your antenna") : tr("Raise their antenna"));
      plus->signal_clicked().connect([this, self] { antenna(self, 1); });
      auto* c = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(2)));
      c->pack_start(*minus, false, false);
      c->pack_start(*value, false, false);
      c->pack_start(*plus, false, false);
      return c;
    };
    ants_->pack_start(*cluster(true, self_), false, false);
    ants_->pack_end(*cluster(false, peer_), false, false);
    box->pack_start(*ants_, false, false);
    verdict_ = label("", "f14", true);
    verdict_->set_xalign(0);
    verdict_->set_selectable(true);
    box->pack_start(*verdict_, false, false);

    d_->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
    d_->show_all();
    sync(true);
    tick_ = Glib::signal_timeout().connect([this] {
      sync(false);
      return true;
    }, 300);
  }
  void close() { d_->hide(); }

private:
  void antenna(bool self, int delta) {
    wadaDeskLosAntenna(self, delta);
    sync(true);
  }
  void sync(bool force) {
    WadaDeskLos l;
    wadaDeskLos(l);
    if (!force && l.state == state_ && l.attempt == attempt_) return;
    state_ = l.state;
    attempt_ = l.attempt;
    const bool ready = l.state == WADA_DESK_LOS_READY;
    std::string m;
    switch (l.state) {
      case WADA_DESK_LOS_ANALYZING: {
        if (l.attempt >= 2) {
          char b[96];
          snprintf(b, sizeof b, tr("Analyzing terrain…\n(retry %d of 3)").c_str(), l.attempt);
          m = b;
        } else {
          m = tr("Analyzing terrain…");
        }
        break;
      }
      case WADA_DESK_LOS_FAILED:
        m = tr("Couldn't fetch terrain data.\nCheck the connection and the\nelevation server, then\ntry again.");
        break;
      case WADA_DESK_LOS_NO_SELF:
        m = tr("Your location is unknown.\nSet GPS / position in\nSettings → Profile first.");
        break;
      case WADA_DESK_LOS_NO_PEER: m = tr("This contact hasn't shared\na GPS position."); break;
      case WADA_DESK_LOS_NO_WIFI:
        m = tr("Wi-Fi needed to fetch the\nterrain profile for this path.\nConnect in Settings → Wi-Fi.");
        break;
      case WADA_DESK_LOS_BUSY: m = tr("Still analyzing the previous\npath… try again in a moment."); break;
      case WADA_DESK_LOS_NO_WORKER: m = tr("Couldn't start the analyzer.\nTry again."); break;
      default: break;
    }
    // The device's strings wrap for its card; the window wraps for itself.
    for (auto& ch : m)
      if (ch == '\n') ch = ' ';
    msg_->set_text(m);
    msg_->set_visible(!ready);
    chart_->set_visible(ready);
    ants_->set_visible(ready);
    verdict_->set_visible(ready);
    if (!ready) return;
    chart_->los = l;
    chart_->queue_draw();
    self_->set_text(std::to_string(l.ant_self) + "m");
    peer_->set_text(std::to_string(l.ant_peer) + "m");
    verdict_->set_markup("<span foreground=\"" + hex(T.sub) + "\">" + esc(l.where) + "\n" + esc(l.detail) +
                         "</span>\n<b><span foreground=\"" + hex(l.verdict_fg) + "\">" +
                         esc(l.verdict_text) + "</span></b>\n<span foreground=\"" + hex(T.sub) +
                         "\" size=\"small\">" + esc(l.footer) + "</span>");
  }

  Gtk::Dialog* d_;
  Gtk::Label *msg_, *verdict_, *self_ = nullptr, *peer_ = nullptr;
  Gtk::Box* ants_;
  LosChart* chart_;
  int state_ = -1, attempt_ = -1;
  sigc::connection tick_;
};

}  // namespace

void losWindow(int meshIdx) {
  if (!win()) return;
  if (s_los) s_los->close();
  if (!wadaDeskLosStart(meshIdx)) return;
  new LosWindow();
}

void telemetryWindow(int meshIdx) {
  if (!win() || !wadaDeskTelemOpen(meshIdx)) return;
  new TelemWindow(meshIdx);
}

void adminWindow(int meshIdx) {
  if (!win()) return;
  if (s_admin) s_admin->close();
  if (!wadaDeskAdminOpen(meshIdx)) return;
  new AdminWindow();
}

}  // namespace wd
