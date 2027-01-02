// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): Home, drawn as UITask.cpp's Home widgets are (hwStatSet,
// hwCardSet, hwClockUpdate, hwAdvertBuild) on a grid four across and three down. A
// desktop has no battery, RAM or GPS of its own, so its cards are the ones the
// bridge fills: the clock, contacts, unread, mentions, the radio, the position, the
// link (with the MQTT bridge, as Links has it), the device (its battery where the
// build has one, as the Cardputer Zero's does, else the version) and the two adverts.
// They are arranged as the device's widgets are: hold or right-click a card for its
// size, Move and Remove, tap a free cell to add one; the layout is saved ("home_gtk").
// Tapping the Home tab again swaps them for the app drawer (renderAppDrawer), and the
// tools the drawer opens (Signal, Discover, the Store, a Lua app) show over it.
#include "pages.h"

#include <algorithm>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>

#include "i18n.h"
#include "ui_icons.h"

namespace wd {

namespace {

constexpr int COLS = 4, ROWS = 3;

// hwFitFont: the biggest face `txt` fits in, the figures' 28 px one first (a card two
// cells high tries bigger ones before it, as the device's Large widgets do).
Font fitFont(Gtk::Widget& w, const std::string& txt, int maxW, int maxH, bool tall = false) {
  if (tall)
    for (const Font& f : {font(S.z(56), MED), font(S.z(42), MED)})
      if (lineH(w, f) <= maxH && textW(w, txt, f) <= maxW) return f;
  const Font faces[] = {font(std::max(S.z(28), S.f16()), MED), f16(SEMI), f14(SEMI), f12()};
  for (const Font& f : faces)
    if (lineH(w, f) <= maxH && textW(w, txt, f) <= maxW) return f;
  return f12();
}

std::string fmt(const char* f, ...) __attribute__((format(printf, 1, 2)));
std::string fmt(const char* f, ...) {
  char b[160];
  va_list ap;
  va_start(ap, f);
  vsnprintf(b, sizeof b, f, ap);
  va_end(ap);
  return b;
}

// What a card shows. STAT: a figure (icon beside it) over a caption. WIDE: an icon and
// a title, a tag at the right, a detail line. CLOCK: the time over the date line.
// TILE: a tinted chip with the icon, a name and a caption under it.
struct Face {
  const char* glyph = nullptr;
  uint32_t glyphCol = 0;
  std::string a, b, c;
  uint32_t aCol = 0, bCol = 0;
  bool operator==(const Face& o) const {
    return glyph == o.glyph && glyphCol == o.glyphCol && a == o.a && b == o.b && c == o.c && aCol == o.aCol &&
           bCol == o.bCol;
  }
};

// A place on Home's grid, sw cells across and sh down: a card, or an empty cell. As
// wide as the device's cells, a little more: the grid stays that size and in the
// middle of a big window, and gives up room down to the device's smallest cells.
class HomeTile : public Painted {
public:
  HomeTile(int sw, int sh) : sw_(sw), sh_(sh) { set_vexpand(true); }

protected:
  int sw_, sh_;

  void get_preferred_width_vfunc(int& min, int& nat) const override {
    const int gap = S.sc(6);
    min = S.z(76) * sw_ + gap * (sw_ - 1);
    nat = S.z(200) * sw_ + gap * (sw_ - 1);
  }
  void get_preferred_height_for_width_vfunc(int width, int& min, int& nat) const override {
    auto* self = const_cast<HomeTile*>(this);
    const int gap = S.sc(6);
    const int cell = (width - gap * (sw_ - 1)) / sw_;
    const int min1 = lineH(*self, f16(SEMI)) + lineH(*self, f12()) + 2 * S.sc(6);
    const int nat1 = std::clamp(cell * 5 / 8, min1, std::max(min1, S.z(140)));
    min = min1 * sh_ + gap * (sh_ - 1);
    nat = nat1 * sh_ + gap * (sh_ - 1);
  }
  void get_preferred_height_vfunc(int& min, int& nat) const override {
    int wmin = 0, wnat = 0;
    get_preferred_width_vfunc(wmin, wnat);
    get_preferred_height_for_width_vfunc(wnat, min, nat);
  }
};

// A free cell: a "+" under the pointer (tap it to add a widget there), and while a
// widget is being moved, a place it can go.
class HomeCell : public HomeTile {
public:
  const int col, row;
  const bool target;
  HomeCell(int c, int r, bool moving) : HomeTile(1, 1), col(c), row(r), target(moving) {
    setClickable(true);
    set_tooltip_text(moving ? tr("Pick a place") : tr("Add a widget"));
  }

protected:
  void paint(const Cr& cr, int w, int h) override {
    if (!target && !hovered()) return;
    rrect(cr, 1, 1, w - 2, h - 2, S.sc(12));
    if (target && (hovered() || pressed())) {
      color(cr, T.glow, 0.18);
      cr->fill_preserve();
    }
    color(cr, target ? T.glow : T.tertiary, target ? 0.9 : 0.7);
    cr->set_dash(std::vector<double>{(double)S.sc(4), (double)S.sc(4)}, 0);
    cr->set_line_width(1.5);
    cr->stroke();
    cr->unset_dash();
    if (!target) icon(cr, *this, UI_ICON_PLUS, w / 2.0, h / 2.0, S.icon(), T.tertiary);
  }
};

class HomeCard : public HomeTile {
public:
  enum Kind { STAT, WIDE, CLOCK, TILE };
  HomeCard(Kind k, int sw, int sh, bool bigTitle = false) : HomeTile(sw, sh), kind_(k), big_(bigTitle) {}

  void set(const Face& f) {
    if (f == face_) return;
    face_ = f;
    queue_draw();
  }
  void tap(std::function<void()> fn, const std::string& tip) {
    on_click = std::move(fn);
    setClickable(true);
    tappable_ = true;
    set_tooltip_text(tip);
  }

protected:
  void paint(const Cr& cr, int w, int h) override {
    const double r = S.sc(12);
    if (pressed() && tappable_) {
      rrect(cr, 0, 0, w, h, r);
      color(cr, T.glass && !T.high_contrast ? mix(T.panel, T.glow, 70)
                : T.high_contrast           ? T.control_pressed
                                            : T.control);
      cr->fill();
    } else {
      card(cr, 0, 0, w, h, r);
      if (hovered() && tappable_) {
        rrect(cr, 0, 0, w, h, r);
        color(cr, T.text, 0.05);
        cr->fill();
      }
    }
    const int pad = S.sc(6), pw = w - 2 * pad, ph = h - 2 * pad;
    if (pw <= 0 || ph <= 0) return;
    cr->translate(pad, pad);
    switch (kind_) {
      case STAT:  stat(cr, pw, ph); break;
      case WIDE:  wide(cr, pw); break;
      case CLOCK: clock(cr, pw, ph); break;
      case TILE:  tileFace(cr, pw, ph); break;
    }
  }

private:
  Kind kind_;
  bool big_, tappable_ = false;
  Face face_;

