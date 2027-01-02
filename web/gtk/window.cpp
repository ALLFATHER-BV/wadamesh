// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): the main window. The background (the aurora, the picture or
// the plain colour) under everything, the status bar and the tab bar as the LVGL
// screens draw them, the screens between them, the toasts, and the pump that runs
// the app on the GTK main loop.
#include "pages.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <deque>

#include "WebPlatform.h"
#include "i18n.h"
#include "ui_icons.h"
#if defined(WADA_GTK_ZERO)
#include "zero_gps.h"
#include "zero_phone.h"
#endif

namespace wd {

LinkInfo g_link;
static MainWindow* s_win = nullptr;
MainWindow* win() { return s_win; }

// ---- What the screens share ------------------------------------------------------
void Page::clear() {
  // gtkmm's remove() hands even a managed widget back to the caller, so it is freed
  // here (and everything inside it with it), or each rebuild would keep the last.
  for (Gtk::Widget* c : get_children()) {
    remove(*c);
    delete c;
  }
}

void keepScroll(Gtk::ScrolledWindow& sw) {
  auto adj = sw.get_vadjustment();
  const double want = adj->get_value();
  if (want <= 0) return;
  auto conn = std::make_shared<sigc::connection>();
  *conn = adj->signal_changed().connect([adj, want, conn] {
    const double top = std::max(0.0, adj->get_upper() - adj->get_page_size());
    adj->set_value(std::min(want, top));
    if (top >= want) conn->disconnect();
  });
  Glib::signal_timeout().connect_once([conn] { conn->disconnect(); }, 600);
}

Gtk::ScrolledWindow* scroller() {
  auto* sw = Gtk::manage(new Gtk::ScrolledWindow());
  sw->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
  sw->set_shadow_type(Gtk::SHADOW_NONE);
  sw->set_overlay_scrolling(true);
  sw->set_vexpand(true);
  sw->set_hexpand(true);
  return sw;
}

Gtk::Box* headerRow(const std::string& title, Gtk::Box** right) {
  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(6)));
  row->set_size_request(-1, S.sc(28));
  row->set_margin_start(S.z(12));
  row->set_margin_end(S.z(8));
  row->set_margin_top(S.z(2));
  row->set_margin_bottom(S.z(4));
  auto* t = label(title, "title");
  t->set_valign(Gtk::ALIGN_CENTER);
  t->set_ellipsize(Pango::ELLIPSIZE_END);
  row->pack_start(*t, true, true);
  auto* r = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(6)));
  r->set_valign(Gtk::ALIGN_CENTER);
  row->pack_end(*r, false, false);
  if (right) *right = r;
  return row;
}

// The tab bar's height along the bottom or top, and a side rail's width (Settings >
// Display > Navigation bar): TABBAR_BOTTOM_H and TABBAR_RAIL_W (CAP_LARGE_SCREEN).
constexpr int kBarH = 46, kRailW = 56;

const char* batteryGlyph(const WadaDeskBattery& b) {
  return b.charging ? UI_ICON_BATTERY_CHARGING : b.pct >= 70 ? UI_ICON_BATTERY_FULL
       : b.pct >= 30 ? UI_ICON_BATTERY_MEDIUM : UI_ICON_BATTERY_LOW;
}

// ---- The status bar ----------------------------------------------------------------
// As the LVGL one: on Home the node's name (or the city you are in, Settings > GPS >
// City on Home), on the Map its tiles' credit, on Contacts and Settings the unread mail
// (a click goes to Chats), the clock in the middle (not on Home, whose card has it), and
// at the right the battery where there is one, then the signal bars. Transparent: the
// background shows through, and on the Map the map does (its credit and the clock then
// black or off-white, as its tiles need).
class StatusBar : public Painted {
public:
  StatusBar() {
    setClickable(true);
    set_can_focus(false);
    on_click = [this] {
      if (press_x_ < mail_x1_ && win()) win()->showTab(TAB_CHATS);
    };
  }

protected:
  int heightFor(int) override { return std::max(S.sc(22), lineH(*this, f14(SEMI)) + S.z(6)); }

