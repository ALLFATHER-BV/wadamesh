// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): the Map, drawn as UITask.cpp's map tab draws it
// (renderMapMarkers, refreshMapInfoLabel, makeMapTab): the contacts that share a
// position as dots over the map's ground, this node's marker, the link lines and the
// corner read-outs, with the button column down the right. A drag pans, the wheel
// zooms about the pointer, a click on a dot opens the contact's sheet (a picker
// first when several sit under it). The view and the options are the LVGL map's.
#include "pages.h"

#include <strings.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>

#include "i18n.h"
#include "ui_icons.h"

namespace wd {

namespace {

// The LV_SYMBOL_* glyphs the LVGL map uses, as the icon font has them (lucide).
const char* const ICON_NAV = "\xEE\x84\xA3";       // U+E123 navigation (LV_SYMBOL_GPS)
const char* const ICON_LIST = "\xEE\x84\x86";      // U+E106 list (LV_SYMBOL_LIST)
const char* const ICON_LOOP = "\xEE\x85\x86";      // U+E146 repeat (LV_SYMBOL_LOOP)
const char* const ICON_SHUFFLE = "\xEE\x85\x9E";   // U+E15E shuffle (LV_SYMBOL_SHUFFLE)

// The map's own colours: the same over any theme, as they are over the tiles.
constexpr uint32_t DOT_REPEATER = 0x4DA8FF, DOT_ROOM = 0xC9A24A, DOT_PEER = 0xFF6F4D;
constexpr uint32_t CHIP_BG = 0x101418, LINK_COL = 0x6FA8DA;

// latLonToWorldPx and worldPxToLatLon: Web Mercator, 256-px tiles.
void toWorld(double lat, double lon, int z, double& wx, double& wy) {
  const double n = 256.0 * std::ldexp(1.0, z);
  const double s = std::clamp(std::sin(lat * M_PI / 180.0), -0.9999, 0.9999);
  wx = (lon + 180.0) / 360.0 * n;
  wy = (0.5 - std::log((1 + s) / (1 - s)) / (4 * M_PI)) * n;
}
void fromWorld(double wx, double wy, int z, double& lat, double& lon) {
  const double n = 256.0 * std::ldexp(1.0, z);
  lon = wx / n * 360.0 - 180.0;
  lat = std::atan(std::sinh(M_PI * (1 - 2 * wy / n))) * 180.0 / M_PI;
}

const char* typeGlyph(uint8_t type, const char* other) {
  return type == WADA_DESK_TYPE_REPEATER ? UI_ICON_ZAP : type == WADA_DESK_TYPE_ROOM ? ICON_LOOP : other;
}

std::string iconMarkup(const char* glyph, const std::string& text) {
  return std::string("<span font_family=\"lucide\" font_weight=\"normal\">") + glyph + "</span>  " + esc(text);
}

// A row of the on-map list (mapContactsFillList): the icon and the name, how far and
// when it was heard on the right, the position under them.
class OnMapRow : public Painted {
public:
  WadaDeskMapNode n{};
  OnMapRow() { setClickable(true); }

protected:
  int heightFor(int) override { return std::max(S.sc(46), lineH(*this, f14()) + lineH(*this, f12()) + S.z(10)); }
  void paint(const Cr& cr, int w, int h) override {
    rrect(cr, 0, 0, w, h, S.sc(8));
    color(cr, pressed() ? T.control_pressed : T.control);
    cr->fill();
    if (hovered() && !pressed()) {
      rrect(cr, 0, 0, w, h, S.sc(8));
      color(cr, T.text, 0.06);
      cr->fill();
    }
    const int pad = S.z(8), top = S.z(5);
    const std::string age = utf8(n.age_text);
    Layout ml = layout(*this, n.dist[0] ? utf8(n.dist) + " \xC2\xB7 " + age : age, f12());
    wd::draw(cr, ml, w - pad - layoutW(ml), S.z(6), T.sub);
    const int ipx = S.icon();
    icon(cr, *this, typeGlyph(n.type, ICON_NAV), pad + ipx / 2.0, top + lineH(*this, f14()) / 2.0, ipx, T.text);
    const int nx = pad + ipx + S.z(8);
    Layout nl = layout(*this, n.name[0] ? utf8(n.name) : std::string("(unnamed)"), f14(),
                       std::max(S.z(40), w - nx - pad - layoutW(ml) - S.z(8)));
    wd::draw(cr, nl, nx, top, T.text);
    char co[40];
    snprintf(co, sizeof co, "%.5f, %.5f", n.lat, n.lon);
    Layout cl = layout(*this, co, f12());
    wd::draw(cr, cl, pad, h - S.z(4) - layoutH(cl), T.sub);
  }
};

class MapPage : public Page {
public:
  void build() override {
    clear();
    // The list's popover went with the old list button.
    pop_ = nullptr;
    popList_ = nullptr;
    popSw_ = nullptr;
    popEmpty_ = nullptr;
    sortChip_ = nullptr;
    press_ = dragging_ = false;
    cursor_.clear();
    readOptions();
    wadaDeskMapView(v_);

    auto* ov = Gtk::manage(new Gtk::Overlay());
    canvas_ = Gtk::manage(new Gtk::DrawingArea());
    canvas_->set_hexpand(true);
    canvas_->set_vexpand(true);
    canvas_->set_can_focus(true);
    canvas_->set_has_tooltip(true);
    canvas_->add_events(Gdk::BUTTON_PRESS_MASK | Gdk::BUTTON_RELEASE_MASK | Gdk::POINTER_MOTION_MASK |
                        Gdk::SCROLL_MASK | Gdk::SMOOTH_SCROLL_MASK | Gdk::LEAVE_NOTIFY_MASK);
    canvas_->signal_draw().connect(sigc::mem_fun(*this, &MapPage::onDraw));
    canvas_->signal_button_press_event().connect(sigc::mem_fun(*this, &MapPage::onPress));
    canvas_->signal_button_release_event().connect(sigc::mem_fun(*this, &MapPage::onRelease));
    canvas_->signal_motion_notify_event().connect(sigc::mem_fun(*this, &MapPage::onMotion));
    canvas_->signal_scroll_event().connect(sigc::mem_fun(*this, &MapPage::onScroll));
    canvas_->signal_leave_notify_event().connect([this](GdkEventCrossing*) {
      if (!press_) setCursor(nullptr);
      return false;
    });
    canvas_->signal_query_tooltip().connect(sigc::mem_fun(*this, &MapPage::onTooltip));
    ov->add(*canvas_);

    // The column down the right edge (mapZoomControlsApply): the options, the zoom
    // (the slider's toggle, or + and -), back to my position, the list, follow me.
    auto* col = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(4)));
    col->set_halign(Gtk::ALIGN_END);
    col->set_valign(Gtk::ALIGN_START);
    col->set_margin_top(S.sc(4));
    col->set_margin_end(S.sc(4));
    gear_ = mapButton(UI_ICON_SETTINGS, true, tr("Map options"));
    zoomTog_ = mapButton("+/-", false, tr("Zoom"));
    plus_ = mapButton("+", false, tr("Zoom in"));
    minus_ = mapButton("-", false, tr("Zoom out"));
    recenter_ = mapButton(ICON_NAV, true, tr("Back to my position"));
    listBtn_ = mapButton(ICON_LIST, true, tr("Contacts on the map"));
    followBtn_ = mapButton(UI_ICON_REFRESH_CW, true, tr("Follow me"));
    for (Gtk::Button* b : {gear_, zoomTog_, plus_, minus_, recenter_, listBtn_, followBtn_})
      col->pack_start(*b, false, false);
    gear_->signal_clicked().connect([this] { optionsMenu(); });
    zoomTog_->signal_clicked().connect([this] {
      sliderOpen_ = !sliderOpen_;
      applyZoomControls();
    });
    plus_->signal_clicked().connect([this] { zoomStep(true); });
    minus_->signal_clicked().connect([this] { zoomStep(false); });
    recenter_->signal_clicked().connect([this] { recenter(); });
    listBtn_->signal_clicked().connect([this] { openList(); });
    followBtn_->signal_clicked().connect([this] { toggleFollow(); });
    ov->add_overlay(*col);