  void stat(const Cr& cr, int pw, int ph) {
    const Face& f = face_;
    const Font cf = f12();
    const int capH = f.b.empty() ? 0 : lineH(*this, cf);
    const int ic = f.glyph ? S.icon() : 0, icW = f.glyph ? ic + S.sc(4) : 0;
    const Font ff = fitFont(*this, f.a, pw - icW, ph - capH, sh_ > 1);
    Layout fl = layout(*this, f.a, ff, std::max(1, pw - icW));
    const int fw = std::min(layoutW(fl), pw - icW), fh = lineH(*this, ff);
    const int y0 = std::max(0, (ph - fh - capH) / 2), x0 = std::max(0, (pw - icW - fw) / 2);
    if (f.glyph) icon(cr, *this, f.glyph, x0 + ic / 2.0, y0 + fh / 2.0, ic, f.glyphCol);
    wd::draw(cr, fl, x0 + icW, y0, f.aCol);
    if (capH) {
      Layout cl = layout(*this, f.b, cf, pw);
      wd::draw(cr, cl, std::round((pw - layoutW(cl)) / 2.0), y0 + fh, T.sub);
    }
  }

  // hwCardBuild / hwCardSet: the title keeps its width, and the tag has what is left
  // (a short one shows whole or not at all; a long one may be cut).
  void wide(const Cr& cr, int pw) {
    const Face& f = face_;
    const Font tf = big_ ? f16(SEMI) : f14(SEMI), df = f12();
    const int th = lineH(*this, tf), dh = lineH(*this, df);
    int x = 0;
    if (f.glyph) {
      icon(cr, *this, f.glyph, S.icon() / 2.0, th / 2.0, S.icon(), f.glyphCol);
      x = S.icon() + S.sc(4);
    }
    const int titleW = std::min(pw - x, textW(*this, f.a, tf));
    const int room = pw - x - titleW - S.sc(6);
    const int tagW = f.b.empty() ? 0 : textW(*this, f.b, df);
    const bool showTag = tagW && (room >= tagW || (tagW > S.sc(60) && room >= S.sc(40)));
    const int tagShown = showTag ? std::min(tagW, room) : 0;
    Layout tl = layout(*this, f.a, tf, std::max(1, showTag ? pw - x - tagShown - S.sc(6) : pw - x));
    wd::draw(cr, tl, x, 0, f.aCol);
    if (showTag) {
      Layout gl = layout(*this, f.b, df, tagShown);
      wd::draw(cr, gl, pw - layoutW(gl), (th - dh) / 2.0, f.bCol);
    }
    if (!f.c.empty()) {
      Layout dl = layout(*this, f.c, df, pw);
      wd::draw(cr, dl, 0, th, T.sub);
    }
  }

  void clock(const Cr& cr, int pw, int ph) {
    const Face& f = face_;
    const Font df = f12();
    const int capH = lineH(*this, df);
    const Font ff = fitFont(*this, T.clock12h ? "88:88 PM" : "88:88", pw, ph - capH, sh_ > 1);
    const int th = lineH(*this, ff);
    const int y0 = std::max(0, (ph - th - capH) / 2);
    wd::draw(cr, layout(*this, f.a, ff, pw), 0, y0, f.aCol);
    wd::draw(cr, layout(*this, f.b, df, pw), 0, y0 + th, T.sub);
  }