  void paint(const Cr& cr, int w, int h) override {
    const int tab = win() ? win()->tab() : TAB_HOME;
    // Over the map (applyMapChrome): black over light tiles, off-white over dark ones.
    const int over = win() ? win()->chrome() : 0;
    const uint32_t fg = over == 2 ? 0xF0F0F0u : over ? 0x000000u : T.text;
    const uint32_t fgSub = over == 2 ? 0xC8CCD0u : over ? 0x000000u : T.text;
    const double cy = h / 2.0;
    const int pad = S.z(10);
    mail_x1_ = 0;
    if (tab == TAB_HOME) {
      WadaDeskHome home{};
      wadaDeskHome(home);
      if (home.city[0]) {   // inside city limits: the city instead of the node name
        Layout l = layout(*this, utf8(home.city), f12(SEMI), w / 3);
        wd::draw(cr, l, pad, std::round(cy - layoutH(l) / 2.0), T.text);
      } else if (!wadaDeskSetting(WADA_DESK_SET_HIDE_NAME)) {   // Display > Hide device name: left empty
        const char* nm = wadaDeskNodeName();
        Layout l = layout(*this, utf8(nm && nm[0] ? nm : "WADAMESH"), f12(SEMI), w / 3);
        wd::draw(cr, l, pad, std::round(cy - layoutH(l) / 2.0), T.text);
      }
    } else if (tab == TAB_MAP) {   // the attribution the tiles' licences ask for
      const char* credit = wadaDeskMapOption(WADA_DESK_MAP_TOPO) ? "\xC2\xA9 OpenTopoMap" : "\xC2\xA9 OpenStreetMap";
      Layout l = layout(*this, tr(credit), f12(SEMI), w / 3);
      const int x = pad + (over && win()->navPos() == WADA_DESK_NAV_LEFT ? S.z(kRailW) : 0);   // on the map, by a rail
      wd::draw(cr, l, x, std::round(cy - layoutH(l) / 2.0), fg);
    } else if (tab != TAB_CHATS) {
      const int n = wadaDeskUnreadTotal();
      if (n > 0) {
        const int ip = S.icon();
        icon(cr, *this, UI_ICON_MAIL, pad + ip / 2.0, cy, ip, T.text);
        Layout l = layout(*this, std::to_string(n), f14(SEMI));
        const double tx = pad + ip + S.z(5);
        wd::draw(cr, l, tx, std::round(cy - layoutH(l) / 2.0), T.text);
        mail_x1_ = (int)(tx + layoutW(l) + S.z(8));
      }
    }
    if (tab != TAB_HOME) {
      char clk[32] = "";
      const bool set = wadaDeskClock(clk, sizeof clk);
      Layout l = layout(*this, utf8(clk), f12(SEMI));
      wd::draw(cr, l, std::round((w - layoutW(l)) / 2.0), std::round(cy - layoutH(l) / 2.0), set ? fgSub : T.warn);
    }
    // The signal bars: four, 2 px wide, 4..10 px tall, bottom-aligned.
    uint32_t lit = T.glow, unlit = T.secondary_action;
    const int level = wadaDeskSignal(&lit, &unlit);
    const int bw = std::max(2, S.z(2)), gap = std::max(1, S.z(1));
    const double base = std::round(cy + S.z(10) / 2.0);
    double x = w - pad - (4 * bw + 3 * gap);
    WadaDeskBattery bat{};
    wadaDeskBattery(bat);
    if (bat.present) {   // left of the bars: the glyph and its percent
      const int ip = S.icon();
      Layout l = layout(*this, std::to_string(bat.pct) + "%", f12(SEMI));
      const double tx = x - S.z(8) - layoutW(l);
      wd::draw(cr, l, tx, std::round(cy - layoutH(l) / 2.0), fgSub);
      icon(cr, *this, batteryGlyph(bat), tx - S.z(3) - ip / 2.0, cy, ip,
           !bat.charging && bat.pct <= 15 ? T.danger : fgSub);
    }
    for (int i = 0; i < 4; ++i, x += bw + gap) {
      const int bh = S.z(4 + 2 * i);
      rrect(cr, x, base - bh, bw, bh, 1);
      color(cr, i < level ? lit : unlit);
      cr->fill();
    }
  }

  bool on_button_press_event(GdkEventButton* e) override {
    press_x_ = e->x;
    return Painted::on_button_press_event(e);
  }

private:
  double press_x_ = 0;
  int mail_x1_ = 0;
};

// ---- The tab bar -------------------------------------------------------------------
static const char* const kTabIcon[TAB_COUNT] = {UI_ICON_MESSAGE_SQUARE, UI_ICON_USER, UI_ICON_HOUSE, UI_ICON_MAP_PIN,
                                                UI_ICON_SLIDERS_HORIZONTAL};
static std::string tabName(int t) {
  static const char* const names[TAB_COUNT] = {"Chats", "Contacts", "Home", "Map", "Settings"};
  return tr(names[t]);
}

// Where the bar sits (Settings > Display > Navigation bar): along the bottom or the top,
// its mark on the lower edge, or as a rail down a side, its cells stacked and its mark on
// the edge by the screens. Transparent: the background shows through, and over the map
// the map does, in its colours, but a rail stays solid in the theme's (#592).
class TabBar : public Painted {
public:
  TabBar() {
    setClickable(true);
    set_can_focus(false);
    set_has_tooltip(true);
    on_click = [this] {
      MainWindow* w = win();
      if (!w) return;
      const int t = cellAt(press_x_, press_y_);
      // Home tapped on Home: the widgets and the app drawer change places, as on the device.
      if (t == TAB_HOME && w->tab() == TAB_HOME && !w->convOpen()) homeToggleDrawer();
      else w->showTab(t);
    };
    // tabLongPressCb: Home's launcher options, Settings' control centre.
    on_menu = [this](GdkEventButton* ev) {
      const int t = cellAt(press_x_, press_y_);
      if (t == TAB_SETTINGS) {
        controlCentre();
        return;
      }
      if (t != TAB_HOME) return;
      const bool drawer = wadaDeskSetting(WADA_DESK_SET_HOME_DRAWER) != 0;
      const bool large = wadaDeskSetting(WADA_DESK_SET_APP_GRID_LARGE) != 0;
      std::vector<MenuItem> m;
      MenuItem h{tr("Home button opens"), nullptr};
      h.sensitive = false;
      m.push_back(h);
      m.push_back({tr("Widgets"), [] { homeOpensDrawer(false); }, drawer ? 0 : 1});
      m.push_back({tr("App drawer"), [] { homeOpensDrawer(true); }, drawer ? 1 : 0});
      MenuItem sep;
      sep.separator = true;
      m.push_back(sep);
      MenuItem a{tr("App icons"), nullptr};
      a.sensitive = false;
      m.push_back(a);
      m.push_back({tr("Compact"), [] { wadaDeskSetSetting(WADA_DESK_SET_APP_GRID_LARGE, 0); }, large ? 0 : 1});
      m.push_back({tr("Large"), [] { wadaDeskSetSetting(WADA_DESK_SET_APP_GRID_LARGE, 1); }, large ? 1 : 0});
      popupMenu(*this, m, (GdkEvent*)ev);
    };
    signal_query_tooltip().connect([this](int x, int y, bool, const Glib::RefPtr<Gtk::Tooltip>& tip) {
      const int t = cellAt(x, y);
      tip->set_text(tabName(t) + "  (Ctrl+" + std::to_string(t + 1) + ")");
      return true;
    });
  }