    // The zoom slider, over the map's foot, clear of the read-outs.
    scale_ = Gtk::manage(new Gtk::Scale(Gtk::ORIENTATION_HORIZONTAL));
    addClass(*scale_, "mapzoom");
    scale_->set_range(WADA_DESK_MAP_ZOOM_MIN, WADA_DESK_MAP_ZOOM_MAX);
    scale_->set_increments(1, 1);
    scale_->set_digits(0);
    scale_->set_round_digits(0);
    scale_->set_draw_value(false);
    scale_->set_valign(Gtk::ALIGN_END);
    scale_->set_margin_start(S.z(12));
    scale_->set_margin_end(S.z(12));
    scale_->set_margin_bottom(lineH(*scale_, f12()) + S.z(12));
    scale_->set_no_show_all(true);
    scale_->signal_value_changed().connect([this] {
      if (syncing_) return;
      zoomTo((int)std::lround(scale_->get_value()));
    });
    ov->add_overlay(*scale_);

    pack_start(*ov, true, true);
    show_all();
    applyZoomControls();
    setClass(*followBtn_, "on", follow_);
    syncSlider();
    refreshNodes();
  }

  void update(const WadaDeskGens& g, bool force) override {
    if (!force && valid_ && g.contacts == gen_) return;
    gen_ = g.contacts;
    valid_ = true;
    refreshNodes();
    if (canvas_) canvas_->queue_draw();
    if (pop_ && pop_->get_visible()) fillList();
  }

  void shown() override {
    readOptions();
    wadaDeskMapView(v_);   // a contact's "Show on map" may have moved it
    applyZoomControls();
    syncSlider();
    refreshNodes();
    if (canvas_) canvas_->queue_draw();
  }