  // hwAdvertBuild: laid out like the app shortcut tiles. This Home always has both
  // adverts, so the caption that tells them apart ("nearby", "flood") takes room from
  // the chip rather than giving way to it.
  void tileFace(const Cr& cr, int pw, int ph) {
    const Face& f = face_;
    const Font lf = f12();
    const int labH = lineH(*this, lf);
    int chip = std::clamp(std::min(ph - labH - S.sc(4), pw - S.sc(8)), S.sc(20), S.sc(40));
    if (!f.b.empty()) chip = std::max(S.sc(20), std::min(chip, ph - 2 * labH - S.sc(6)));
    const bool cap = !f.b.empty() && ph >= chip + 2 * labH + S.sc(6);
    const int y0 = std::max(0, (ph - chip - labH - S.sc(4) - (cap ? labH : 0)) / 2);
    const double cx = std::round((pw - chip) / 2.0), rr = chip * 28 / 100.0;
    const uint32_t col = T.high_contrast ? T.text : f.glyphCol;
    tile(cr, cx, y0, chip, rr, col);
    if (T.high_contrast) {
      rrect(cr, cx + 1, y0 + 1, chip - 2, chip - 2, rr);
      color(cr, col);
      cr->set_line_width(2);
      cr->stroke();
    }
    const int ipx = chip >= S.sc(30) ? S.icon() * 5 / 4 : S.icon();
    icon(cr, *this, f.glyph, cx + chip / 2.0, y0 + chip / 2.0, ipx, col);
    Layout nl = layout(*this, f.a, lf, pw);
    wd::draw(cr, nl, std::round((pw - layoutW(nl)) / 2.0), y0 + chip + S.sc(4), T.text);
    if (cap) {
      Layout cl = layout(*this, f.b, lf, pw);
      wd::draw(cr, cl, std::round((pw - layoutW(cl)) / 2.0), y0 + chip + S.sc(4) + labH, T.sub);
    }
  }
};

// hwAdvertTap's ring: it rolls out from the card that sent the advert and fades.
class Rings : public Gtk::DrawingArea {
public:
  void start(Gtk::Widget& from) {
    int x = 0, y = 0;
    if (!from.translate_coordinates(*this, 0, 0, x, y)) return;
    rings_.push_back({x, y, from.get_allocated_width(), from.get_allocated_height(), g_get_monotonic_time()});
    if (!ticking_) {
      ticking_ = true;
      add_tick_callback([this](const Glib::RefPtr<Gdk::FrameClock>&) {
        const gint64 now = g_get_monotonic_time();
        rings_.erase(std::remove_if(rings_.begin(), rings_.end(), [now](const Ring& r) { return now - r.t0 >= kDur; }),
                     rings_.end());
        queue_draw();
        ticking_ = !rings_.empty();
        return ticking_;
      });
    }
    queue_draw();
  }

protected:
  bool on_draw(const Cr& cr) override {
    const gint64 now = g_get_monotonic_time();
    for (const Ring& r : rings_) {
      const double t = std::clamp((now - r.t0) / (double)kDur, 0.0, 1.0);
      const double v = 1 - std::pow(1 - t, 3);   // ease out
      const double ow = v * S.sc(10);
      if (ow < 0.5) continue;
      rrect(cr, r.x - ow / 2, r.y - ow / 2, r.w + ow, r.h + ow, S.sc(12) + ow / 2);
      color(cr, T.glow, 1 - v);
      cr->set_line_width(ow);
      cr->stroke();
    }
    return true;
  }

private:
  static constexpr gint64 kDur = 700000;   // µs
  struct Ring { int x, y, w, h; gint64 t0; };
  std::vector<Ring> rings_;
  bool ticking_ = false;
};

// hwLocator: the Maidenhead square, six characters.
std::string locator(double lat, double lon) {
  double x = std::clamp(lon + 180.0, 0.0, 359.999), y = std::clamp(lat + 90.0, 0.0, 179.999);
  char o[7];
  o[0] = (char)('A' + (int)(x / 20));
  o[1] = (char)('A' + (int)(y / 10));
  x = std::fmod(x, 20.0);
  y = std::fmod(y, 10.0);
  o[2] = (char)('0' + (int)(x / 2));
  o[3] = (char)('0' + (int)y);
  x = std::fmod(x, 2.0);
  y = std::fmod(y, 1.0);
  o[4] = (char)('a' + (int)(x * 12));
  o[5] = (char)('a' + (int)(y * 24));
  o[6] = 0;
  return o;
}

std::string bwText(float bw) {   // hwFmtBw
  if (std::fabs(bw - std::round(bw)) < 0.05f) return std::to_string((int)std::lround(bw));
  return fmt("%.1f", (double)bw);
}

// ---- The layout (hwRec, hwRectFits, hwFirstFree, as the device's Home has them) ------
// What goes where on the four by three. The desktop's own cards, not the device's
// widgets (most of those read hardware a desktop has not got), arranged the same way:
// hold or right-click one for its size, Move and Remove; tap a free cell to add one.
enum HomeKind : uint8_t {   // saved in the layout blob: append only, never renumber
  HK_NONE = 0,
  HK_CLOCK, HK_CONTACTS, HK_UNREAD, HK_RADIO, HK_POSITION, HK_ADVERT, HK_FLOOD, HK_LINK, HK_DEVICE, HK_MENTIONS,
  HK_COUNT
};
enum : uint8_t { SZ_S = 0, SZ_M = 1, SZ_L = 2 };   // one cell, two across, two by two
constexpr int kSpanW[3] = {1, 2, 2}, kSpanH[3] = {1, 1, 2};
const char* const kSizeName[3] = {"Small", "Medium", "Large"};
constexpr uint8_t SZ(int s) { return (uint8_t)(1u << s); }

struct KindDef {
  const char* name;   // the English key, tr() where it shows
  uint8_t sizes, def;
  HomeCard::Kind face;
  bool bigTitle;
};
const KindDef& kindDef(uint8_t k) {
  static const KindDef d[HK_COUNT] = {
      {"", 0, SZ_S, HomeCard::STAT, false},
      {"Clock", SZ(SZ_S) | SZ(SZ_M) | SZ(SZ_L), SZ_M, HomeCard::CLOCK, false},
      {"Contacts", SZ(SZ_S) | SZ(SZ_M) | SZ(SZ_L), SZ_S, HomeCard::STAT, false},
      {"Unread", SZ(SZ_S) | SZ(SZ_M) | SZ(SZ_L), SZ_S, HomeCard::STAT, false},
      {"Radio", SZ(SZ_M) | SZ(SZ_L), SZ_M, HomeCard::WIDE, true},
      {"Position", SZ(SZ_S) | SZ(SZ_M) | SZ(SZ_L), SZ_S, HomeCard::STAT, false},
      {"Advert", SZ(SZ_S) | SZ(SZ_M), SZ_S, HomeCard::TILE, false},
      {"Flood advert", SZ(SZ_S) | SZ(SZ_M), SZ_S, HomeCard::TILE, false},
      {"Links", SZ(SZ_M) | SZ(SZ_L), SZ_M, HomeCard::WIDE, false},
      {"Device", SZ(SZ_S) | SZ(SZ_M) | SZ(SZ_L), SZ_S, HomeCard::STAT, false},
      {"Mentions", SZ(SZ_S) | SZ(SZ_M) | SZ(SZ_L), SZ_S, HomeCard::STAT, false},
  };
  return d[k < HK_COUNT ? k : 0];
}

struct Slot { uint8_t kind, col, row, size; };
using Grid = std::vector<Slot>;

bool fits(const Grid& L, uint8_t skip, int col, int row, int size) {
  const int sw = kSpanW[size], sh = kSpanH[size];
  if (col < 0 || row < 0 || col + sw > COLS || row + sh > ROWS) return false;
  for (const Slot& s : L) {
    if (s.kind == skip) continue;
    if (col < s.col + kSpanW[s.size] && s.col < col + sw && row < s.row + kSpanH[s.size] && s.row < row + sh)
      return false;
  }
  return true;
}
bool firstFree(const Grid& L, uint8_t skip, int size, int& col, int& row) {
  for (int y = 0; y < ROWS; ++y)
    for (int x = 0; x < COLS; ++x)
      if (fits(L, skip, x, y, size)) {
        col = x;
        row = y;
        return true;
      }
  return false;
}
Slot* slotOf(Grid& L, uint8_t kind) {
  for (Slot& s : L)
    if (s.kind == kind) return &s;
  return nullptr;
}

// The cards Home had before it could be arranged: still the one it starts with.
Grid defaultLayout() {
  return {{HK_CLOCK, 0, 0, SZ_M},  {HK_CONTACTS, 2, 0, SZ_S}, {HK_UNREAD, 3, 0, SZ_S},
          {HK_RADIO, 0, 1, SZ_M},  {HK_POSITION, 2, 1, SZ_S}, {HK_ADVERT, 3, 1, SZ_S},
          {HK_LINK, 0, 2, SZ_M},   {HK_DEVICE, 2, 2, SZ_S},   {HK_FLOOD, 3, 2, SZ_S}};
}

constexpr uint8_t kLayoutVer = 1;
// The saved layout: a version, a count, then kind, column, row and size each. A card
// that no longer fits (or is not known) is left out; none saved is the default.
Grid loadLayout() {
  uint8_t b[2 + 4 * HK_COUNT];
  const size_t n = wadaDeskHomeLayoutGet(b, sizeof b);
  if (n < 2 || b[0] != kLayoutVer || n != 2 + 4 * (size_t)b[1]) return defaultLayout();
  Grid L;
  for (int i = 0; i < b[1]; ++i) {
    const uint8_t* r = b + 2 + 4 * i;
    const Slot s{r[0], r[1], r[2], r[3]};
    if (s.kind == HK_NONE || s.kind >= HK_COUNT || s.size > SZ_L || !(kindDef(s.kind).sizes & SZ(s.size))) continue;
    if (slotOf(L, s.kind) || !fits(L, HK_NONE, s.col, s.row, s.size)) continue;
    L.push_back(s);
  }
  return L;
}
void saveLayout(const Grid& L) {
  uint8_t b[2 + 4 * HK_COUNT];
  b[0] = kLayoutVer;
  b[1] = (uint8_t)std::min<size_t>(L.size(), HK_COUNT);
  for (int i = 0; i < b[1]; ++i) {
    uint8_t* r = b + 2 + 4 * i;
    r[0] = L[i].kind;
    r[1] = L[i].col;
    r[2] = L[i].row;
    r[3] = L[i].size;
  }
  wadaDeskHomeLayoutSet(b, 2 + 4 * (size_t)b[1]);
}

// ---- The app drawer (renderAppDrawer, addAppTile) -----------------------------------
bool sameApps(const std::vector<WadaDeskApp>& a, const std::vector<WadaDeskApp>& b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); ++i)
    if (a[i].act != b[i].act || strcmp(a[i].label, b[i].label) != 0 || a[i].glyph != b[i].glyph ||
        a[i].color != b[i].color || a[i].badge != b[i].badge || a[i].hideable != b[i].hideable ||
        a[i].removable != b[i].removable)
      return false;
  return true;
}