  int pos() const { return pos_; }
  bool rail() const { return pos_ == WADA_DESK_NAV_LEFT || pos_ == WADA_DESK_NAV_RIGHT; }
  void setPos(int pos) {
    pos_ = pos;
    set_hexpand(!rail());   // a rail is as wide as it asks, beside the screens
    queue_resize();
  }

protected:
  int heightFor(int) override { return rail() ? 0 : S.z(kBarH); }
  int widthWanted() override { return rail() ? S.z(kRailW) : 0; }

  void paint(const Cr& cr, int w, int h) override {
    const int cur = win() ? win()->tab() : TAB_HOME;
    const bool rail = this->rail();
    const int over = win() && !rail ? win()->chrome() : 0;   // the map's colours under it, as the status bar's
    const double cell = (rail ? h : w) / (double)TAB_COUNT;
    for (int i = 0; i < TAB_COUNT; ++i) {
      const double mid = std::round(cell * i + cell / 2);
      const double cx = rail ? std::round(w / 2.0) : mid, cy = rail ? mid : std::round(h / 2.0);
      uint32_t ink = i == cur ? T.tab_on[i] : T.tab_off[i];
      if (over) ink = over == 2 ? (i == cur ? 0xFFFFFFu : 0xE6EAEEu) : (i == cur ? 0x000000u : 0x101010u);
      icon(cr, *this, kTabIcon[i], cx, cy, S.icon(), ink);
      if (i == cur && (rail || i != TAB_MAP)) {   // the selected tab's mark (not over the map)
        const int iw = S.z(16), ih = std::max(3, S.z(3));
        if (rail)
          rrect(cr, pos_ == WADA_DESK_NAV_LEFT ? w - S.z(5) : S.z(2), cy - iw / 2.0, ih, iw, 1.5);
        else
          rrect(cr, cx - iw / 2.0, h - S.z(5), iw, ih, 1.5);
        color(cr, T.tab_on[i]);
        cr->fill();
      }
    }
    // Chats' unread badge: at the icon's top right; on a rail in its cell's top right
    // corner, or when the cell is taller than the bar, as near the icon as on the bar.
    const int n = wadaDeskUnreadTotal();
    if (n > 0) {
      const std::string s = n > 99 ? "99+" : std::to_string(n);
      const int bh = S.z(16);
      const double bw = std::max<double>(bh, textW(*this, s, font(S.z(11), BOLD)) + 2 * S.z(4));
      const double right = rail ? w - S.z(2) : std::round(cell / 2) + S.z(7) + bw;
      const double top = rail ? std::max(0.0, std::round(cell / 2) - S.z(kBarH) / 2) + S.z(2) : S.z(1);
      pill(cr, *this, s, right, top + bh / 2.0, T.high_contrast ? T.danger : T.glow,
           T.high_contrast ? 0xFFFFFFu : T.on_glow);
    }
  }

  bool on_button_press_event(GdkEventButton* e) override {
    press_x_ = e->x;
    press_y_ = e->y;
    return Painted::on_button_press_event(e);
  }

private:
  int cellAt(double x, double y) const {
    const int len = std::max(1, rail() ? get_allocated_height() : get_allocated_width());
    return std::clamp((int)((rail() ? y : x) * TAB_COUNT / len), 0, TAB_COUNT - 1);
  }

  int pos_ = WADA_DESK_NAV_BOTTOM;
  double press_x_ = 0, press_y_ = 0;
};

// ---- Desktop notifications ---------------------------------------------------------
// Only over D-Bus (Linux): GLib's fallback backends complain without a session bus.
static Glib::RefPtr<Gtk::Application> notifier() {
  if (!s_win) return {};
  auto app = s_win->get_application();
  if (!app || !app->get_dbus_connection()) return {};
  return app;
}
static std::string notifyId(int thread) { return "thread-" + std::to_string(thread); }

// ---- The window ----------------------------------------------------------------------
struct ToastItem {
  std::string text;
  bool alert;
  unsigned ms;
};

struct MainWindow::Impl {
  explicit Impl(MainWindow& win) : w(win) {}

  MainWindow& w;
  Gtk::Overlay overlay;
  Gtk::Box mainBox{Gtk::ORIENTATION_VERTICAL};
  Gtk::Box body{Gtk::ORIENTATION_HORIZONTAL};   // the screens, and a rail beside them
  Gtk::Stack pages;
  StatusBar status;
  TabBar tabbar;
  Page* page[TAB_COUNT] = {};
  ChatsBase* chats = nullptr;   // page[TAB_CHATS]

  Gtk::Revealer toastRev;
  Gtk::Box toastBox;
  Gtk::Label toastLabel;
  std::deque<ToastItem> toastQ;
  bool toastShowing = false;
  std::string toastCur;
  sigc::connection toastTimer;