  void tick() override {
    double la = 0, lo = 0;
    const bool have = wadaDeskSelfPosition(&la, &lo);
    if (!centreSet() && have) {   // this node's first fix: the map's first look
      wadaDeskMapView(v_);
      reanchor();
      syncSlider();
      refreshNodes();
      canvas_->queue_draw();
    }
    // mapAutoFollowTick: back on this node when it moved (or the view was panned away).
    if (follow_ && have && !press_ && (std::fabs(la - v_.lat) >= 5e-5 || std::fabs(lo - v_.lon) >= 5e-5)) {
      v_.lat = la;
      v_.lon = lo;
      commit();
    }
    if (have != selfHad_ || la != selfLat_ || lo != selfLon_) {   // the marker, the read-out, the distances
      selfHad_ = have;
      selfLat_ = la;
      selfLon_ = lo;
      refreshNodes();
      canvas_->queue_draw();
    }
  }

  bool back() override {
    if (!scale_ || !scale_->get_visible()) return false;
    sliderOpen_ = false;
    applyZoomControls();
    return true;
  }

  bool key(GdkEventKey* e) override {
    if (!canvas_ || (pop_ && pop_->get_visible())) return false;
    const guint mods = e->state & gtk_accelerator_get_default_mod_mask() & ~GDK_SHIFT_MASK;
    if (mods) return false;
    switch (e->keyval) {
      case GDK_KEY_plus: case GDK_KEY_equal: case GDK_KEY_KP_Add:
        zoomStep(true);
        return true;
      case GDK_KEY_minus: case GDK_KEY_KP_Subtract:
        zoomStep(false);
        return true;
      default: break;
    }
    if (scale_->has_focus()) return false;   // the slider's own arrows
    switch (e->keyval) {
      case GDK_KEY_Up: case GDK_KEY_KP_Up:       return nudge(0, -1);
      case GDK_KEY_Down: case GDK_KEY_KP_Down:   return nudge(0, 1);
      case GDK_KEY_Left: case GDK_KEY_KP_Left:   return nudge(-1, 0);
      case GDK_KEY_Right: case GDK_KEY_KP_Right: return nudge(1, 0);
      default: return false;
    }
  }

private:
  struct Hit { int mesh_idx; double x, y; int node; };   // mesh_idx -1: this node

  Gtk::DrawingArea* canvas_ = nullptr;
  Gtk::Button *gear_ = nullptr, *zoomTog_ = nullptr, *plus_ = nullptr, *minus_ = nullptr, *recenter_ = nullptr,
              *listBtn_ = nullptr, *followBtn_ = nullptr;
  Gtk::Scale* scale_ = nullptr;
  WadaDeskMapView v_{};
  std::array<uint32_t, WADA_DESK_MAP_OPTIONS> opt_{};
  std::vector<WadaDeskMapNode> nodes_;
  int nodeN_ = 0, positioned_ = 0, wanted_ = 0, drawn_ = 0;
  std::vector<Hit> hits_;   // the markers as last drawn: what a click or a tooltip finds
  bool valid_ = false, follow_ = false, sliderOpen_ = false, syncing_ = false;
  uint32_t gen_ = 0;
  bool selfHad_ = false;
  double selfLat_ = 0, selfLon_ = 0;
  // A press on the map: a click, or (past 6 px) a drag
  bool press_ = false, dragging_ = false;
  double pressX_ = 0, pressY_ = 0, lastX_ = 0, lastY_ = 0, startWx_ = 0, startWy_ = 0, scrollAcc_ = 0;
  std::string cursor_;
  // The zoom's flash beside "+" (mapZoomValFlash)
  bool flash_ = false;
  sigc::connection flashConn_;
  // The on-map list
  Gtk::Popover* pop_ = nullptr;
  Gtk::Box* popList_ = nullptr;
  Gtk::ScrolledWindow* popSw_ = nullptr;
  Gtk::Label* popEmpty_ = nullptr;
  Gtk::Button* sortChip_ = nullptr;
  int sort_ = 1;   // 0 name, 1 distance, 2 heard: distance first, as on the device

  static Gtk::Button* mapButton(const char* glyph, bool isIcon, const std::string& tip) {
    auto* b = Gtk::manage(new Gtk::Button());
    Gtk::Label* l = isIcon ? iconLabel(glyph) : label(glyph);
    l->set_xalign(0.5);
    b->add(*l);
    addClass(*b, "mapbtn");
    b->set_tooltip_text(tip);
    b->set_focus_on_click(false);
    return b;
  }

  bool centreSet() const { return !(v_.lat == 0.0 && v_.lon == 0.0); }
  double k() const { return S.zoom; }   // screen pixels to a world pixel

  void readOptions() {
    for (int i = 0; i < WADA_DESK_MAP_OPTIONS; ++i) opt_[i] = wadaDeskMapOption((uint8_t)i);
  }
  int markerCap() const {   // mapMarkerCap
    const uint32_t want = opt_[WADA_DESK_MAP_MARKER_CAP];
    return want == 0 || want > 255 ? 255 : (int)want;
  }

  void refreshNodes() {
    const int cap = std::max(16, wadaDeskContactCount());
    if ((int)nodes_.size() < cap) nodes_.resize(cap);
    positioned_ = 0;
    nodeN_ = std::max(0, wadaDeskMapNodes(true, nodes_.data(), cap, &positioned_));
  }