// One launcher tile: a tinted chip with the icon, the name under it, a count at the
// chip's corner.
class AppTile : public Painted {
public:
  AppTile(const WadaDeskApp& a, bool big) : app_(a), big_(big) {
    setClickable(true);
    set_tooltip_text(utf8(a.label));
  }
  const WadaDeskApp& app() const { return app_; }
  static int heightOf(Gtk::Widget& w, bool big) {
    return S.sc(big ? 48 : 34) + lineH(w, big ? f14() : f12()) + 10;
  }

protected:
  int heightFor(int) override { return heightOf(*this, big_); }
  int widthWanted() override { return S.sc(big_ ? 64 : 48); }

  void paint(const Cr& cr, int w, int h) override {
    if (pressed() || (hovered() && !T.high_contrast)) {
      rrect(cr, 0, 0, w, h, 12);
      if (pressed()) color(cr, T.high_contrast ? T.control_pressed : T.control);
      else           color(cr, T.text, 0.05);
      cr->fill();
    }
    if (T.high_contrast && (pressed() || hovered())) {
      rrect(cr, 1, 1, w - 2, h - 2, 12);
      color(cr, T.border);
      cr->set_line_width(2);
      cr->stroke();
    }
    const Font lf = big_ ? f14() : f12();
    const int labH = lineH(*this, lf);
    const int chip = std::max(26, std::min({S.sc(big_ ? 48 : 34), h - labH - 10, w - 10}));
    const double cx = std::round((w - chip) / 2.0), cy = 4, rr = chip * 28 / 100.0;
    const uint32_t col = app_.color;
    if (T.high_contrast) {
      rrect(cr, cx + 1, cy + 1, chip - 2, chip - 2, rr);
      color(cr, col);
      cr->set_line_width(2);
      cr->stroke();
    } else {
      rrect(cr, cx, cy, chip, chip, rr);
      color(cr, col, T.tint / 255.0);
      cr->fill();
      if (T.neon) {
        rrect(cr, cx + 0.5, cy + 0.5, chip - 1, chip - 1, rr);
        color(cr, col, 200 / 255.0);
        cr->set_line_width(1);
        cr->stroke();
      }
    }
    const int ipx = chip >= 30 ? S.icon() * 5 / 4 : S.icon();
    if (app_.glyph) icon(cr, *this, app_.glyph, cx + chip / 2.0, cy + chip / 2.0, ipx, col);
    Layout nl = layout(*this, utf8(app_.label), lf, std::max(1, w - 4));
    wd::draw(cr, nl, std::round((w - layoutW(nl)) / 2.0), cy + chip + 4, mix(T.text, T.sub, 200));
    if (app_.badge) {
      const bool update = app_.badge < 0;
      const std::string txt = update ? "!" : app_.badge > 99 ? "99+" : std::to_string(app_.badge);
      const uint32_t bg = T.high_contrast ? T.danger : update ? 0xE2403A : T.glow;
      const uint32_t fg = T.high_contrast || update ? 0xFFFFFF : T.on_glow;
      const double right = std::min<double>(w, cx + chip + S.z(8));
      pill(cr, *this, txt, right, cy + S.z(4), bg, fg);
    }
  }

private:
  WadaDeskApp app_;
  bool big_;
};

// The grid: as many columns as fit (3 to 8, one fewer with Large tiles), fewer while a
// name would not fit its tile.
class Drawer : public Gtk::ScrolledWindow {
public:
  std::function<void(const WadaDeskApp&, AppTile&)> open;
  std::function<void(const WadaDeskApp&, AppTile&, GdkEventButton*)> menu;

  Drawer() {
    set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
    set_shadow_type(Gtk::SHADOW_NONE);
    set_overlay_scrolling(true);
    set_vexpand(true);
    set_hexpand(true);
    grid_.set_column_homogeneous(true);
    grid_.set_row_spacing(4);
    grid_.set_column_spacing(4);
    grid_.set_valign(Gtk::ALIGN_START);
    grid_.property_margin() = 8;
    grid_.set_margin_top(4);
    add(grid_);
  }