  // A dropdown's open list (dropList): a layer over the screens, as LVGL raises the list
  // to lv_layer_top (clampDropdownListCb). A click beside the list closes it.
  Gtk::EventBox dropLayer;
  Gtk::Fixed dropFixed;
  Gtk::Widget* dropFrame = nullptr;   // the list shown last, replaced by the next one
  Gtk::Widget* dropOwner = nullptr;   // the dropdown it is for
  sigc::connection dropGone;
  int dropForW = 0, dropForH = 0;     // the window size it was placed for

  bool dropOpen() const { return dropLayer.get_visible(); }
  void closeDrop(bool refocus) {
    if (!dropLayer.get_visible()) return;
    dropGone.disconnect();
    dropLayer.hide();
    Gtk::Widget* o = dropOwner;
    dropOwner = nullptr;
    if (!o) return;
    o->get_style_context()->remove_class("open");
    if (refocus && o->get_mapped()) o->grab_focus();
  }

  // Over everything while the app restarts (restarting): takes every click and scroll.
  Gtk::EventBox busyLayer;

  Cairo::RefPtr<Cairo::ImageSurface> bg;   // the background, or none for the plain colour
  int bgForW = 0, bgForH = 0;
  sigc::connection bgLater, anim;
  const gint64 bgStart = g_get_monotonic_time();

  WadaDeskGens gens{};
  bool gensValid = false, pokeNow = false, fullscreen = false;
  gint64 lastGens = 0, lastTick = 0;

  Page* visible() { return page[w.tab_]; }

  // -- The background
  void makeBg() {
    const int ww = overlay.get_allocated_width(), hh = overlay.get_allocated_height();
    bgForW = ww;
    bgForH = hh;
    bg = Cairo::RefPtr<Cairo::ImageSurface>();
    if (ww <= 1 || hh <= 1 || T.bg_kind > 3 || T.bg_kind == 2) return;   // none, or one colour
    const bool aurora = T.bg_kind <= 1;
    const int sf = std::max(1, w.get_scale_factor());
    // The aurora is soft: a quarter of the size, drawn up smoothly. The picture at full size.
    const int pw = aurora ? std::max(2, (ww + 3) / 4) : ww * sf, ph = aurora ? std::max(2, (hh + 3) / 4) : hh * sf;
    std::vector<uint32_t> px((size_t)pw * ph);
    const float phase = T.bg_kind == 1 ? (float)((g_get_monotonic_time() - bgStart) / 1e6) : 0.f;
    if (!wadaDeskBackground(phase, pw, ph, px.data())) return;
    auto s = Cairo::ImageSurface::create(Cairo::FORMAT_RGB24, pw, ph);
    s->flush();
    unsigned char* d = s->get_data();
    const int stride = s->get_stride();
    for (int y = 0; y < ph; ++y) memcpy(d + (size_t)y * stride, px.data() + (size_t)y * pw, (size_t)pw * 4);
    s->mark_dirty();
    bg = s;
  }

  // Settings > Display > Navigation bar: the tab bar under the screens, over them (under
  // the status bar), or a rail beside them. Live, where LVGL restarts.
  void placeNav() {
    const int pos = (int)wadaDeskSetting(WADA_DESK_SET_NAV_POS);
    if (tabbar.get_parent() && pos == tabbar.pos()) return;
    if (Gtk::Container* p = tabbar.get_parent()) p->remove(tabbar);
    tabbar.setPos(pos);
    if (tabbar.rail()) {
      body.pack_start(tabbar, false, false);
      if (pos == WADA_DESK_NAV_LEFT) body.reorder_child(tabbar, 0);
    } else {
      mainBox.pack_start(tabbar, false, false);
      if (pos == WADA_DESK_NAV_TOP) mainBox.reorder_child(tabbar, 1);
    }
    tabbar.show();
  }

  // Where the map runs on under the bars: the window, or beside a rail, which stays solid.
  Gdk::Rectangle mapArea() {
    const int ww = overlay.get_allocated_width(), hh = overlay.get_allocated_height();
    int x = 0, y = 0;
    if (tabbar.rail() && tabbar.get_visible() && pages.translate_coordinates(overlay, 0, 0, x, y))
      return Gdk::Rectangle(x, 0, pages.get_allocated_width(), hh);
    return Gdk::Rectangle(0, 0, ww, hh);
  }

  bool drawBg(const Cr& cr) {
    const int ww = overlay.get_allocated_width(), hh = overlay.get_allocated_height();
    const Gdk::Rectangle a = mapArea();
    cr->save();
    cr->rectangle(a.get_x(), a.get_y(), a.get_width(), a.get_height());
    cr->clip();
    cr->translate(a.get_x(), a.get_y());
    const bool own = visible()->backdrop(cr, overlay, a);   // the map, under the bars
    cr->restore();
    if (own && a.get_width() >= ww) return false;
    cr->save();
    if (own) {   // down the rail's side only
      cr->set_fill_rule(Cairo::FILL_RULE_EVEN_ODD);
      cr->rectangle(0, 0, ww, hh);
      cr->rectangle(a.get_x(), a.get_y(), a.get_width(), a.get_height());
      cr->clip();
    }
    if (!bg) {
      color(cr, T.bg);
      cr->paint();
    } else {
      cr->rectangle(0, 0, ww, hh);
      cr->clip();
      cr->scale((double)ww / bg->get_width(), (double)hh / bg->get_height());
      auto pat = Cairo::SurfacePattern::create(bg);
      pat->set_filter(Cairo::FILTER_BILINEAR);
      pat->set_extend(Cairo::EXTEND_PAD);
      cr->set_source(pat);
      cr->paint();
    }
    cr->restore();
    return false;
  }