  void commit() {   // the view moved: keep it where the LVGL map keeps it, show it
    wadaDeskSetMapView(v_);
    reanchor();
    syncSlider();
    if (canvas_) canvas_->queue_draw();
  }

  // Under a held button the drag goes on from the view as it now is (the wheel or a
  // key may have zoomed it), and from where the pointer is.
  void reanchor() {
    if (!press_) return;
    pressX_ = lastX_;
    pressY_ = lastY_;
    toWorld(v_.lat, v_.lon, v_.zoom, startWx_, startWy_);
  }

  void syncSlider() {
    if (!scale_) return;
    syncing_ = true;
    scale_->set_value(v_.zoom);
    syncing_ = false;
  }

  void applyZoomControls() {   // mapZoomControlsApply
    if (!scale_) return;
    const bool btns = opt_[WADA_DESK_MAP_ZOOM_BUTTONS] != 0;
    zoomTog_->set_visible(!btns);
    plus_->set_visible(btns);
    minus_->set_visible(btns);
    if (btns) sliderOpen_ = false;
    else      flash_ = false;
    scale_->set_visible(sliderOpen_);
    setClass(*zoomTog_, "on", sliderOpen_);
    if (sliderOpen_) syncSlider();
    canvas_->queue_draw();
  }

  // The view about a point of the canvas (the pointer; the centre for the buttons).
  void zoomAbout(int z, double px, double py) {
    z = std::clamp(z, WADA_DESK_MAP_ZOOM_MIN, WADA_DESK_MAP_ZOOM_MAX);
    if (z == v_.zoom) return;
    if (centreSet()) {
      double cwx, cwy;
      toWorld(v_.lat, v_.lon, v_.zoom, cwx, cwy);
      const double ox = (px - canvas_->get_allocated_width() / 2.0) / k();
      const double oy = (py - canvas_->get_allocated_height() / 2.0) / k();
      const double f = std::ldexp(1.0, z - v_.zoom);
      fromWorld((cwx + ox) * f - ox, (cwy + oy) * f - oy, z, v_.lat, v_.lon);
    }
    v_.zoom = z;
    commit();
  }
  void zoomTo(int z) { zoomAbout(z, canvas_->get_allocated_width() / 2.0, canvas_->get_allocated_height() / 2.0); }

  void zoomStep(bool in) {   // mapZoomStep
    const int z = v_.zoom + (in ? 1 : -1);
    if (z < WADA_DESK_MAP_ZOOM_MIN || z > WADA_DESK_MAP_ZOOM_MAX) return;
    zoomTo(z);
    flashZoom();
  }

  void flashZoom() {   // the buttons' mode shows the level a moment; the slider shows it anyway
    if (!opt_[WADA_DESK_MAP_ZOOM_BUTTONS]) return;
    flash_ = true;
    flashConn_.disconnect();
    flashConn_ = Glib::signal_timeout().connect(sigc::mem_fun(*this, &MapPage::flashOff), 1400);
    canvas_->queue_draw();
  }
  bool flashOff() {
    flash_ = false;
    if (canvas_) canvas_->queue_draw();
    return false;
  }

  bool nudge(int dx, int dy) {   // mapNudge: a quarter of the view
    if (!centreSet()) return true;
    double cwx, cwy;
    toWorld(v_.lat, v_.lon, v_.zoom, cwx, cwy);
    cwx += dx * canvas_->get_allocated_width() / 4.0 / k();
    cwy += dy * canvas_->get_allocated_height() / 4.0 / k();
    fromWorld(cwx, cwy, v_.zoom, v_.lat, v_.lon);
    commit();
    return true;
  }

  void recenter() {   // mapRecenterCb: on this node, even with no position (the hint says so)
    double la = 0, lo = 0;
    wadaDeskSelfPosition(&la, &lo);
    v_.lat = la;
    v_.lon = lo;
    commit();
  }

  void toggleFollow() {   // mapFollowToggleCb
    follow_ = !follow_;
    setClass(*followBtn_, "on", follow_);
    if (win()) win()->toast(follow_ ? tr("Auto-refresh on") : tr("Auto-refresh off"), true, 900);
    double la = 0, lo = 0;
    if (follow_ && wadaDeskSelfPosition(&la, &lo)) {
      v_.lat = la;
      v_.lon = lo;
      commit();
    }
  }

  void setCursor(const char* name) {
    const std::string want = name ? name : "";
    if (want == cursor_ || !canvas_) return;
    auto w = canvas_->get_window();
    if (!w) return;
    cursor_ = want;
    if (name) w->set_cursor(Gdk::Cursor::create(canvas_->get_display(), name));
    else      w->set_cursor();
  }

  // ---- Drawing (renderMapMarkers, refreshMapInfoLabel) ----
  // A read-out in a corner: black over a pale wash, as style_corner has it.
  void cornerText(const Cr& cr, const std::string& text, bool right, bool bottom, int W, int H) {
    Layout l = layout(*canvas_, text, f12());
    const int px = S.z(4), py = S.z(1), m = S.z(2);
    const int bw = layoutW(l) + 2 * px, bh = layoutH(l) + 2 * py;
    const double x = right ? W - m - bw : m, y = bottom ? H - m - bh : m;
    rrect(cr, x, y, bw, bh, S.z(3));
    color(cr, 0xFFFFFF, 0.4);
    cr->fill();
    wd::draw(cr, l, x + px, y + py, 0x000000);
  }

