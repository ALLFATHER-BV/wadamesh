// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): the Map, drawn as UITask.cpp's map tab draws it
// (renderMapTiles, renderMapMarkers, refreshMapInfoLabel, makeMapTab): the map's
// tiles from the firmware's own cache (downloaded as they are needed, while online),
// the contacts that share a position as dots over them, this node's marker, the link
// lines and the corner read-outs, with the button column down the right. A drag pans,
// the wheel zooms about the pointer, a click on a dot opens the contact's sheet (a
// picker first when several sit under it). The view and the options are the LVGL map's.
// As there (applyMapChrome), the map fills the window and runs on under the status and
// tab bars, which take black or off-white over it: it is the window's background
// (backdrop()), and the canvas between the bars only takes the pointer. A side rail
// stays solid, so there the map fills the rest.
#include "pages.h"

#include <strings.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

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
constexpr uint32_t PIN_COL = 0xE04455, PIN_EDGE = 0x101418;   // a message's coordinates

bool s_pickPending = false;   // mapPick() asked: the map's next shown() starts the pick

// accentLuma: how light a colour looks, 0 to 255.
unsigned luma(uint32_t rgb) {
  return (299u * (rgb >> 16 & 0xFF) + 587u * (rgb >> 8 & 0xFF) + 114u * (rgb & 0xFF)) / 1000u;
}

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
    tilePoll_.disconnect();
    tileMore_.disconnect();
    routePoll_.disconnect();
    route_ = WadaDeskRoute{};
    pick_ = false;
    dropTiles();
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
    canvas_->signal_map().connect(sigc::mem_fun(*this, &MapPage::startTilePoll));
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

    // A message's route replay: the hop last revealed, and the replay button
    // (showRouteHud), top-left, clear of the button column.
    hud_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    addClass(*hud_, "routehud");
    hud_->set_halign(Gtk::ALIGN_START);
    hud_->set_valign(Gtk::ALIGN_START);
    hud_->set_margin_top(S.sc(4));
    hud_->set_margin_start(S.sc(6));
    hudText_ = label("", "f14");
    hudText_->set_ellipsize(Pango::ELLIPSIZE_END);
    hudText_->set_max_width_chars(36);
    hudText_->set_xalign(0);
    hud_->pack_start(*hudText_, true, true);
    auto* again = mapButton(UI_ICON_REFRESH_CW, true, tr("Replay route"));
    addClass(*again, "on");
    again->signal_clicked().connect([this] {
      wadaDeskRouteRestart();
      wadaDeskMapView(v_);   // fitted to the route again
      reanchor();
      syncSlider();
      pollRoute();
      redraw();
    });
    hud_->pack_start(*again, false, false);
    hud_->set_no_show_all(true);
    ov->add_overlay(*hud_);
    routePoll_ = Glib::signal_timeout().connect([this] {
      pollRoute();
      return true;
    }, 200);

    // Profile > Pick on the map (mapPickStart's bar): Cancel and Save position, above
    // the zoom slider and the corner read-outs, left of the button column.
    pickBar_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    addClass(*pickBar_, "card");
    pickBar_->set_homogeneous(true);
    pickBar_->set_halign(Gtk::ALIGN_CENTER);
    pickBar_->set_valign(Gtk::ALIGN_END);
    pickBar_->set_size_request(S.sc(240), -1);
    pickBar_->set_margin_end(S.sc(48));
    pickBar_->set_margin_bottom(2 * lineH(*pickBar_, f12()) + S.z(12) + S.sc(32));
    pickBar_->set_border_width(S.sc(4));
    auto* cancel = Gtk::manage(new Gtk::Button(tr("Cancel")));
    auto* save = Gtk::manage(new Gtk::Button(tr("Save position")));
    addClass(*save, "primary");
    for (Gtk::Button* b : {cancel, save}) {
      b->set_size_request(-1, S.sc(32));
      b->set_focus_on_click(false);
      pickBar_->pack_start(*b, true, true);
    }
    cancel->signal_clicked().connect([this] { exitPick(); });
    save->signal_clicked().connect([this] { savePick(); });
    pickBar_->set_no_show_all(true);
    ov->add_overlay(*pickBar_);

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
    redraw();
    if (pop_ && pop_->get_visible()) fillList();
  }

  void shown() override {
    readOptions();
    wadaDeskMapView(v_);   // a contact's "Show on map" may have moved it
    applyZoomControls();
    syncSlider();
    refreshNodes();
    lookAgain();   // downloads may have landed while it was away
    if (s_pickPending) {
      s_pickPending = false;
      enterPick();
    }
    redraw();
  }

  void left() override { exitPick(); }   // goToTab leaves the pick unsaved

  void tick() override {
    double la = 0, lo = 0;
    const bool have = wadaDeskSelfPosition(&la, &lo);
    if (!centreSet() && have) {   // this node's first fix: the map's first look
      wadaDeskMapView(v_);
      reanchor();
      syncSlider();
      refreshNodes();
      redraw();
    }
    // mapAutoFollowTick: back on this node when it moved (or the view was panned away).
    if (follow_ && have && !press_ && !pick_ && (std::fabs(la - v_.lat) >= 5e-5 || std::fabs(lo - v_.lon) >= 5e-5)) {
      v_.lat = la;
      v_.lon = lo;
      commit();
    }
    if (have != selfHad_ || la != selfLat_ || lo != selfLon_) {   // the marker, the read-out, the distances
      selfHad_ = have;
      selfLat_ = la;
      selfLon_ = lo;
      refreshNodes();
      redraw();
    }
  }

  // The window's background while the map shows: the map over `area` of it (all of it,
  // or beside a rail), centred in it.
  bool backdrop(const Cr& cr, Gtk::Widget& frame, const Gdk::Rectangle& area) override {
    int x = 0, y = 0;
    if (!canvas_ || !canvas_->get_mapped() || !canvas_->translate_coordinates(frame, 0, 0, x, y)) return false;
    fx_ = x - area.get_x();
    fy_ = y - area.get_y();
    fw_ = area.get_width();
    fh_ = area.get_height();
    cw_ = canvas_->get_allocated_width();
    ch_ = canvas_->get_allocated_height();
    paintMap(cr);
    // A pass clipped to a bar (the clock's) may find the tiles come or gone: the bars
    // over the rest go again in their new colours.
    const int c = chrome();
    if (c != chromeDrawn_) {
      chromeDrawn_ = c;
      redraw();
    }
    return true;
  }

  // applyMapChrome's light_map_chrome: the tiles' (light by day, dark at night), or with
  // none drawn the field's under them.
  int chrome() const override {
    if (!canvas_) return 0;
    return (tilesShown_ ? opt_[WADA_DESK_MAP_NIGHT] != 0 : luma(T.field) < 128) ? 2 : 1;
  }

  bool back() override {
    if (pick_) {
      exitPick();
      return true;
    }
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
  struct Hit { int mesh_idx; double x, y; int node; };   // mesh_idx -1: this node; PIN: the pin
  static constexpr int PIN = -2;

  Gtk::DrawingArea* canvas_ = nullptr;
  Gtk::Button *gear_ = nullptr, *zoomTog_ = nullptr, *plus_ = nullptr, *minus_ = nullptr, *recenter_ = nullptr,
              *listBtn_ = nullptr, *followBtn_ = nullptr;
  Gtk::Scale* scale_ = nullptr;
  WadaDeskMapView v_{};
  std::array<uint32_t, WADA_DESK_MAP_OPTIONS> opt_{};
  std::vector<WadaDeskMapNode> nodes_;
  int nodeN_ = 0, positioned_ = 0, wanted_ = 0, drawn_ = 0;
  std::vector<Hit> hits_;   // the markers as last drawn: what a click or a tooltip finds
  // Where the map was last drawn: its area of the window (fw_ by fh_; the map's centre
  // is its centre) and the canvas in it (from fx_,fy_, cw_ by ch_). The markers and
  // hits_ are in the area's pixels; the canvas's events are moved into them.
  double fx_ = 0, fy_ = 0;
  int fw_ = 0, fh_ = 0, cw_ = 0, ch_ = 0;
  bool tilesShown_ = false;   // the last frame drew tiles (s_map_has_pack)
  int chromeDrawn_ = -1;      // the bars' colours as they went with it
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
  // The tiles, decoded and night-inverted as they are drawn, the least lately drawn
  // going first when there are too many
  struct Tile {
    Cairo::RefPtr<Cairo::Surface> s;
    int w = 0, h = 0;
    uint64_t used = 0;   // the frame that last drew it
  };
  std::unordered_map<uint64_t, Tile> tiles_;
  std::unordered_set<uint64_t> missing_;   // not in storage when last looked for
  std::vector<uint8_t> tileBuf_;           // a tile's file, read
  uint64_t frame_ = 0;
  gint64 decodeUs_ = 0;                    // this frame's decoding so far
  static constexpr gint64 kDecodeUs = 25000;   // a frame's share of decoding (µs)
  int tileStyle_ = -1, tileNight_ = -1;    // what tiles_ was decoded for
  int tilesMissing_ = 0;                   // in view and not in storage (s_map_last_missing)
  gint64 missingAt_ = 0;                   // when missing_ was last emptied
  WadaDeskMapTiles ts_{};                  // the downloads, as last drawn
  sigc::connection tilePoll_, tileMore_;
  // The route replay, as last polled, and its banner
  WadaDeskRoute route_{};
  Gtk::Box* hud_ = nullptr;
  Gtk::Label* hudText_ = nullptr;
  sigc::connection routePoll_;
  // Pick on the map: the centre is the picked point, under a crosshair
  bool pick_ = false;
  Gtk::Box* pickBar_ = nullptr;

  void enterPick() {
    pick_ = true;
    if (pickBar_) {
      pickBar_->set_visible(true);
      pickBar_->show_all();
    }
    redraw();
  }

  void exitPick() {   // mapPickExit
    if (!pick_) return;
    pick_ = false;
    if (pickBar_) pickBar_->set_visible(false);
    redraw();
  }

  void savePick() {   // mapPickUseCb
    double lon = std::fmod(v_.lon + 180.0, 360.0);   // a pan past the antimeridian leaves it unwrapped
    lon = (lon < 0.0 ? lon + 360.0 : lon) - 180.0;
    const double lat = v_.lat;
    exitPick();
    wadaDeskMapPickSave(lat, lon);
    refreshNodes();
    redraw();
    if (MainWindow* w = win()) w->poke();
  }

  // The crosshair over the map's centre (mapPickStart's): four white arms with a dark
  // edge around a clear middle, readable on light and dark tiles.
  void drawCrosshair(const Cr& cr, double cx, double cy) {
    const double arm = S.z(12), gap = 3, w = 3;
    cr->save();
    for (int pass = 0; pass < 2; ++pass) {
      const double grow = pass == 0 ? 1 : 0;
      color(cr, pass == 0 ? CHIP_BG : 0xFFFFFF, pass == 0 ? 0.8 : 1.0);
      cr->rectangle(cx - arm - grow, cy - w / 2 - grow, arm - gap + 2 * grow, w + 2 * grow);
      cr->rectangle(cx + gap - grow, cy - w / 2 - grow, arm - gap + 2 * grow, w + 2 * grow);
      cr->rectangle(cx - w / 2 - grow, cy - arm - grow, w + 2 * grow, arm - gap + 2 * grow);
      cr->rectangle(cx - w / 2 - grow, cy + gap - grow, w + 2 * grow, arm - gap + 2 * grow);
      cr->fill();
    }
    cr->restore();
  }

  void pollRoute() {
    WadaDeskRoute r;
    wadaDeskRoute(r);
    const bool changed = r.active != route_.active || r.reveal != route_.reveal || r.n != route_.n ||
                         strcmp(r.banner, route_.banner) != 0;
    if (!changed) return;
    route_ = r;
    if (hud_) {
      hudText_->set_text(utf8(r.banner));
      hud_->set_visible(r.active);
      if (r.active) hud_->show_all();
    }
    redraw();
  }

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
  // The window the map is drawn over (the canvas, before it first is).
  double frameW() const { return fw_ > 0 ? fw_ : canvas_->get_allocated_width(); }
  double frameH() const { return fh_ > 0 ? fh_ : canvas_->get_allocated_height(); }

  // The map runs on under the bars: they go again with it.
  void redraw() {
    if (!canvas_ || !canvas_->get_mapped()) return;
    if (Gtk::Widget* top = canvas_->get_toplevel()) top->queue_draw();
  }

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
    redraw();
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
    redraw();
  }

  // The view about a point of the map's area (the pointer; the centre for the buttons).
  void zoomAbout(int z, double px, double py) {
    z = std::clamp(z, WADA_DESK_MAP_ZOOM_MIN, WADA_DESK_MAP_ZOOM_MAX);
    if (z == v_.zoom) return;
    if (centreSet()) {
      double cwx, cwy;
      toWorld(v_.lat, v_.lon, v_.zoom, cwx, cwy);
      const double ox = (px - frameW() / 2.0) / k();
      const double oy = (py - frameH() / 2.0) / k();
      const double f = std::ldexp(1.0, z - v_.zoom);
      fromWorld((cwx + ox) * f - ox, (cwy + oy) * f - oy, z, v_.lat, v_.lon);
    }
    v_.zoom = z;
    commit();
  }
  void zoomTo(int z) { zoomAbout(z, frameW() / 2.0, frameH() / 2.0); }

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
    redraw();
  }
  bool flashOff() {
    flash_ = false;
    redraw();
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

  // ---- The tiles (renderMapTiles) ----
  static uint64_t tileKey(int z, int32_t x, int32_t y) {   // x and y are under 2^19
    return (uint64_t)z << 56 | (uint64_t)(uint32_t)x << 28 | (uint64_t)(uint32_t)y;
  }

  void dropTiles() {
    tiles_.clear();
    tileStyle_ = tileNight_ = -1;
    lookAgain();
  }
  void lookAgain() {   // what was not in storage may be now
    missing_.clear();
    missingAt_ = g_get_monotonic_time();
  }

  // The tiles in view at the map's zoom, inside the world (none: x1 < x0).
  void viewTiles(int W, int H, double cwx, double cwy, int32_t& x0, int32_t& y0, int32_t& x1, int32_t& y1) const {
    const double ts = 256.0 * k(), ox = W / 2.0 - cwx * k(), oy = H / 2.0 - cwy * k();
    const double last = std::ldexp(1.0, v_.zoom) - 1;
    x0 = (int32_t)std::max(0.0, std::floor(-ox / ts));
    y0 = (int32_t)std::max(0.0, std::floor(-oy / ts));
    x1 = (int32_t)std::min(last, std::ceil((W - ox) / ts) - 1);
    y1 = (int32_t)std::min(last, std::ceil((H - oy) / ts) - 1);
  }

  // A tile's file decoded, night-inverted when the map is: false when storage does not
  // have it (and then, with `fetch`, it is on its way while online) or it is broken.
  bool decodeTile(int z, int32_t x, int32_t y, bool fetch, Tile& out) {
    if (tileBuf_.size() < WADA_DESK_MAP_TILE_MAX) tileBuf_.resize(WADA_DESK_MAP_TILE_MAX);
    bool repairable = false;
    const size_t n = wadaDeskMapTile(z, x, y, fetch, tileBuf_.data(), tileBuf_.size(), &repairable);
    if (!n) return false;
    Glib::RefPtr<Gdk::Pixbuf> pb;
    auto loader = Gdk::PixbufLoader::create();
    try {
      loader->write(tileBuf_.data(), n);
      loader->close();
      pb = loader->get_pixbuf();
    } catch (const Glib::Error&) {
      try {
        loader->close();   // a failed write closed it already: this only makes sure
      } catch (const Glib::Error&) {
      }
    }
    if (!pb || pb->get_width() < 1 || pb->get_height() < 1) {
      if (repairable) wadaDeskMapTileBad(z, x, y);   // a broken download: gone, and fetched anew
      return false;
    }
    out.w = pb->get_width();
    out.h = pb->get_height();
    // Like the window's own surface (under X11 a pixmap the server keeps): drawing it
    // again is not sending it again.
    if (auto gw = canvas_->get_window()) out.s = gw->create_similar_surface(Cairo::CONTENT_COLOR, out.w, out.h);
    if (!out.s) out.s = Cairo::ImageSurface::create(Cairo::FORMAT_RGB24, out.w, out.h);
    auto c = Cairo::Context::create(out.s);
    c->set_operator(Cairo::OPERATOR_SOURCE);
    Gdk::Cairo::set_source_pixbuf(c, pb, 0, 0);
    c->paint();
    if (opt_[WADA_DESK_MAP_NIGHT]) {   // night inverts the tiles, not the ground under them
      cairo_set_operator(c->cobj(), CAIRO_OPERATOR_DIFFERENCE);   // cairomm-1.0 does not name it
      c->set_source_rgb(1, 1, 1);
      c->paint();
    }
    return true;
  }

  // A tile, decoded already or now; none when storage does not have it, or this frame
  // has decoded its share already (`deferred`: the next one goes on). Only decoding
  // counts, and a frame decodes one at least: on a slow screen painting the tiles
  // already there can take longer than the share, and the rest would never come.
  const Tile* tile(int z, int32_t x, int32_t y, bool fetch, bool& deferred) {
    const uint64_t key = tileKey(z, x, y);
    auto it = tiles_.find(key);
    if (it != tiles_.end()) {
      it->second.used = frame_;
      return &it->second;
    }
    if (missing_.count(key)) return nullptr;
    if (decodeUs_ >= kDecodeUs) {
      deferred = true;
      return nullptr;
    }
    Tile t;
    const gint64 t0 = g_get_monotonic_time();
    const bool ok = decodeTile(z, x, y, fetch, t);
    decodeUs_ += g_get_monotonic_time() - t0;
    if (!ok) {
      if (missing_.size() >= 4096) missing_.clear();   // a long way offline: start over
      missing_.insert(key);
      return nullptr;
    }
    t.used = frame_;
    return &(tiles_[key] = std::move(t));
  }

  // A tile's picture, or the part of it from sx,sy, sw by sh of its pixels, over the
  // screen box bx0,by0 to bx1,by1 snapped to whole pixels, so neighbours meet without seams.
  static void paintTile(const Cr& cr, const Tile& t, double sx, double sy, double sw, double sh, double bx0,
                        double by0, double bx1, double by1) {
    const double x0 = std::round(bx0), y0 = std::round(by0), x1 = std::round(bx1), y1 = std::round(by1);
    if (x1 <= x0 || y1 <= y0) return;
    cr->save();
    cr->rectangle(x0, y0, x1 - x0, y1 - y0);
    cr->clip();
    cr->translate(x0, y0);
    cr->scale((x1 - x0) / sw, (y1 - y0) / sh);
    auto pat = Cairo::SurfacePattern::create(t.s);
    pat->set_matrix(Cairo::translation_matrix(sx, sy));
    pat->set_extend(Cairo::EXTEND_PAD);
    pat->set_filter(x1 - x0 == sw && y1 - y0 == sh ? Cairo::FILTER_NEAREST : Cairo::FILTER_GOOD);
    cr->set_source(pat);
    cr->paint();
    cr->restore();
  }

  // The tiles under the view, the centre's first: from storage; a missing one is queued
  // for download while online, and drawn from the nearest zoom out that has its ground
  // while offline (mapOverzoomInto). Decoding takes a share of each frame; the rest
  // follow in the next. With none to show, the status text says why.
  void drawTiles(const Cr& cr, int W, int H, double cwx, double cwy) {
    ++frame_;
    const int style = opt_[WADA_DESK_MAP_TOPO] ? 1 : 0, night = opt_[WADA_DESK_MAP_NIGHT] ? 1 : 0;
    if (style != tileStyle_ || night != tileNight_) {
      dropTiles();
      tileStyle_ = style;
      tileNight_ = night;
    }
    const int z = v_.zoom;
    int32_t x0, y0, x1, y1;
    viewTiles(W, H, cwx, cwy, x0, y0, x1, y1);
    struct Want {
      int32_t x, y;
      double d;
    };
    std::vector<Want> want;
    const double ccx = cwx / 256.0, ccy = cwy / 256.0;
    for (int32_t y = y0; y <= y1; ++y)
      for (int32_t x = x0; x <= x1; ++x)
        want.push_back({x, y, (x + 0.5 - ccx) * (x + 0.5 - ccx) + (y + 0.5 - ccy) * (y + 0.5 - ccy)});
    std::sort(want.begin(), want.end(), [](const Want& a, const Want& b) { return a.d < b.d; });
    if (want.size() > 160) want.resize(160);

    const double ts = 256.0 * k(), ox = W / 2.0 - cwx * k(), oy = H / 2.0 - cwy * k();
    decodeUs_ = 0;
    bool any = false, deferred = false;
    int missing = 0;
    for (const Want& w : want) {
      const double bx = ox + w.x * ts, by = oy + w.y * ts;
      if (const Tile* t = tile(z, w.x, w.y, true, deferred)) {
        paintTile(cr, *t, 0, 0, t->w, t->h, bx, by, bx + ts, by + ts);
        any = true;
        continue;
      }
      if (!missing_.count(tileKey(z, w.x, w.y))) continue;   // not looked for yet
      ++missing;   // a stand-in still counts: the tile itself is not there
      if (ts_.online) continue;   // online the map waits for the download
      for (int d = 1; d <= 3 && z - d >= WADA_DESK_MAP_ZOOM_MIN; ++d) {
        const Tile* a = tile(z - d, w.x >> d, w.y >> d, false, deferred);
        if (!a) continue;
        const int part = 1 << d;
        const double sw = (double)a->w / part, sh = (double)a->h / part;
        paintTile(cr, *a, (w.x & (part - 1)) * sw, (w.y & (part - 1)) * sh, sw, sh, bx, by, bx + ts, by + ts);
        any = true;
        break;
      }
    }
    tilesMissing_ = missing;
    tilesShown_ = any;
    if (deferred && !tileMore_.connected())
      tileMore_ = Glib::signal_idle().connect(sigc::mem_fun(*this, &MapPage::moreTiles));
    const size_t cap = std::max<size_t>(48, want.size() * 2);
    if (tiles_.size() > cap) {   // the least lately drawn go
      std::vector<std::pair<uint64_t, uint64_t>> old;
      for (const auto& e : tiles_)
        if (e.second.used != frame_) old.emplace_back(e.second.used, e.first);
      std::sort(old.begin(), old.end());
      const size_t drop = std::min(old.size(), tiles_.size() - cap);
      for (size_t i = 0; i < drop; ++i) tiles_.erase(old[i].second);
    }
    if (ts_.storage) wadaDeskMapPrefetch();   // after the view's own, so those come first
    if (any || deferred || want.empty()) return;
    centreText(cr, W, H,
               !ts_.storage ? tr("Map storage error.\nReflash the tiles partition.")
               : ts_.online ? tr("Downloading map tiles\xe2\x80\xa6\n\nKeep Wi-Fi connected.\nTiles appear as they "
                                 "arrive\nand are saved for offline use.")
                            : tr("No saved map tiles here.\n\nConnect to Wi-Fi (Settings \xe2\x86\x92 Wi-Fi)\nto "
                                 "download this area.\nSaved tiles stay available offline."));
  }

  bool moreTiles() {   // the next frame's share of the decoding
    redraw();
    return false;
  }

  void startTilePoll() {
    if (!tilePoll_.connected())
      tilePoll_ = Glib::signal_timeout().connect(sigc::mem_fun(*this, &MapPage::pollTiles), 300);
  }
  // While the map shows: a download landed, the count moved, Wi-Fi came or went.
  bool pollTiles() {
    if (!canvas_ || !canvas_->get_mapped()) return false;   // again when it shows (signal_map)
    WadaDeskMapTiles st{};
    wadaDeskMapTileState(st);
    const gint64 now = g_get_monotonic_time();
    bool again = wadaDeskMapTilesLanded() || st.online != ts_.online || st.storage != ts_.storage;
    // Now and then a gap is looked for again too, as each LVGL render does: a tile the
    // download queue had no room for is asked for again.
    if (!again && st.online && tilesMissing_ > 0 && now - missingAt_ >= 10 * G_USEC_PER_SEC) again = true;
    if (again) lookAgain();
    if (again || st.pending != ts_.pending) redraw();
    return true;
  }

  void centreText(const Cr& cr, int W, int H, const std::string& text) {
    const int lw = std::max(S.z(40), W - S.z(20));   // Pango centres each line in this
    Layout l = layout(*canvas_, text, f12(), lw, 0);
    l->set_alignment(Pango::ALIGN_CENTER);
    wd::draw(cr, l, std::round((W - lw) / 2.0), std::round((H - layoutH(l)) / 2.0), T.sub);
  }

  // ---- Drawing (renderMapMarkers, refreshMapInfoLabel) ----
  // A read-out in a corner of the canvas: black over a pale wash, as style_corner has it.
  void cornerText(const Cr& cr, const std::string& text, bool right, bool bottom) {
    Layout l = layout(*canvas_, text, f12());
    const int px = S.z(4), py = S.z(1), m = S.z(2);
    const int bw = layoutW(l) + 2 * px, bh = layoutH(l) + 2 * py;
    const double x = fx_ + (right ? cw_ - m - bw : m), y = fy_ + (bottom ? ch_ - m - bh : m);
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

  // The whole map, over its area (W by H): backdrop()'s.
  void paintMap(const Cr& cr) {
    const int W = fw_, H = fh_;
    color(cr, T.field);
    cr->paint();
    hits_.clear();
    wanted_ = drawn_ = 0;
    tilesShown_ = false;
    wadaDeskMapTileState(ts_);
    double sla = 0, slo = 0;
    const bool selfHas = wadaDeskSelfPosition(&sla, &slo);

    if (!centreSet()) {
      tilesMissing_ = 0;
      centreText(cr, W, H, tr("Map — set your location\nin Settings \xe2\x86\x92 Profile to\nshow the map here."));
    } else {
      double cwx, cwy;
      toWorld(v_.lat, v_.lon, v_.zoom, cwx, cwy);
      drawTiles(cr, W, H, cwx, cwy);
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

      // A message's route replay (drawRouteOverlay): amber segments, chain (each hop to
      // the next) or star (me to each echo), and a numbered dot per repeater revealed.
      if (route_.active && route_.n > 0) {
        const int reveal = std::min(route_.reveal, route_.n);
        double rx[WADA_DESK_ROUTE_MAX], ry[WADA_DESK_ROUTE_MAX];
        for (int i = 0; i < route_.n; ++i)
          if (route_.nodes[i].has_pos) screen(route_.nodes[i].lat, route_.nodes[i].lon, rx[i], ry[i]);
        cr->save();
        cr->set_line_width(S.z(3));
        cr->set_line_cap(Cairo::LINE_CAP_ROUND);
        color(cr, 0xFFC233);
        for (int i = 1; i < reveal; ++i) {
          const int a = route_.star ? 0 : i - 1;
          if (!route_.nodes[a].has_pos || !route_.nodes[i].has_pos) continue;
          cr->move_to(rx[a], ry[a]);
          cr->line_to(rx[i], ry[i]);
          cr->stroke();
        }
        for (int i = 0; i < reveal; ++i) {
          const WadaDeskRouteNode& nd = route_.nodes[i];
          if (!nd.has_pos || strcmp(nd.tag, "ME") == 0) continue;   // the crosshair marks me
          if (!onScreen(rx[i], ry[i], S.z(24))) continue;
          const bool latest = i == reveal - 1;
          const double r = S.z(latest ? 9 : 7);
          cr->arc(rx[i], ry[i], r, 0, 2 * M_PI);
          color(cr, latest ? 0xFFE08A : 0xFFC233);
          cr->fill_preserve();
          cr->set_line_width(S.z(2));
          color(cr, 0x000000);
          cr->stroke();
          Layout l = layout(*canvas_, nd.tag, f12());
          wd::draw(cr, l, std::round(rx[i] - layoutW(l) / 2.0), std::round(ry[i] - layoutH(l) / 2.0), 0x000000);
        }
        cr->restore();
      }

      // A message's coordinates: the red pin, there with the contacts off or capped, and
      // last so no contact hides it.
      double pla = 0, plo = 0;
      if (wadaDeskMapPin(&pla, &plo)) {
        double px, py;
        screen(pla, plo, px, py);
        if (onScreen(px, py, S.z(12))) {
          cr->arc(px, py, R, 0, 2 * M_PI);
          color(cr, PIN_COL);
          cr->fill();
          cr->arc(px, py, R - bw / 2, 0, 2 * M_PI);
          cr->set_line_width(bw);
          color(cr, PIN_EDGE);
          cr->stroke();
          hits_.push_back({PIN, px, py, -1});
        }
      }
      if (pick_) drawCrosshair(cr, std::round(W / 2.0), std::round(H / 2.0));
    }

    // The read-outs: this node's position bottom-left, the count (or how the tiles are
    // getting on) bottom-right, the tile under the centre top-left.
    char buf[64];
    if (opt_[WADA_DESK_MAP_COORDS]) {
      if (selfHas) snprintf(buf, sizeof buf, "%.4f, %.4f", sla, slo);
      else         snprintf(buf, sizeof buf, "%s", TR("GPS unset"));
      cornerText(cr, buf, false, true);
    }
    if (ts_.pending > 0)                       snprintf(buf, sizeof buf, "\xe2\x86\x93 %u downloading", ts_.pending);
    else if (tilesMissing_ > 0 && !ts_.online) snprintf(buf, sizeof buf, "Wi-Fi off, gaps");
    else if (wanted_ > drawn_)                 snprintf(buf, sizeof buf, TR("%d of %d on map"), drawn_, positioned_);
    else                                       snprintf(buf, sizeof buf, TR("%d on map"), positioned_);
    cornerText(cr, buf, true, true);
    if (opt_[WADA_DESK_MAP_TILEXYZ] && centreSet()) {
      double cwx, cwy;
      toWorld(v_.lat, v_.lon, v_.zoom, cwx, cwy);
      snprintf(buf, sizeof buf, "z%u  %u/%ld/%ld", (unsigned)v_.zoom, (unsigned)v_.zoom, (long)std::floor(cwx / 256.0),
               (long)std::floor(cwy / 256.0));
      cornerText(cr, buf, false, false);
    }

    // The zoom level: beside "+" a moment, or over the open slider.
    snprintf(buf, sizeof buf, TR("zoom %d"), v_.zoom);
    int x = 0, y = 0;
    if (flash_ && plus_->get_visible() && plus_->translate_coordinates(*canvas_, 0, 0, x, y))
      zoomChip(cr, buf, fx_ + x - S.z(6), fy_ + y + plus_->get_allocated_height() / 2.0, false);
    if (scale_->get_visible() && scale_->translate_coordinates(*canvas_, 0, 0, x, y)) {
      const double h = layoutH(layout(*canvas_, buf, f14())) + 2 * S.z(2);
      zoomChip(cr, buf, fx_ + x + scale_->get_allocated_width() / 2.0, fy_ + y - S.z(6) - h / 2.0, true);
    }
  }

  // ---- The pointer ----
  // The markers within reach of a point of the canvas (16 px, as the device's tap), this
  // node first.
  std::vector<Hit> hitsAt(double x, double y) const {
    std::vector<Hit> out;
    const double r = S.z(16);
    x += fx_;   // into the area's pixels, as the markers were drawn
    y += fy_;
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
    zoomAbout(z, fx_ + e->x, fy_ + e->y);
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
      if (hs[i].mesh_idx == PIN) {
        t += tr("POI");
        continue;
      }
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
      if (h.mesh_idx == PIN) {
        it.text = iconMarkup(ICON_NAV, tr("POI"));
      } else if (h.mesh_idx < 0) {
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

  // openMarkerPopupForContact: this node says where it is; a contact opens the map's sheet;
  // the pin, its card (openMapLocationMenu).
  void openMarker(const Hit& h, const GdkEvent* ev) {
    if (h.mesh_idx == PIN) {
      std::vector<MenuItem> items;
      MenuItem head, del;
      head.text = tr("POI");
      head.sensitive = false;
      del.text = tr("Delete");
      del.fn = [this] {
        wadaDeskMapRemovePin();
        redraw();
      };
      items.push_back(head);
      items.push_back(del);
      popupMenu(*canvas_, items, ev);
      return;
    }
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
    // The card's tiles (on a native build the card is a folder, WADA_CARD_DIR). The
    // tiles are dropped either way: the same z/x/y comes from somewhere else now.
    MenuItem sd;
    sd.text = tr("Tiles from SD card");
    sd.check = true;
    sd.checked = opt_[WADA_DESK_MAP_TILES_SD] != 0;
    sd.fn = [this] {
      wadaDeskSetMapOption(WADA_DESK_MAP_TILES_SD, opt_[WADA_DESK_MAP_TILES_SD] ? 0 : 1);
      dropTiles();
      optionChanged();
    };
    items.push_back(sd);
    if (opt_[WADA_DESK_MAP_TILES_SD] && !opt_[WADA_DESK_MAP_TOPO]) {
      char names[WADA_DESK_MAP_FILES_MAX][WADA_DESK_MAP_FILE_NAME];
      int sel = -1;
      const int n = wadaDeskMapFiles(names, WADA_DESK_MAP_FILES_MAX, &sel);
      if (n >= 0) {
        MenuItem files;
        char t[96];
        snprintf(t, sizeof t, "%s: %s", TR("Map file"), sel >= 0 ? names[sel] : TR("Folder tiles only"));
        files.text = utf8(t);
        for (int i = -1; i < n; ++i) {
          MenuItem it;
          it.text = i < 0 ? tr("Folder tiles only") : utf8(names[i]);
          it.radio = i == sel ? 1 : 0;
          it.fn = [this, i] {
            wadaDeskMapSelectFile(i);
            wadaDeskMapView(v_);   // into the file's zoom range
            syncSlider();
            dropTiles();
            optionChanged();
          };
          files.sub.push_back(it);
        }
        items.push_back(files);
      }
    }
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
    items.push_back(sep);
    MenuItem reload;
    reload.text = tr("Reload tiles in view");
    reload.fn = [this] { reloadTiles(); };
    items.push_back(reload);
    MenuItem about;
    about.text = tr("About / credits");
    about.fn = [this] { aboutMap(); };
    items.push_back(about);
    popupMenu(*gear_, items);
  }

  void optionChanged() {
    readOptions();
    applyZoomControls();
    refreshNodes();
    redraw();
    if (win()) win()->barsChanged();   // the status bar credits the map's style
  }

  // mapReloadVisibleTiles: the tiles in view, and the zooms either side, downloaded anew.
  void reloadTiles() {
    int32_t x0 = 0, y0 = 0, x1 = -1, y1 = -1;
    if (centreSet()) {
      double cwx, cwy;
      toWorld(v_.lat, v_.lon, v_.zoom, cwx, cwy);
      viewTiles((int)frameW(), (int)frameH(), cwx, cwy, x0, y0, x1, y1);
    }
    wadaDeskMapReloadTiles(v_.zoom, x0, y0, x1, y1);   // toasts how it went
    dropTiles();
    redraw();
  }

  void aboutMap() {   // mapOptInfoCb: the attribution, and how the tiles work
    if (!win()) return;
    std::vector<char> text(4096);
    wadaDeskMapCredits(text.data(), text.size());
    auto* d = new Gtk::MessageDialog(*win(), tr("About the map"), false, Gtk::MESSAGE_OTHER, Gtk::BUTTONS_CLOSE, true);
    d->set_secondary_text(utf8(text.data()));
    d->signal_response().connect([d](int) {
      d->hide();
      Glib::signal_idle().connect_once([d] { delete d; });
    });
    d->show();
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
    redraw();
    char msg[160];
    snprintf(msg, sizeof msg, TR("Centered on %s"), name.empty() ? "contact" : name.c_str());
    if (win()) win()->toast(msg, true, 1200);
  }
};

}  // namespace

Page* makeMap() { return Gtk::manage(new MapPage()); }

void mapPick() {
  if (!wadaDeskMapPickBegin()) return;
  s_pickPending = true;
  later([] {
    if (MainWindow* w = win()) w->showTab(TAB_MAP);
  });
}

}  // namespace wd