  void sized() {
    const int ww = overlay.get_allocated_width(), hh = overlay.get_allocated_height();
    if (dropOpen() && (ww != dropForW || hh != dropForH)) closeDrop(false);   // placed for the old size
    if (ww == bgForW && hh == bgForH) return;
    if (!bg) {   // nothing to stretch meanwhile
      makeBg();
      return;
    }
    // While the window is being resized the old one is stretched; the new one comes after.
    bgLater.disconnect();
    bgLater = Glib::signal_timeout().connect(
        [this] {
          makeBg();
          overlay.queue_draw();
          return false;
        },
        150);
  }

  void syncAnim() {
    anim.disconnect();
    if (!wadaDeskBackgroundMoves() || T.muted || T.bg_kind != 1) return;
#if defined(WADA_GTK_ZERO)
    const unsigned every = 500;
#else
    const unsigned every = 250;
#endif
    anim = Glib::signal_timeout().connect(
        [this] {
          auto gw = w.get_window();
          if (!w.get_mapped() || (gw && (gw->get_state() & Gdk::WINDOW_STATE_ICONIFIED))) return true;
          if (w.chrome() && !tabbar.rail()) return true;   // the map covers it
          makeBg();
          if (!w.chrome()) {
            overlay.queue_draw();
            return true;
          }
          int x = 0, y = 0;   // but for a rail's side
          if (tabbar.translate_coordinates(overlay, 0, 0, x, y))
            overlay.queue_draw_area(x, 0, tabbar.get_allocated_width(), overlay.get_allocated_height());
          return true;
        },
        every);
  }

  // -- Toasts
  void nextToast() {
    toastTimer.disconnect();
    if (toastQ.empty()) {
      toastRev.set_reveal_child(false);
      toastShowing = false;
      toastCur.clear();
      return;
    }
    const ToastItem t = toastQ.front();
    toastQ.pop_front();
    toastLabel.set_text(t.text);
    setClass(toastBox, "alert", t.alert);
    toastRev.set_reveal_child(true);
    toastShowing = true;
    toastCur = t.text;
    toastTimer = Glib::signal_timeout().connect(
        [this] {
          nextToast();
          return false;
        },
        std::clamp(t.ms, 900u, 8000u));
  }

  // -- The app's news
  void notify(const WadaDeskIncoming& in) {
    const bool active = w.is_active();
    const bool viewing = w.conv_open_ && wadaDeskActiveThread() == in.thread;
    if ((viewing && active) || in.quiet) return;
    if (in.sound && !wadaDeskChime(in.mention, !in.channel)) {
      if (auto d = w.get_display()) d->beep();
    }
    if (active) return;   // the app's own toast says it
    w.set_urgency_hint(true);
    if (auto app = notifier()) {
      const std::string title = utf8(in.title);
      const std::string body = in.sender[0] ? utf8(in.sender) + ": " + utf8(in.text) : utf8(in.text);
      auto n = Gio::Notification::create(title.empty() ? std::string("WADAMESH") : title);
      n->set_body(body);
      n->set_default_action("app.open-thread", (gint32)in.thread);
      if (in.mention || !in.channel) n->set_priority(Gio::NOTIFICATION_PRIORITY_HIGH);
      app->send_notification(notifyId(in.thread), n);
    }
  }

  void rebuild() {
    refresh();
    placeNav();
    status.queue_resize();
    tabbar.queue_resize();
    for (Page* p : page) p->build();
    visible()->update(gens, true);
    makeBg();
    syncAnim();
    w.queue_draw();
  }

  void checkGens() {
    WadaDeskGens g{};
    wadaDeskGens(g);
    if (!gensValid || g.theme != gens.theme) {
      gens = g;
      gensValid = true;
      rebuild();
      return;
    }
    const bool threads = g.threads != gens.threads, timeline = g.timeline != gens.timeline,
               contacts = g.contacts != gens.contacts;
    gens = g;
    if (!threads && !timeline && !contacts) return;
    if (threads) w.barsChanged();
    // Viewing is reading, as on the device; the mark only moves the thread list on.
    if (timeline && w.conv_open_ && w.is_active()) wadaDeskMarkActiveRead();
    visible()->update(g, false);
  }

  bool pump() {
#if defined(WADA_GTK_ZERO)
    zeroGpsPoll();
    wadaZeroPhoneLinkPoll();
#endif
    wadaBoardStep();
    wadaDeskTick();
    char text[256];
    uint32_t ms = 0;
    bool subtle = false;
    while (wadaDeskTakeAlert(text, sizeof text, &ms, &subtle)) w.toast(utf8(text), !subtle, ms ? ms : 2200);
    WadaDeskIncoming in{};
    while (wadaDeskTakeIncoming(in)) notify(in);
    WadaDeskLogin login{};
    if (wadaDeskTakeLogin(login)) roomLogin(login);
    char trace[512];
    if (wadaDeskTakeTraceRoute(trace, sizeof trace)) traceRouteResult(trace);
    const int open = wadaDeskTakeOpenThread();
    if (open >= 0) w.openThread(open);
    const gint64 now = g_get_monotonic_time();
    if (pokeNow || now - lastGens >= 250000) {
      pokeNow = false;
      lastGens = now;
      checkGens();
    }
    if (now - lastTick >= 1000000) {
      lastTick = now;
      status.queue_draw();
      visible()->tick();
    }
    return true;
  }
};