  // A dark chip with white text (the zoom level), its right edge or its centre at x.
  void zoomChip(const Cr& cr, const std::string& text, double x, double cy, bool centred) {
    Layout l = layout(*canvas_, text, f14());
    const int px = S.z(6), py = S.z(2);
    const int bw = layoutW(l) + 2 * px, bh = layoutH(l) + 2 * py;
    const double bx = std::round(centred ? x - bw / 2.0 : x - bw), by = std::round(cy - bh / 2.0);
    rrect(cr, bx, by, bw, bh, S.z(4));
    color(cr, 0x000000, 0.6);
    cr->fill();
    wd::draw(cr, l, bx + px, by + py, 0xFFFFFF);
  }

  bool onDraw(const Cr& cr) {
    const int W = canvas_->get_allocated_width(), H = canvas_->get_allocated_height();
    color(cr, T.field);
    cr->paint();
    hits_.clear();
    wanted_ = drawn_ = 0;
    double sla = 0, slo = 0;
    const bool selfHas = wadaDeskSelfPosition(&sla, &slo);

    if (!centreSet()) {
      Layout l = layout(*canvas_, tr("Map — set your location\nin Settings \xe2\x86\x92 Profile to\nshow the map here."),
                        f12(), std::max(S.z(40), W - S.z(20)), 0);
      l->set_alignment(Pango::ALIGN_CENTER);
      wd::draw(cr, l, std::round((W - layoutW(l)) / 2.0), std::round((H - layoutH(l)) / 2.0), T.sub);
    } else {
      double cwx, cwy;
      toWorld(v_.lat, v_.lon, v_.zoom, cwx, cwy);
      auto screen = [&](double lat, double lon, double& sx, double& sy) {
        double wx, wy;
        toWorld(lat, lon, v_.zoom, wx, wy);
        sx = (wx - cwx) * k() + W / 2.0;
        sy = (wy - cwy) * k() + H / 2.0;
      };
      const double m8 = S.z(8);
      auto onScreen = [&](double sx, double sy, double m) { return sx >= -m && sx < W + m && sy >= -m && sy < H + m; };
      double ssx = 0, ssy = 0;
      if (selfHas) screen(sla, slo, ssx, ssy);

      // The link lines from this node, under the markers.
      if (opt_[WADA_DESK_MAP_LINKS] && opt_[WADA_DESK_MAP_CONTACTS] && selfHas) {
        cr->save();
        cr->set_line_width(S.z(2));
        cr->set_line_cap(Cairo::LINE_CAP_ROUND);
        color(cr, LINK_COL, 0.7);
        int links = 0;
        for (int i = 0; i < nodeN_ && links < WADA_DESK_MAP_LINKS_MAX; ++i) {
          double sx, sy;
          screen(nodes_[i].lat, nodes_[i].lon, sx, sy);
          if (!onScreen(sx, sy, m8)) continue;
          cr->move_to(ssx, ssy);
          cr->line_to(sx, sy);
          cr->stroke();
          ++links;
        }
        cr->restore();
      }

      // This node: the navigation glyph on a dark chip.
      if (selfHas && onScreen(ssx, ssy, S.z(10))) {
        const int gpx = S.f16();
        const double r = gpx / 2.0 + S.z(3);
        cr->arc(ssx, ssy, r, 0, 2 * M_PI);
        color(cr, CHIP_BG, 0.7);
        cr->fill_preserve();
        cr->set_line_width(1);
        color(cr, 0xFFFFFF, 0.6);
        cr->stroke();
        icon(cr, *canvas_, ICON_NAV, ssx, ssy, gpx, 0xFFFFFF);
        hits_.push_back({-1, ssx, ssy, -1});
      }

      // The contacts: a dot each, its name beside it from zoom 15 in.
      const int cap = markerCap();
      const bool names = opt_[WADA_DESK_MAP_NAMES] && v_.zoom >= WADA_DESK_MAP_NAMES_ZOOM;
      const double R = S.z(7), bw = S.z(2);
      for (int i = 0; i < nodeN_; ++i) {
        const WadaDeskMapNode& n = nodes_[i];
        double sx, sy;
        screen(n.lat, n.lon, sx, sy);
        if (!onScreen(sx, sy, m8)) continue;
        ++wanted_;
        if (drawn_ >= cap) continue;
        ++drawn_;
        cr->arc(sx, sy, R, 0, 2 * M_PI);
        color(cr, n.type == WADA_DESK_TYPE_REPEATER ? DOT_REPEATER : n.type == WADA_DESK_TYPE_ROOM ? DOT_ROOM : DOT_PEER);
        cr->fill();
        cr->arc(sx, sy, R - bw / 2, 0, 2 * M_PI);
        cr->set_line_width(bw);
        color(cr, 0x000000);
        cr->stroke();
        hits_.push_back({n.mesh_idx, sx, sy, i});
        if (names && n.name[0]) {
          const Font f = f12();
          const std::string nm = utf8(n.name);
          const int cut = S.z(104);
          Layout l = layout(*canvas_, nm, f, textW(*canvas_, nm, f) > cut ? cut : -1);
          const int px = S.z(3), py = S.z(1);
          const int lw = layoutW(l) + 2 * px, lh = layoutH(l) + 2 * py;
          const double lx = std::round(sx > W * 2 / 3.0 ? sx - S.z(9) - lw : sx + S.z(9));
          const double ly = std::round(sy - lh / 2.0);
          rrect(cr, lx, ly, lw, lh, S.z(3));
          color(cr, CHIP_BG, 0.7);
          cr->fill();
          wd::draw(cr, l, lx + px, ly + py, 0xFFFFFF);
        }
      }
    }

    // The read-outs: this node's position bottom-left, the count bottom-right, the
    // tile under the centre top-left.
    char buf[64];
    if (opt_[WADA_DESK_MAP_COORDS]) {
      if (selfHas) snprintf(buf, sizeof buf, "%.4f, %.4f", sla, slo);
      else         snprintf(buf, sizeof buf, "%s", TR("GPS unset"));
      cornerText(cr, buf, false, true, W, H);
    }
    if (wanted_ > drawn_) snprintf(buf, sizeof buf, TR("%d of %d on map"), drawn_, positioned_);
    else                  snprintf(buf, sizeof buf, TR("%d on map"), positioned_);
    cornerText(cr, buf, true, true, W, H);
    if (opt_[WADA_DESK_MAP_TILEXYZ] && centreSet()) {
      double cwx, cwy;
      toWorld(v_.lat, v_.lon, v_.zoom, cwx, cwy);
      snprintf(buf, sizeof buf, "z%u  %u/%ld/%ld", (unsigned)v_.zoom, (unsigned)v_.zoom, (long)std::floor(cwx / 256.0),
               (long)std::floor(cwy / 256.0));
      cornerText(cr, buf, false, false, W, H);
    }

    // The zoom level: beside "+" a moment, or over the open slider.
    snprintf(buf, sizeof buf, TR("zoom %d"), v_.zoom);
    int x = 0, y = 0;
    if (flash_ && plus_->get_visible() && plus_->translate_coordinates(*canvas_, 0, 0, x, y))
      zoomChip(cr, buf, x - S.z(6), y + plus_->get_allocated_height() / 2.0, false);
    if (scale_->get_visible() && scale_->translate_coordinates(*canvas_, 0, 0, x, y)) {
      const double h = layoutH(layout(*canvas_, buf, f14())) + 2 * S.z(2);
      zoomChip(cr, buf, x + scale_->get_allocated_width() / 2.0, y - S.z(6) - h / 2.0, true);
    }
    return true;
  }