  // The tiles again when the list changed (or `force`).
  void refresh(bool force) {
    std::vector<WadaDeskApp> a(WADA_DESK_MAX_APPS);
    a.resize(std::max(0, wadaDeskApps(a.data(), (int)a.size())));
    const bool big = wadaDeskAppGridLarge();
    if (!force && big == big_ && sameApps(a, apps_)) return;
    apps_ = std::move(a);
    big_ = big;
    for (Gtk::Widget* c : grid_.get_children()) {
      grid_.remove(*c);
      delete c;
    }
    tiles_.clear();
    for (const WadaDeskApp& app : apps_) {
      auto* t = Gtk::manage(new AppTile(app, big_));
      t->on_click = [this, t] {
        if (open) open(t->app(), *t);
      };
      if (app.hideable || app.removable)
        t->on_menu = [this, t](GdkEventButton* e) {
          if (menu) menu(t->app(), *t, e);
        };
      tiles_.push_back(t);
    }
    cols_ = 0;
    place(get_allocated_width());
  }

protected:
  void on_size_allocate(Gtk::Allocation& a) override {
    Gtk::ScrolledWindow::on_size_allocate(a);
    if (columnsFor(a.get_width()) != cols_) {
      const int w = a.get_width();
      later([this, w] { place(w); });
    }
  }

private:
  Gtk::Grid grid_;
  std::vector<WadaDeskApp> apps_;
  std::vector<AppTile*> tiles_;
  bool big_ = false;
  int cols_ = 0;

  int columnsFor(int w) {
    if (w <= 1) return cols_ ? cols_ : 4;
    const int gw = w - 16;
    int cols = std::clamp(w / S.sc(76), 3, 8);
    if (big_) cols = std::max(3, cols - 1);
    int widest = 0;
    for (const WadaDeskApp& a : apps_) widest = std::max(widest, textW(*this, utf8(a.label), big_ ? f14() : f12()));
    while (cols > 3 && (gw - (cols - 1) * 4) / cols - 2 < widest) --cols;
    return cols;
  }

  void place(int w) {
    const int cols = columnsFor(w);
    if (cols == cols_ && !tiles_.empty() && tiles_[0]->get_parent()) return;
    cols_ = cols;
    for (AppTile* t : tiles_)
      if (t->get_parent()) grid_.remove(*t);
    for (size_t i = 0; i < tiles_.size(); ++i) grid_.attach(*tiles_[i], (int)i % cols, (int)i / cols, 1, 1);
    // A short last row keeps the tiles the width of the full ones.
    for (int c = (int)tiles_.size(); c < cols; ++c) {
      auto* gap = Gtk::manage(new Gtk::Box());
      gap->set_hexpand(true);
      grid_.attach(*gap, c, 0, 1, 1);
    }
    grid_.show_all();
  }
};

class HomePage;
HomePage* s_home = nullptr;

class HomePage : public Page {
public:
  enum Mode { WIDGETS, DRAWER, TOOL };

  HomePage() {
    s_home = this;
    mode_ = wadaDeskHomeIsDrawer() ? DRAWER : WIDGETS;
  }
  ~HomePage() override {
    if (s_home == this) s_home = nullptr;
  }

  void build() override {
    // An open tool lives on through a rebuild (a theme change): it is built again.
    Page* keep = tool_;
    if (keep && keep->get_parent()) keep->get_parent()->remove(*keep);
    clear();
    stack_ = Gtk::manage(new Gtk::Stack());
    stack_->set_transition_type(Gtk::STACK_TRANSITION_TYPE_NONE);
    auto* ov = Gtk::manage(new Gtk::Overlay());
    grid_ = Gtk::manage(new Gtk::Grid());
    grid_->set_row_homogeneous(true);
    grid_->set_column_homogeneous(true);
    grid_->set_row_spacing(S.sc(6));
    grid_->set_column_spacing(S.sc(6));
    grid_->set_halign(Gtk::ALIGN_CENTER);
    grid_->set_valign(Gtk::ALIGN_CENTER);
    grid_->property_margin() = S.sc(6);
    if (!loaded_) {
      lay_ = loadLayout();
      loaded_ = true;
    }

    rings_ = Gtk::manage(new Rings());
    ov->add(*grid_);
    addPassThrough(*ov, *rings_);
    stack_->add(*ov, "widgets");

    drawer_ = Gtk::manage(new Drawer());
    drawer_->open = [this](const WadaDeskApp& a, AppTile& t) { launch(a, t); };
    drawer_->menu = [this](const WadaDeskApp& a, AppTile& t, GdkEventButton* e) { tileMenu(a, t, e); };
    stack_->add(*drawer_, "drawer");
    toolBox_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL));
    stack_->add(*toolBox_, "tool");
    if (keep) {
      keep->build();
      toolBox_->pack_start(*keep, true, true);
    }
    pack_start(*stack_, true, true);
    place();
    show_all();
    refreshAll();
    drawer_->refresh(true);
    setMode(tool_ ? TOOL : mode_ == TOOL ? DRAWER : mode_);
  }

  void update(const WadaDeskGens& g, bool force) override {
    if (mode_ == TOOL && tool_) tool_->update(g, force);
    refreshAll();
    if (drawer_) drawer_->refresh(false);
  }
  void tick() override {
    if (mode_ == TOOL && tool_) tool_->tick();
    refreshAll();
    if (drawer_ && mode_ == DRAWER) drawer_->refresh(false);
  }
  // The pref Home is the drawer opens it on the drawer each time (UITask's showHome).
  void shown() override {
    if (mode_ == WIDGETS && wadaDeskHomeIsDrawer()) setMode(DRAWER);
    if (mode_ == TOOL && tool_) tool_->shown();
  }
  bool back() override {
    if (moving_ != HK_NONE) {   // Back leaves Move, as it leaves Arrange on the device
      endMove();
      return true;
    }
    if (mode_ == TOOL) {
      if (tool_ && tool_->back()) return true;
      closeTool();
      return true;
    }
    if (mode_ == DRAWER) {
      setMode(WIDGETS);
      return true;
    }
    return false;
  }
  bool key(GdkEventKey* e) override { return mode_ == TOOL && tool_ && tool_->key(e); }
  void left() override {
    if (moving_ != HK_NONE) endMove();
  }

  void opens(bool drawer) {
    if (mode_ != TOOL) setMode(drawer ? DRAWER : WIDGETS);
  }
  void toggle() {
    if (mode_ == TOOL) closeTool();
    else setMode(mode_ == DRAWER ? WIDGETS : DRAWER);
  }

  // The tool over the drawer goes, and the drawer shows again (deleted after the
  // handler that asked: it may be the tool's own).
  void closeTool() {
    Page* t = tool_;
    tool_ = nullptr;
    setMode(DRAWER);
    if (t) {
      if (t->get_parent()) t->get_parent()->remove(*t);
      later([t] { delete t; });
    }
  }