MainWindow::MainWindow() : m_(new Impl(*this)) {
  s_win = this;
  addClass(*this, "wd-main");
  set_title("WADAMESH");
  set_default_size(S.z(1024), S.z(640));
  set_size_request(640, 400);

  Impl& m = *m_;
  m.mainBox.pack_start(m.status, false, false);
  m.pages.set_transition_type(Gtk::STACK_TRANSITION_TYPE_NONE);
  m.pages.set_vexpand(true);
  m.body.pack_start(m.pages, true, true);
  m.mainBox.pack_start(m.body, true, true);
  m.placeNav();
  m.page[TAB_CHATS] = m.chats = makeChats();
  m.page[TAB_CONTACTS] = makeContacts();
  m.page[TAB_HOME] = makeHome();
  m.page[TAB_MAP] = makeMap();
  m.page[TAB_SETTINGS] = makeSettings();
  for (int i = 0; i < TAB_COUNT; ++i) m.pages.add(*m.page[i], "tab" + std::to_string(i));

  m.toastLabel.set_line_wrap(true);
  m.toastLabel.set_max_width_chars(48);
  m.toastLabel.set_justify(Gtk::JUSTIFY_CENTER);
  m.toastBox.add(m.toastLabel);
  addClass(m.toastBox, "toast");
  m.toastRev.add(m.toastBox);
  m.toastRev.set_transition_type(Gtk::REVEALER_TRANSITION_TYPE_CROSSFADE);
  m.toastRev.set_transition_duration(150);
  m.toastRev.set_halign(Gtk::ALIGN_CENTER);
  m.toastRev.set_valign(Gtk::ALIGN_END);

  m.overlay.add(m.mainBox);
  m.dropLayer.set_visible_window(false);
  m.dropLayer.set_no_show_all(true);
  m.dropLayer.add(m.dropFixed);
  m.dropFixed.show();
  m.dropLayer.signal_button_press_event().connect([&m](GdkEventButton* e) {
    // From inside the list: its own. On the layer: in the list's edge, nothing; beside it,
    // the list closes. (Bubbled from the list's windows, e->x/y are theirs, not the layer's.)
    GtkWidget* hit = gtk_get_event_widget(reinterpret_cast<GdkEvent*>(e));
    if (m.dropFrame) {
      GtkWidget* f = GTK_WIDGET(m.dropFrame->gobj());
      if (hit && hit != GTK_WIDGET(m.dropLayer.gobj()) && (hit == f || gtk_widget_is_ancestor(hit, f)))
        return false;
      int fx = 0, fy = 0;
      m.dropFrame->translate_coordinates(m.dropLayer, 0, 0, fx, fy);
      if (hit == GTK_WIDGET(m.dropLayer.gobj()) && e->x >= fx && e->y >= fy &&
          e->x < fx + m.dropFrame->get_allocated_width() && e->y < fy + m.dropFrame->get_allocated_height())
        return true;
    }
    m.closeDrop(true);
    return true;
  });
  m.overlay.add_overlay(m.dropLayer);
  m.busyLayer.set_visible_window(false);
  m.busyLayer.set_no_show_all(true);
  m.busyLayer.add_events(Gdk::BUTTON_PRESS_MASK | Gdk::BUTTON_RELEASE_MASK | Gdk::SCROLL_MASK |
                         Gdk::SMOOTH_SCROLL_MASK);
  m.busyLayer.signal_event().connect([](GdkEvent*) { return true; });
  m.overlay.add_overlay(m.busyLayer);
  addPassThrough(m.overlay, m.toastRev);
  m.overlay.signal_draw().connect(sigc::mem_fun(m, &Impl::drawBg), false);
  add(m.overlay);

  signal_window_state_event().connect([this](GdkEventWindowState* e) {
    m_->fullscreen = (e->new_window_state & GDK_WINDOW_STATE_FULLSCREEN) != 0;
    return false;
  });
  property_is_active().signal_changed().connect([this] {
    if (!is_active()) return;
    set_urgency_hint(false);
    if (conv_open_) {
      wadaDeskMarkActiveRead();
      if (auto app = notifier()) app->withdraw_notification(notifyId(wadaDeskActiveThread()));
      poke();
    }
  });

  m.checkGens();   // builds every screen in the theme as it stands
  show_all();
  showTab(TAB_HOME);
  m.pump();
  Glib::signal_timeout().connect(sigc::mem_fun(m, &Impl::pump), 10);
}

MainWindow::~MainWindow() {
  m_->closeDrop(false);   // before its dropdown goes with the screens
  m_->toastTimer.disconnect();
  m_->bgLater.disconnect();
  m_->anim.disconnect();
  delete m_;
  if (s_win == this) s_win = nullptr;
}

void MainWindow::on_size_allocate(Gtk::Allocation& a) {
  Gtk::ApplicationWindow::on_size_allocate(a);
  // Beside a rail, even while an open chat hides it: what shows must not decide the layout.
  Split::available(m_->overlay.get_allocated_width() - (m_->tabbar.rail() ? S.z(kRailW) : 0));
  m_->sized();
}

void MainWindow::switchTab(int t) {
  if (tab_ == TAB_MAP && t != TAB_MAP) wadaDeskRouteClear();   // goToTab drops the replay
  if (tab_ != t) m_->page[tab_]->left();
  tab_ = t;
  m_->pages.set_visible_child(*m_->page[t]);
  m_->page[t]->update(m_->gens, false);
  m_->page[t]->shown();
  barsChanged();
}