  // ---- The pointer ----
  // The markers within reach of a point (16 px, as the device's tap), this node first.
  std::vector<Hit> hitsAt(double x, double y) const {
    std::vector<Hit> out;
    const double r = S.z(16);
    for (const Hit& h : hits_)
      if ((h.x - x) * (h.x - x) + (h.y - y) * (h.y - y) <= r * r) out.push_back(h);
    return out;
  }

  bool onPress(GdkEventButton* e) {
    if (e->type != GDK_BUTTON_PRESS) return true;
    canvas_->grab_focus();
    if (e->button == 3) {   // a desktop's way to a dot's sheet, same as a click
      tap(e->x, e->y, (const GdkEvent*)e);
      return true;
    }
    if (e->button != 1) return false;
    press_ = true;
    dragging_ = false;
    lastX_ = e->x;
    lastY_ = e->y;
    reanchor();
    return true;
  }

  bool onMotion(GdkEventMotion* e) {
    if (!press_) {
      setCursor(hitsAt(e->x, e->y).empty() ? nullptr : "pointer");
      return false;
    }
    lastX_ = e->x;
    lastY_ = e->y;
    const double dx = e->x - pressX_, dy = e->y - pressY_;
    if (!dragging_ && std::fabs(dx) < S.z(6) && std::fabs(dy) < S.z(6)) return true;
    if (!centreSet()) return true;   // nothing to pan
    dragging_ = true;
    setCursor("grabbing");
    fromWorld(startWx_ - dx / k(), startWy_ - dy / k(), v_.zoom, v_.lat, v_.lon);
    commit();
    return true;
  }

  bool onRelease(GdkEventButton* e) {
    if (e->button != 1 || !press_) return false;
    press_ = false;
    if (dragging_) {
      dragging_ = false;
      setCursor(hitsAt(e->x, e->y).empty() ? nullptr : "pointer");
      return true;
    }
    tap(e->x, e->y, (const GdkEvent*)e);
    return true;
  }

  bool onScroll(GdkEventScroll* e) {
    int step = 0;
    if (e->direction == GDK_SCROLL_UP) step = 1;
    else if (e->direction == GDK_SCROLL_DOWN) step = -1;
    else if (e->direction == GDK_SCROLL_SMOOTH) {
      if ((scrollAcc_ > 0) != (e->delta_y > 0)) scrollAcc_ = 0;   // turned round
      scrollAcc_ += e->delta_y;
      if (scrollAcc_ <= -1) step = 1;
      else if (scrollAcc_ >= 1) step = -1;
      if (step) scrollAcc_ = 0;
    }
    if (!step) return true;
    const int z = v_.zoom + step;
    if (z < WADA_DESK_MAP_ZOOM_MIN || z > WADA_DESK_MAP_ZOOM_MAX) return true;
    zoomAbout(z, e->x, e->y);
    flashZoom();
    return true;
  }