private:
  Mode mode_ = WIDGETS;
  Gtk::Stack* stack_ = nullptr;
  Drawer* drawer_ = nullptr;
  Gtk::Box* toolBox_ = nullptr;
  Page* tool_ = nullptr;

  void setMode(Mode m) {
    mode_ = m;
    if (!stack_) return;
    stack_->set_visible_child(m == WIDGETS ? "widgets" : m == DRAWER ? "drawer" : "tool");
    if (m == DRAWER && drawer_) drawer_->refresh(false);
  }

  void openTool(Page* p) {
    if (!p) return;
    if (tool_) closeTool();
    tool_ = p;
    p->build();
    toolBox_->pack_start(*p, true, true);
    p->show_all();
    setMode(TOOL);
    p->shown();
  }

  // appLaunch, as far as the desktop goes: the tabs it has, the tools over the drawer.
  void launch(const WadaDeskApp& a, AppTile& t) {
    MainWindow* w = win();
    if (!w) return;
    const int act = a.act;
    const std::string name = utf8(a.label);
    if (act == WADA_DESK_APP_POWER) {   // the desktop's power menu: quitting
      popupMenu(t, {{tr("Quit"), [w] {
                      if (auto app = w->get_application()) app->quit();
                    }}});
      return;
    }
    later([this, w, act, name] {
      switch (act) {
        case WADA_DESK_APP_CHATS:
        case WADA_DESK_APP_MENTIONS: w->showTab(TAB_CHATS); break;
        case WADA_DESK_APP_CONTACTS: w->showTab(TAB_CONTACTS); break;
        case WADA_DESK_APP_MAP: w->showTab(TAB_MAP); break;
        case WADA_DESK_APP_SETTINGS: w->showTab(TAB_SETTINGS); break;
        case WADA_DESK_APP_HOME: setMode(WIDGETS); break;
        case WADA_DESK_APP_ADVERT: openSettings(SET_ADVERT); break;
        case WADA_DESK_APP_SIGNAL: openTool(makeSignalApp()); break;
        case WADA_DESK_APP_DISCOVER: openTool(makeDiscoverApp()); break;
        case WADA_DESK_APP_STORE: openTool(makeStoreApp()); break;
#if defined(WADA_GTK_ZERO)
        case WADA_DESK_APP_REMOTE: openTool(makeRemoteApp()); break;
#endif
        case WADA_DESK_APP_WEB: openTool(makeLuaApp(act, name)); break;   // the Reader, in the LVGL canvas
        default:
          if (act >= WADA_DESK_APP_LUA) openTool(makeLuaApp(act, name));
          break;
      }
      w->poke();
    });
  }

  // luaTileLongPressCb: a Lua app comes off the card, a built-in tool off the drawer.
  void tileMenu(const WadaDeskApp& a, AppTile& t, GdkEventButton* e) {
    const int act = a.act;
    std::vector<MenuItem> items;
    if (a.removable) {
      char q[96];
      snprintf(q, sizeof q, TR("Remove %s?"), a.label);
      const std::string ask = utf8(q);
      items.push_back({tr("Remove"), [act, ask] {
                         if (MainWindow* w = win())
                           confirm(*w, ask, tr("Remove"), true, [act, w] {
                             wadaDeskAppRemove(act);
                             w->poke();
                           });
                       }});
    } else if (a.hideable) {
      items.push_back({tr("Hide"), [act] {
                         if (MainWindow* w = win())
                           confirm(*w, tr("Hide this app from the drawer?"), tr("Hide"), false, [act, w] {
                             wadaDeskAppHide(act);
                             w->poke();
                           });
                       }});
    }
    if (!items.empty()) popupMenu(t, items, (const GdkEvent*)e);
  }

  Gtk::Grid* grid_ = nullptr;
  Grid lay_;
  bool loaded_ = false;
  HomeCard* card_[HK_COUNT] = {};
  uint8_t moving_ = HK_NONE;   // the card being moved: Home shows the places it can go
  Rings* rings_ = nullptr;
  gint64 showPosUntil_ = 0;   // the position shows for a while after a tap, then hides again

  bool shownPos() const { return showPosUntil_ && g_get_monotonic_time() < showPosUntil_; }

  // The grid again from the layout: the cards where they are, a cell in every gap.
  void place() {
    if (!grid_) return;
    for (Gtk::Widget* c : grid_->get_children()) {
      grid_->remove(*c);
      delete c;
    }
    std::fill(std::begin(card_), std::end(card_), nullptr);
    bool used[ROWS][COLS] = {};
    for (const Slot& s : lay_) {
      if (s.kind == moving_) continue;   // its cells are places it can go
      const KindDef& d = kindDef(s.kind);
      auto* c = Gtk::manage(new HomeCard(d.face, kSpanW[s.size], kSpanH[s.size], d.bigTitle));
      grid_->attach(*c, s.col, s.row, kSpanW[s.size], kSpanH[s.size]);
      card_[s.kind] = c;
      hook(*c, s.kind);
      for (int y = s.row; y < s.row + kSpanH[s.size]; ++y)
        for (int x = s.col; x < s.col + kSpanW[s.size]; ++x) used[y][x] = true;
    }
    for (int y = 0; y < ROWS; ++y)
      for (int x = 0; x < COLS; ++x) {
        if (used[y][x]) continue;
        auto* e = Gtk::manage(new HomeCell(x, y, moving_ != HK_NONE));
        e->on_click = [this, e] { cellTap(*e); };
        e->on_menu = [this, e](GdkEventButton* ev) {
          if (moving_ == HK_NONE) addMenu(*e, e->col, e->row, (const GdkEvent*)ev);
        };
        grid_->attach(*e, x, y, 1, 1);
      }
    grid_->show_all();
    refreshAll();
  }
  // From a handler of a widget the grid is about to delete: after it has returned.
  void relayout() {
    later([this] { place(); });
  }
  void changed() {
    saveLayout(lay_);
    relayout();
  }

  void hook(HomeCard& c, uint8_t kind) {
    std::function<void()> fn;
    std::string tip;
    switch (kind) {
      case HK_CLOCK: fn = [] { openSettings(SET_CLOCK); }; tip = tr("Clock & time"); break;
      case HK_CONTACTS: fn = [] { if (win()) win()->showTab(TAB_CONTACTS); }; tip = tr("Contacts"); break;
      case HK_UNREAD: fn = [] { openUnread(); }; tip = tr("Chats"); break;
      case HK_MENTIONS: fn = [] { openUnread(); }; tip = tr("Chats"); break;
      case HK_RADIO: fn = [] { openSettings(SET_RADIO); }; tip = tr("Radio & Mesh"); break;   // hwRadioTap
      case HK_POSITION:
        fn = [this] {
          showPosUntil_ = shownPos() ? 0 : g_get_monotonic_time() + 15 * G_USEC_PER_SEC;
          refreshAll();
        };
        tip = tr("Show or hide your position");
        break;
      case HK_ADVERT: fn = [this] { advert(false); }; tip = tr("Send to nodes in range"); break;
      case HK_FLOOD: fn = [this] { advert(true); }; tip = tr("Send across the mesh"); break;
      case HK_LINK:
      case HK_DEVICE: fn = [] { openSettings(SET_DEVICE); }; tip = tr("Device"); break;
      default: break;
    }
    c.tap(
        [this, fn] {
          if (moving_ != HK_NONE) {   // a card is no place for the one being moved
            if (win()) win()->toast(tr("No room there"));
            return;
          }
          if (fn) fn();
        },
        tip);
    c.on_menu = [this, &c, kind](GdkEventButton* ev) {
      if (moving_ == HK_NONE) cardMenu(c, kind, (const GdkEvent*)ev);
    };
  }

  // hwOptionsOpen: its sizes, Move, Remove, and what Home as a whole offers.
  void cardMenu(Gtk::Widget& at, uint8_t kind, const GdkEvent* ev) {
    const Slot* s = slotOf(lay_, kind);
    if (!s) return;
    const KindDef& d = kindDef(kind);
    std::vector<MenuItem> m;
    MenuItem head{tr(d.name), nullptr};
    head.sensitive = false;
    m.push_back(head);
    if (__builtin_popcount(d.sizes) > 1) {
      MenuItem sz{tr("Size"), nullptr};
      for (int z = SZ_S; z <= SZ_L; ++z)
        if (d.sizes & SZ(z)) sz.sub.push_back({tr(kSizeName[z]), [this, kind, z] { resize(kind, z); }, s->size == z});
      m.push_back(sz);
    }
    m.push_back({tr("Move"), [this, kind] { startMove(kind); }});
    m.push_back({tr("Remove"), [this, kind] {
                   lay_.erase(std::remove_if(lay_.begin(), lay_.end(), [kind](const Slot& x) { return x.kind == kind; }),
                              lay_.end());
                   changed();
                 }});
    homeItems(m, -1, -1);
    popupMenu(at, m, ev);
  }
  void addMenu(Gtk::Widget& at, int col, int row, const GdkEvent* ev) {
    std::vector<MenuItem> m;
    homeItems(m, col, row);
    m.erase(m.begin());   // no separator above them here
    popupMenu(at, m, ev);
  }
  // hwOpenCatalog and "Start over from": the cards not on Home yet, and the default.
  void homeItems(std::vector<MenuItem>& m, int col, int row) {
    MenuItem sep;
    sep.separator = true;
    m.push_back(sep);
    MenuItem add{tr("Add a widget"), nullptr};
    for (uint8_t k = HK_NONE + 1; k < HK_COUNT; ++k)
      if (!slotOf(lay_, k)) add.sub.push_back({tr(kindDef(k).name), [this, k, col, row] { addCard(k, col, row); }});
    add.sensitive = !add.sub.empty();
    m.push_back(add);
    MenuItem over{tr("Start over from"), nullptr};
    over.sub.push_back({tr("Glance"), [this] {
                          lay_ = defaultLayout();
                          changed();
                        }});
    m.push_back(over);
  }

  // At the cell it was asked for where it fits there (its own size first, then the
  // others it has, smallest first), else the first free place; Home may be full.
  void addCard(uint8_t kind, int col, int row) {
    const KindDef& d = kindDef(kind);
    int order[3] = {d.def, d.def == SZ_S ? SZ_M : SZ_S, d.def == SZ_L ? SZ_M : SZ_L};
    for (int pass = 0; pass < 2; ++pass)
      for (int z : order) {
        if (!(d.sizes & SZ(z))) continue;
        int c = col, r = row;
        if (pass == 0 ? (col >= 0 && fits(lay_, HK_NONE, c, r, z)) : firstFree(lay_, HK_NONE, z, c, r)) {
          lay_.push_back({kind, (uint8_t)c, (uint8_t)r, (uint8_t)z});
          changed();
          return;
        }
      }
    if (win()) win()->toast(tr("Home is full"));
  }
  void resize(uint8_t kind, int z) {
    Slot* s = slotOf(lay_, kind);
    if (!s || s->size == z) return;
    int c = s->col, r = s->row;
    if (!fits(lay_, kind, c, r, z) && !firstFree(lay_, kind, z, c, r)) {
      if (win()) win()->toast(tr("No room there"));
      return;
    }
    s->col = (uint8_t)c;
    s->row = (uint8_t)r;
    s->size = (uint8_t)z;
    changed();
  }

  // hwArrangeOpen's Move: the card leaves the grid, every free cell is a place for
  // it, and the cell tapped is its top left corner. Back, or another tab, keeps it.
  void startMove(uint8_t kind) {
    moving_ = kind;
    relayout();
    char t[96];
    snprintf(t, sizeof t, TR("Move %s"), TR(kindDef(kind).name));
    if (win()) win()->toast(fmt("%s \xC2\xB7 %s", t, TR("Pick a place")));
  }
  void endMove() {
    moving_ = HK_NONE;
    relayout();
  }
  void cellTap(HomeCell& e) {
    if (moving_ == HK_NONE) {
      GdkEvent* ev = gtk_get_current_event();   // the tap's release: the menu opens where it was
      addMenu(e, e.col, e.row, ev);
      if (ev) gdk_event_free(ev);
      return;
    }
    Slot* s = slotOf(lay_, moving_);
    if (!s) return endMove();
    if (!fits(lay_, moving_, e.col, e.row, s->size)) {
      if (win()) win()->toast(tr("No room there"));
      return;
    }
    s->col = (uint8_t)e.col;
    s->row = (uint8_t)e.row;
    moving_ = HK_NONE;
    changed();
  }
  void put(uint8_t kind, const Face& f) {
    if (card_[kind]) card_[kind]->set(f);
  }

  // hwUnreadTap: to Chats, and straight into the one chat with news when there is one.
  static void openUnread() {
    if (!win()) return;
    win()->showTab(TAB_CHATS);
    std::vector<WadaDeskThread> t(WADA_DESK_MAX_THREADS);
    const int n = std::max(0, wadaDeskThreads(WADA_DESK_THREADS_ALL, 0, t.data(), (int)t.size(), nullptr));
    int first = -1, news = 0;
    for (int i = 0; i < n; ++i)
      if (t[i].unread) {
        if (first < 0) first = t[i].idx;
        ++news;
      }
    if (news == 1) win()->openThread(first);
  }

  void advert(bool flood) {
    HomeCard* from = card_[flood ? HK_FLOOD : HK_ADVERT];
    if (wadaDeskAdvert(flood) && !T.muted && from) rings_->start(*from);
    if (win()) win()->poke();
  }

  void refreshAll() {
    if (!grid_) return;
    WadaDeskHome h{};
    wadaDeskHome(h);
    Face f;

    char t[32] = "", d[96] = "";
    const bool ok = wadaDeskClock(t, sizeof t);
    wadaDeskDateLine(d, sizeof d);
    f.a = ok ? utf8(t) : "--:--";
    f.aCol = ok ? T.text : T.warn;
    f.b = utf8(d);
    put(HK_CLOCK, f);

    f = Face();
    f.glyph = UI_ICON_USERS;
    f.glyphCol = T.hue[HUE_PEOPLE];
    f.a = std::to_string(h.contacts);
    f.aCol = T.text;
    f.b = tr("contacts");
    put(HK_CONTACTS, f);

    f = Face();
    f.glyph = UI_ICON_MAIL;
    f.glyphCol = h.unread > 0 ? T.glow : T.sub;
    f.a = std::to_string(h.unread);
    f.aCol = h.unread > 0 ? T.glow : T.text;
    f.b = h.mentions > 0 ? fmt("%s \xC2\xB7 %d @", TR("unread"), h.mentions) : tr("unread");
    put(HK_UNREAD, f);

    f = Face();
    f.glyph = UI_ICON_AT_SIGN;
    f.glyphCol = h.mentions > 0 ? T.glow : T.sub;
    f.a = std::to_string(h.mentions);
    f.aCol = h.mentions > 0 ? T.glow : T.text;
    f.b = tr("mentions");
    put(HK_MENTIONS, f);

    f = Face();
    f.glyph = UI_ICON_ANTENNA;
    f.glyphCol = T.hue[HUE_RADIO];
    if (h.freq > 0) {
      f.a = fmt("%.3f", (double)h.freq);
      f.b = utf8(h.preset);
      f.c = fmt("SF%u \xC2\xB7 BW%s \xC2\xB7 CR%u", (unsigned)h.sf, bwText(h.bw).c_str(), (unsigned)h.cr);
    } else {
      f.a = "--";
    }
    f.aCol = T.text;
    f.bCol = T.sub;
    put(HK_RADIO, f);

    f = Face();
    f.glyph = UI_ICON_CROSSHAIR;
    f.glyphCol = T.hue[HUE_PLACE];
    if (!h.has_pos) {
      f.a = "--";
      f.b = tr("no position");
      f.aCol = T.sub;
    } else if (!shownPos()) {
      f.a = "\xE2\x80\xA2\xE2\x80\xA2\xE2\x80\xA2";
      f.b = tr("hidden");
      f.aCol = T.sub;
    } else {
      f.a = locator(h.lat, h.lon);
      f.b = tr("locator");
      f.aCol = T.text;
    }
    put(HK_POSITION, f);
    if (HomeCard* pc = card_[HK_POSITION])
      pc->set_tooltip_text(h.has_pos && shownPos() ? fmt("%.5f, %.5f", h.lat, h.lon)
                                                   : tr("Show or hide your position"));

    f = Face();
    f.glyph = UI_ICON_RADIO;
    f.glyphCol = T.hue[HUE_RADIO];
    f.a = tr("Advert");
    f.b = tr("nearby");
    put(HK_ADVERT, f);
    f.b = tr("flood");
    put(HK_FLOOD, f);

    f = Face();
    const std::string& via = g_link.via;
    f.glyph = via == "USB" ? UI_ICON_USB : via == "Bluetooth" ? UI_ICON_BLUETOOTH : via == "Wi-Fi" ? UI_ICON_WIFI
                                                                                                  : UI_ICON_LINK;
    f.glyphCol = g_link.up ? T.hue[HUE_PLACE] : T.tertiary;
    f.b = via == "demo" ? tr("Demo") : via.empty() ? std::string() : tr(via.c_str());
    f.bCol = T.sub;
    if (g_link.up) {
      f.a = g_link.node.empty() ? utf8(h.node_name) : g_link.node;
      f.aCol = T.text;
      f.c = g_link.key.empty() ? tr("The demo mesh: no radio") : fmt("%s %s\xE2\x80\xA6", TR("Key"), g_link.key.c_str());
    } else {
      f.a = tr("Connecting\xE2\x80\xA6");
      f.aCol = T.sub;
      f.c = tr("Waiting for the node");
    }
    // hwLinksUpdate: the MQTT bridge last, while it is on.
    if (h.mqtt) f.c += fmt(" \xC2\xB7 %s", h.mqtt == 2 ? TR("MQTT on") : TR("MQTT waiting"));
    put(HK_LINK, f);

    f = Face();
    WadaDeskBattery bat{};
    wadaDeskBattery(bat);
    if (bat.present) {   // hwBatteryUpdate: the charge, and charging or the time left
      f.glyph = batteryGlyph(bat);
      f.glyphCol = !bat.charging && bat.pct <= 15 ? T.danger : T.hue[HUE_DEVICE];
      f.a = fmt("%d%%", bat.pct);
      f.aCol = T.text;
      if (bat.charging) f.b = tr("Charging");
      else if (bat.minutes_left >= 60) f.b = fmt(tr("%dh %02dm left").c_str(), bat.minutes_left / 60, bat.minutes_left % 60);
      else if (bat.minutes_left > 0) f.b = fmt(tr("%dm left").c_str(), bat.minutes_left);
      else f.b = fmt("%u.%02u V", bat.mv / 1000u, (bat.mv % 1000u) / 10u);
      put(HK_DEVICE, f);
      return;
    }
    f.glyph = UI_ICON_INFO;
    f.glyphCol = T.hue[HUE_SYS];
#if defined(FIRMWARE_RELEASE_TAG)
    f.a = FIRMWARE_RELEASE_TAG[0] ? std::string(FIRMWARE_RELEASE_TAG) : tr("dev build");
#else
    f.a = tr("dev build");
#endif
    f.aCol = T.text;
    f.b = "WADAMESH";
    put(HK_DEVICE, f);
  }
};

}  // namespace

Page* makeHome() { return Gtk::manage(new HomePage()); }

void homeToggleDrawer() {
  if (s_home) s_home->toggle();
}
void homeOpensDrawer(bool drawer) {
  wadaDeskSetSetting(WADA_DESK_SET_HOME_DRAWER, drawer);
  if (s_home) s_home->opens(drawer);
}
void homeCloseTool() {
  if (s_home) s_home->closeTool();
}

}  // namespace wd