void MainWindow::showTab(int t) {
  if (t < 0 || t >= TAB_COUNT) return;
  if (conv_open_) {
    if (t != TAB_CHATS) {
      const int idx = Split::narrow() ? -1 : wadaDeskActiveThread();
      char name[WADA_DESK_NAME] = "", shown[WADA_DESK_SHOWN] = "";
      bool channel = false;
      if (idx >= 0 && wadaDeskThreadName(idx, &channel, name, sizeof name, shown, sizeof shown)) {
        resume_ = idx;
        resume_name_ = std::string(channel ? "#" : "@") + name;
      }
      endConv();
    } else if (Split::narrow()) {
      endConv();   // Chats again: its list
    } else {
      return;      // the list is there beside it
    }
  }
  switchTab(t);
  if (t != TAB_CHATS || resume_ < 0) return;
  const int idx = resume_;
  resume_ = -1;
  char name[WADA_DESK_NAME] = "", shown[WADA_DESK_SHOWN] = "";
  bool channel = false;
  if (!Split::narrow() && wadaDeskThreadName(idx, &channel, name, sizeof name, shown, sizeof shown) &&
      resume_name_ == std::string(channel ? "#" : "@") + name)   // the slot may be another chat's now
    openThread(idx);
}

void MainWindow::openThread(int idx) {
  if (idx < 0) return;
  if (!conv_open_ || wadaDeskActiveThread() != idx) {
    if (conv_open_) wadaDeskCloseThread();   // the one open now is read
    wadaDeskOpenThread(idx);
  }
  showConv();
}

void MainWindow::openThreadFromNotification(int idx) {
  present();
  openThread(idx);
}

void MainWindow::showConv() {
  const int idx = wadaDeskActiveThread();
  if (idx < 0) {
    if (conv_open_) closeConv();
    return;
  }
  conv_from_ = tab_;
  resume_ = -1;
  const bool again = conv_open_ && conv_idx_ == idx;
  conv_open_ = true;
  conv_idx_ = idx;
  if (tab_ != TAB_CHATS) switchTab(TAB_CHATS);
  m_->chats->convOpened(again);
  if (auto app = notifier()) app->withdraw_notification(notifyId(idx));
  barsChanged();
  poke();
}

void MainWindow::endConv() {
  conv_open_ = false;
  wadaDeskCloseThread();
  m_->chats->convClosed();
  poke();
}

void MainWindow::closeConv() {
  if (!conv_open_) return;
  endConv();
  switchTab(conv_from_);
}

void MainWindow::toast(const std::string& text, bool alert, unsigned ms) {
  if (text.empty()) return;
  Impl& m = *m_;
  if (!m.toastQ.empty() && m.toastQ.back().text == text) return;   // said already
  if (m.toastShowing && m.toastQ.empty() && m.toastCur == text) {   // again: keep it up
    m.toastTimer.disconnect();
    m.toastTimer = Glib::signal_timeout().connect(
        [this] {
          m_->nextToast();
          return false;
        },
        std::clamp(ms, 900u, 8000u));
    return;
  }
  if (m.toastQ.size() >= 4) m.toastQ.pop_front();
  m.toastQ.push_back({text, alert, ms});
  if (!m.toastShowing) m.nextToast();
}

void MainWindow::poke() { m_->pokeNow = true; }

void MainWindow::restarting() {
  restarting_ = true;
  m_->closeDrop(false);
  m_->busyLayer.show();
  if (auto gw = get_window()) gw->set_cursor(Gdk::Cursor::create(get_display(), "wait"));
}

void MainWindow::barsChanged() {
  const bool bars = !conv_open_ || !Split::narrow();   // a narrow window's chat has it all
  m_->status.set_visible(bars);
  m_->tabbar.set_visible(bars);
  m_->status.queue_draw();
  m_->tabbar.queue_draw();
}

int MainWindow::chrome() const { return m_->page[tab_]->chrome(); }

int MainWindow::navPos() const { return m_->tabbar.pos(); }