  bool onTooltip(int x, int y, bool, const Glib::RefPtr<Gtk::Tooltip>& tip) {
    if (press_) return false;
    const std::vector<Hit> hs = hitsAt(x, y);
    if (hs.empty()) return false;
    std::string t;
    for (size_t i = 0; i < hs.size() && i < 6; ++i) {
      if (i) t += "\n";
      if (hs[i].mesh_idx < 0) {
        t += "(you)";
        continue;
      }
      const WadaDeskMapNode& n = nodes_[hs[i].node];
      t += n.name[0] ? utf8(n.name) : std::string("(unnamed)");
      if (n.dist[0]) t += "  \xC2\xB7  " + utf8(n.dist);
    }
    tip->set_text(t);
    return true;
  }

  // A click on the map (mapCanvasEventCb's tap): one marker opens its sheet, more a picker.
  void tap(double x, double y, const GdkEvent* ev) {
    std::vector<Hit> hs = hitsAt(x, y);
    if (hs.empty()) return;
    if (hs.size() == 1) {
      openMarker(hs[0], ev);
      return;
    }
    if (hs.size() > 6) hs.resize(6);   // openMapPicker's cap
    // The sheet a row opens comes up where the picker did: at the pointer.
    std::shared_ptr<GdkEvent> at(ev ? gdk_event_copy(ev) : nullptr, [](GdkEvent* e) {
      if (e) gdk_event_free(e);
    });
    std::vector<MenuItem> items;
    MenuItem head;
    head.text = tr("Nearby on map");
    head.sensitive = false;
    items.push_back(head);
    for (const Hit& h : hs) {
      MenuItem it;
      it.markup = true;
      if (h.mesh_idx < 0) {
        it.text = iconMarkup(ICON_NAV, "(you)");
      } else {
        const WadaDeskMapNode& n = nodes_[h.node];
        it.text = iconMarkup(typeGlyph(n.type, UI_ICON_MAIL), n.name[0] ? utf8(n.name) : std::string("(unnamed)"));
      }
      it.fn = [this, h, at] { openMarker(h, at.get()); };
      items.push_back(it);
    }
    popupMenu(*canvas_, items, ev);
  }

  // openMarkerPopupForContact: this node says where it is; a contact opens the map's sheet.
  void openMarker(const Hit& h, const GdkEvent* ev) {
    if (h.mesh_idx < 0) {
      double la = 0, lo = 0;
      wadaDeskSelfPosition(&la, &lo);
      char buf[64];
      snprintf(buf, sizeof buf, "Self  %.4f, %.4f", la, lo);
      if (win()) win()->toast(buf, true, 1500);
      return;
    }
    if (h.node < 0 || h.node >= nodeN_ || nodes_[h.node].mesh_idx != h.mesh_idx) return;
    const WadaDeskMapNode& n = nodes_[h.node];
    WadaDeskContact c{};
    c.mesh_idx = n.mesh_idx;
    c.type = n.type;
    c.fav = n.fav;
    c.blocked = n.blocked;
    c.has_gps = true;
    snprintf(c.name, sizeof c.name, "%s", n.name);
    contactMenu(*canvas_, c, true, ev);
  }

  // ---- The options (the LVGL map's options card) ----
  void optionsMenu() {
    std::vector<MenuItem> items;
    auto check = [&](uint8_t which, const char* name) {
      MenuItem it;
      it.text = tr(name);
      it.check = true;
      it.checked = opt_[which] != 0;
      it.fn = [this, which] {
        wadaDeskSetMapOption(which, opt_[which] ? 0 : 1);
        optionChanged();
      };
      items.push_back(it);
    };
    check(WADA_DESK_MAP_TOPO, "Topographic map");
    check(WADA_DESK_MAP_NIGHT, "Night mode (invert)");
    check(WADA_DESK_MAP_ZOOM_BUTTONS, "Zoom: +/- buttons");
    MenuItem sep;
    sep.separator = true;
    items.push_back(sep);
    MenuItem head;
    head.text = tr("Show on map");
    head.sensitive = false;
    items.push_back(head);
    check(WADA_DESK_MAP_LINKS, "Show link lines");
    check(WADA_DESK_MAP_COORDS, "Show coordinates");
    check(WADA_DESK_MAP_TILEXYZ, "Show tile z/x/y");
    check(WADA_DESK_MAP_CONTACTS, "Show contacts");
    check(WADA_DESK_MAP_NAMES, "Names at zoom 15+");
    check(WADA_DESK_MAP_DIRECT_ONLY, "Direct (0-hop) only");
    check(WADA_DESK_MAP_FAV_ONLY, "Favorites only");
    // Max dots: the card's button steps through these; here they are a choice.
    static const uint16_t steps[] = {0, 200, 100, 50, 25};
    MenuItem caps;
    char t[64];
    const uint32_t cur = opt_[WADA_DESK_MAP_MARKER_CAP];
    if (cur == 0) snprintf(t, sizeof t, "%s: %s", TR("Max dots"), TR("All"));
    else          snprintf(t, sizeof t, "%s: %u", TR("Max dots"), (unsigned)cur);
    caps.text = t;
    for (uint16_t s : steps) {
      MenuItem it;
      it.text = s ? std::to_string(s) : tr("All");
      it.radio = s == cur ? 1 : 0;
      it.fn = [this, s] {
        wadaDeskSetMapOption(WADA_DESK_MAP_MARKER_CAP, s);
        optionChanged();
      };
      caps.sub.push_back(it);
    }
    items.push_back(caps);
    popupMenu(*gear_, items);
  }

