// SPDX-License-Identifier: GPL-3.0-or-later
// The pages a contact's menu opens beyond the menu itself, as the device's action
// sheet opens them: Telemetry (openTelemetryWindow), Admin (the repeater and room
// console) and Sightline (the line-of-sight analyser).
#include "pages.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>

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

}  // namespace

void telemetryWindow(int meshIdx) {
  if (!win() || !wadaDeskTelemOpen(meshIdx)) return;
  new TelemWindow(meshIdx);
}

}  // namespace wd