void MainWindow::dropList(Gtk::Widget& at, const std::vector<std::string>& opts, int cur, bool onPanel, bool big,
                          const sigc::slot<void, int>& pick) {
  Impl& m = *m_;
  m.closeDrop(false);
  if (opts.empty() || !at.get_mapped()) return;
  if (m.dropFrame) {
    m.dropFixed.remove(*m.dropFrame);
    delete m.dropFrame;
    m.dropFrame = nullptr;
  }
  auto* frame = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL));
  addClass(*frame, onPanel ? "ddlist onpanel" : "ddlist");
  auto* sw = Gtk::manage(new Gtk::ScrolledWindow());
  sw->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
  auto* list = Gtk::manage(new Gtk::ListBox());
  list->set_selection_mode(Gtk::SELECTION_NONE);
  list->set_focus_vadjustment(sw->get_vadjustment());
  // At its ends Up/Down stay in the list (unhandled, GtkListBox moves the focus on)
  g_signal_connect(list->gobj(), "keynav-failed",
                   G_CALLBACK(+[](GtkWidget*, GtkDirectionType, gpointer) -> gboolean { return TRUE; }), nullptr);
  Gtk::ListBoxRow* picked = nullptr;
  for (size_t i = 0; i < opts.size(); ++i) {
    auto* row = Gtk::manage(new Gtk::ListBoxRow());
    auto* l = label(opts[i], big ? "f14" : nullptr);
    l->set_xalign(0);
    l->set_ellipsize(Pango::ELLIPSIZE_END);
    row->add(*l);
    if ((int)i == cur) {
      addClass(*row, "picked");
      picked = row;
    }
    list->append(*row);
  }
  list->signal_row_activated().connect([this, pick](Gtk::ListBoxRow* r) {
    const int i = r->get_index();
    m_->closeDrop(true);
    pick(i);   // nothing, should the dropdown have gone
  });
  sw->add(*list);
  frame->pack_start(*sw, true, true);
  m.dropFixed.put(*frame, 0, 0);
  m.dropFrame = frame;
  frame->show_all();

  // lv_dropdown_open: under the dropdown, unless the list does not fit there and there
  // is more room over it; no taller than the room, nor than the theme's LV_DPI_DEF * 2.
  // Then clampDropdownListCb: never over the bar (here, whatever the page keeps in view
  // above its scrolling part), never off the bottom.
  int bx = 0, by = 0, top = 0;
  at.translate_coordinates(m.overlay, 0, 0, bx, by);
  for (Gtk::Widget* p = at.get_parent(); p; p = p->get_parent())
    if (dynamic_cast<Gtk::ScrolledWindow*>(p)) {
      int sx = 0;
      p->translate_coordinates(m.overlay, 0, 0, sx, top);
      break;
    }
  const int bw = at.get_allocated_width(), bh = at.get_allocated_height();
  const int bottom = m.overlay.get_allocated_height();
  auto ctx = frame->get_style_context();
  const Gtk::Border pad = ctx->get_padding(ctx->get_state()), edge = ctx->get_border(ctx->get_state());
  const int chromeW = pad.get_left() + pad.get_right() + edge.get_left() + edge.get_right();
  const int chromeH = pad.get_top() + pad.get_bottom() + edge.get_top() + edge.get_bottom();
  int lmin = 0, lnat = 0, rmin = 0, rnat = 0;
  list->get_preferred_height_for_width(std::max(1, bw - chromeW), lmin, lnat);
  list->get_row_at_index(0)->get_preferred_height(rmin, rnat);
  const int fit = lnat + chromeH, below = bottom - (by + bh), above = by - top;
  bool up = false;
  int h = fit;
  if (by + bh + fit > bottom) {
    up = above > below;
    h = up ? above : below;
  }
  h = std::min({h, fit, S.z(260)});
  h = std::max(h, std::min(fit, rnat + chromeH));   // a row at least, over the dropdown if need be
  const int y = std::clamp(up ? by - h : by + bh, top, std::max(top, bottom - h));
  sw->set_size_request(-1, h - chromeH);
  frame->set_size_request(bw, -1);
  m.dropFixed.move(*frame, bx, y);

  // position_to_selected: the picked option first in view.
  if (picked) {
    auto once = std::make_shared<sigc::connection>();
    *once = list->signal_size_allocate().connect([once, list, picked, sw](Gtk::Allocation&) {
      once->disconnect();
      int rx = 0, ry = 0;
      picked->translate_coordinates(*list, 0, 0, rx, ry);
      sw->get_vadjustment()->set_value(ry);
    });
  }
  m.dropOwner = &at;
  at.get_style_context()->add_class("open");   // lit as focused while open, as LVGL's stays
  m.dropGone = at.signal_unmap().connect([&m] { m.closeDrop(false); });   // its page went
  m.dropForW = m.overlay.get_allocated_width();
  m.dropForH = bottom;
  m.dropLayer.show();
  if (picked) picked->grab_focus();
  else if (Gtk::ListBoxRow* r = list->get_row_at_index(0)) r->grab_focus();
}

bool MainWindow::on_key_press_event(GdkEventKey* e) {
  if (restarting_) return true;
  const guint mods = e->state & gtk_accelerator_get_default_mod_mask();
  // An open dropdown list has the keys: Esc closes it, Tab closes it and goes on from the
  // dropdown (LVGL closes it as the dropdown loses focus), the rest are its own.
  if (m_->dropOpen()) {
    if (e->keyval == GDK_KEY_Escape) {
      m_->closeDrop(true);
      return true;
    }
    if (e->keyval == GDK_KEY_Tab || e->keyval == GDK_KEY_ISO_Left_Tab || e->keyval == GDK_KEY_KP_Tab)
      m_->closeDrop(true);
    Gtk::ApplicationWindow::on_key_press_event(e);
    return true;
  }
  if (cmdKey(e->state)) {
    if (e->keyval >= GDK_KEY_1 && e->keyval <= GDK_KEY_5) {
      showTab((int)(e->keyval - GDK_KEY_1));
      return true;
    }
    if (e->keyval == GDK_KEY_comma) {
      showTab(TAB_SETTINGS);
      return true;
    }
    if (e->keyval == GDK_KEY_q || e->keyval == GDK_KEY_Q) {
      if (auto app = get_application()) app->quit();
      return true;
    }
  }
  if (e->keyval == GDK_KEY_F11 && !mods) {
    if (m_->fullscreen) unfullscreen();
    else                fullscreen();
    return true;
  }
  if (m_->page[tab_]->key(e)) return true;
  if (Gtk::ApplicationWindow::on_key_press_event(e)) return true;
  if (e->keyval == GDK_KEY_Escape && !mods) {
    if (m_->page[tab_]->back()) return true;
    if (!conv_open_) return false;
    closeConv();
    return true;
  }
  return false;
}

}  // namespace wd