  void optionChanged() {
    readOptions();
    applyZoomControls();
    refreshNodes();
    canvas_->queue_draw();
  }

  // ---- The on-map list (openMapContactsList) ----
  static const char* sortName(int s) { return s == 0 ? "Name" : s == 1 ? "Distance" : "Heard"; }

  void openList() {
    if (!pop_) {
      pop_ = Gtk::manage(new Gtk::Popover(*listBtn_));
      pop_->set_position(Gtk::POS_LEFT);
      auto* box = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.z(6)));
      box->set_margin_start(S.z(10));
      box->set_margin_end(S.z(10));
      box->set_margin_top(S.z(8));
      box->set_margin_bottom(S.z(10));
      auto* head = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(8)));
      auto* title = Gtk::manage(new Gtk::Label());
      title->set_markup(iconMarkup(ICON_NAV, tr("On map")));
      title->set_xalign(0);
      addClass(*title, "semi f14");
      sortChip_ = chip(ICON_SHUFFLE, tr(sortName(sort_)), tr("Sort"));
      sortChip_->signal_clicked().connect([this] {
        sort_ = (sort_ + 1) % 3;
        setChipText(sortChip_, ICON_SHUFFLE, tr(sortName(sort_)));
        fillList();
      });
      head->pack_start(*title, true, true);
      head->pack_end(*sortChip_, false, false);
      box->pack_start(*head, false, false);
      popSw_ = Gtk::manage(new Gtk::ScrolledWindow());
      popSw_->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
      popSw_->set_propagate_natural_height(true);
      popList_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.z(6)));
      popSw_->add(*popList_);
      box->pack_start(*popSw_, true, true);
      popEmpty_ = label(tr("No contacts have shared\na GPS location yet."), "sub f14", true);
      popEmpty_->set_no_show_all(true);
      box->pack_start(*popEmpty_, false, false);
      box->show_all();
      pop_->add(*box);
    }
    const int ww = win() ? win()->get_width() : 800, wh = win() ? win()->get_height() : 600;
    popSw_->set_size_request(std::min(S.z(420), ww - S.z(80)), -1);
    popSw_->set_max_content_height(std::max(S.z(120), wh * 6 / 10));
    fillList();
    pop_->popup();
  }

  void fillList() {
    std::vector<WadaDeskMapNode> all(64);   // mapContactsFillList's 64
    const int n = std::max(0, wadaDeskMapNodes(false, all.data(), (int)all.size(), nullptr));
    all.resize(n);
    const int s = sort_;
    std::stable_sort(all.begin(), all.end(), [s](const WadaDeskMapNode& a, const WadaDeskMapNode& b) {
      if (s == 1) {
        const double da = a.km < 0 ? 1e12 : a.km, db = b.km < 0 ? 1e12 : b.km;
        if (da != db) return da < db;
      } else if (s == 2) {
        const uint32_t aa = a.age ? a.age : 0xFFFFFFFFu, ab = b.age ? b.age : 0xFFFFFFFFu;
        if (aa != ab) return aa < ab;
      }
      return strcasecmp(a.name, b.name) < 0;
    });
    for (Gtk::Widget* w : popList_->get_children()) {
      popList_->remove(*w);
      delete w;
    }
    for (const WadaDeskMapNode& node : all) {
      auto* row = Gtk::manage(new OnMapRow());
      row->n = node;
      row->on_click = [this, idx = node.mesh_idx, name = utf8(node.name)] {
        later([this, idx, name] { centreOn(idx, name); });
      };
      row->show();
      popList_->pack_start(*row, false, false);
    }
    popEmpty_->set_visible(n == 0);
    popSw_->set_visible(n > 0);
  }

  // mapContactsRowCb: the map on it, a step closer in.
  void centreOn(int idx, const std::string& name) {
    if (pop_) pop_->popdown();
    if (!wadaDeskMapShowContact(idx)) return;
    wadaDeskMapView(v_);
    syncSlider();
    canvas_->queue_draw();
    char msg[160];
    snprintf(msg, sizeof msg, TR("Centered on %s"), name.empty() ? "contact" : name.c_str());
    if (win()) win()->toast(msg, true, 1200);
  }
};

}  // namespace

Page* makeMap() { return Gtk::manage(new MapPage()); }

}  // namespace wd
