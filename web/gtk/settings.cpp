// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): Settings, as the LVGL Preferences screen of the large-screen
// layout has it: a landing page of categories in cards (two columns when there is
// room), each opening a page of rows. Every setting is read and saved through
// DesktopBridge.h, as the LVGL page saves it; the theme ones redraw the whole window
// (window.cpp sees the theme generation move and builds every screen again).
#include "pages.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <memory>
#include <set>

#include <glib/gstdio.h>

#include "i18n.h"
#include "ui_icons.h"

int touchPrefsGetQuickReply(int idx, char* out, int out_cap);   // TouchPrefsStore.h
bool touchPrefsSetQuickReply(int idx, const char* text);
bool touchPrefsGetNewContactToast();
bool touchPrefsSetNewContactToast(bool on);
int touchPrefsTimezoneCount();
int touchPrefsTimezoneAt(int row);
const char* touchPrefsTimezoneLabel(int id);
const std::string& wadaHostDataDir();   // compat/src/fs_host.cpp

namespace wd {
namespace {

constexpr int kQuickReplies = 6, kQuickReplyMax = 101;   // TouchPrefsStore: 100 bytes each
constexpr int kRegionScopeMax = 30;   // TOUCH_REGION_SCOPE_MAXLEN - 1: '#' and a 29-byte name

std::string fmt(const char* f, ...) {
  char b[256];
  va_list ap;
  va_start(ap, f);
  vsnprintf(b, sizeof b, f, ap);
  va_end(ap);
  return b;
}

uint32_t get(uint8_t which) { return wadaDeskSetting(which); }
bool on(uint8_t which) { return wadaDeskSetting(which) != 0; }
void put(uint8_t which, uint32_t v) {
  wadaDeskSetSetting(which, v);
  if (MainWindow* w = win()) {
    w->barsChanged();
    w->poke();
  }
}
std::function<void(bool)> setter(uint8_t which) {
  return [which](bool v) { put(which, v ? 1 : 0); };
}
uint8_t modeOf(bool day, bool hc) { return hc ? (day ? 2 : 3) : (day ? 1 : 0); }

// Settings > Theme as it stands, as the LVGL page reads it.
struct ThemeState {
  uint8_t mode, style;
  bool day, hc, muted, locked, rainbow, more;
  ThemeState() {
    mode = (uint8_t)get(WADA_DESK_SET_THEME_MODE);
    day = mode == 1 || mode == 2;
    hc = mode >= 2;
    muted = on(WADA_DESK_SET_MUTED);
    locked = wadaDeskLooksLocked();
    rainbow = on(WADA_DESK_SET_RAINBOW) && !locked;
    more = (on(WADA_DESK_SET_MORE_COLORS) || on(WADA_DESK_SET_RAINBOW)) && !locked;
    style = (uint8_t)(get(WADA_DESK_SET_COLOR_STYLE) & 3);
  }
};

std::string clipUtf8(const std::string& s, size_t max) {
  if (s.size() <= max) return s;
  size_t n = max;
  while (n > 0 && ((unsigned char)s[n] & 0xC0) == 0x80) --n;
  return s.substr(0, n);
}

Gtk::Label* lockNote(bool hc) {
  return label(tr(hc ? "High contrast keeps its own fixed colours." : "Mute colours and animations sets these for now."),
               "sub", true);
}

// A category's colour on the landing page and in its page's title.
uint32_t catHue(int p, const ThemeState& ts) {
  if (ts.rainbow) {
    static const int at[SET_PAGES] = {0, 0, 4, 9, 10, 12, 13, 14, 15, 1, 3, 2, 2, 2, 7, 18, 19, 19, 20, 8, 5, 6};
    return wadaDeskRainbow(at[p], 21);
  }
  if (p == SET_REPLIES || p == SET_PROFILE || p == SET_AUTOADD) return T.hue[HUE_MSG];
  if (p == SET_RADIO || p == SET_REGIONS || p == SET_ADVERT) return T.hue[HUE_RADIO];
  if (p == SET_GPS || p == SET_MQTT || p == SET_WIFI || p == SET_BLUETOOTH) return T.hue[HUE_PLACE];
  if (p == SET_DEVICE || p == SET_GENERAL || p == SET_BACKUPS || p == SET_BACKUP_PICK || p == SET_APPPERMS)
    return ts.more ? T.hue[HUE_SYS] : (ts.day || ts.hc ? T.sub : 0xC3CBCF);
  return T.hue[HUE_DEVICE];
}

std::string themeValue(const ThemeState& ts) {
  static const char* const kStyles[4] = {"Regular", "Neon", "Pastel", "Phosphor"};
  if (ts.hc) return tr("High contrast");
  if (ts.rainbow) return tr("Rainbow");
  if (ts.more) return tr(kStyles[ts.style]);
  return tr(ts.day ? "Day" : "Night");
}

}  // namespace
bool focusVisible(Gtk::Widget& w) {
  auto* top = dynamic_cast<Gtk::Window*>(w.get_toplevel());
  return top && top->get_focus_visible();
}

Gtk::Widget* findNamed(Gtk::Widget& w, const std::string& name) {
  if (std::string(w.get_name()) == name) return &w;
  if (auto* c = dynamic_cast<Gtk::Container*>(&w))
    for (Gtk::Widget* ch : c->get_children())
      if (Gtk::Widget* f = findNamed(*ch, name)) return f;
  return nullptr;
}
namespace {

}  // namespace

// The rows every settings-like page is made of (pages.h): the Signal, Discover and
// Store pages lay theirs out the same way.
// ---- Layout -------------------------------------------------------------------------
// A section's name over its card, in small capitals (styleSectionLabel). Its spaces don't
// break: with the letter spacing, GTK 3.24 and Pango 1.56 measure a name with a space as
// two lines high, though it shows on one, and the card sits a line too low. `shown` as
// it shows: translated, or a name that never is (an app's).
Gtk::Label* sectionName(Gtk::Box& col, const std::string& shown) {
  std::string s = upper(shown);
  for (size_t i = 0; (i = s.find(' ', i)) != std::string::npos; i += 2) s.replace(i, 1, "\xc2\xa0");
  auto* t = label(s, "section");
  t->set_margin_start(S.z(6));
  t->set_margin_bottom(S.z(6));
  col.pack_start(*t, false, false);
  return t;
}
Gtk::Label* sectionLabel(Gtk::Box& col, const char* title) { return sectionName(col, tr(title)); }

// A card of rows under a section title (settingsSectionCard). The rows go in the box it
// returns, pad in from the card's edge. (Not border-width: a GtkBox's own allocation
// leaves that out, so the card would be drawn inside it.)
Gtk::Box* cardBox(Gtk::Box& col, const char* title, int pad) {
  if (title) sectionLabel(col, title);
  auto* frame = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL));
  frame->set_margin_bottom(S.z(14));
  frame->signal_draw().connect(
      [frame](const Cr& cr) {
        card(cr, 0, 0, frame->get_allocated_width(), frame->get_allocated_height(), S.sc(12));
        return false;
      },
      false);
  auto* c = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(10)));
  const int p = pad < 0 ? S.z(10) : pad;
  c->set_margin_start(p);
  c->set_margin_end(p);
  c->set_margin_top(p);
  c->set_margin_bottom(p);
  frame->pack_start(*c, true, true);
  col.pack_start(*frame, false, false);
  return c;
}

Gtk::Box* rowText(const char* title, const char* help) {
  auto* b = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, 2));
  b->pack_start(*label(tr(title), "f14", true), false, false);
  if (help) b->pack_start(*label(tr(help), "sub", true), false, false);
  return b;
}

// A setting that is on or off: its name and help, the switch at the right. A click
// anywhere on the row flips it, as a tap on the LVGL row does.
Gtk::Switch* switchRow(Gtk::Box& card, const char* title, const char* help, bool value, bool enabled,
                       std::function<void(bool)> fn, const char* key) {
  auto* eb = Gtk::manage(new Gtk::EventBox());
  eb->set_visible_window(false);
  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(10)));
  auto* text = rowText(title, help);
  text->set_margin_top(std::max(0, (S.z(20) + 4 - lineH(*row, f14())) / 2));
  if (!enabled) text->set_opacity(0.45);
  row->pack_start(*text, true, true);
  auto* sw = Gtk::manage(new Gtk::Switch());
  sw->set_valign(Gtk::ALIGN_START);
  sw->set_active(value);
  sw->set_sensitive(enabled);
  sw->set_name(key ? std::string(key) : std::string("k:") + title);
  sw->property_active().signal_changed().connect([sw, fn] { fn(sw->get_active()); });
  row->pack_end(*sw, false, false);
  eb->add(*row);
  eb->add_events(Gdk::BUTTON_PRESS_MASK | Gdk::BUTTON_RELEASE_MASK);
  eb->signal_button_release_event().connect([eb, sw](GdkEventButton* e) {
    if (e->button != 1 || !sw->is_sensitive()) return false;
    if (gtk_get_event_widget((GdkEvent*)e) != GTK_WIDGET(eb->gobj())) return false;   // the switch's own
    if (e->x < 0 || e->y < 0 || e->x >= eb->get_allocated_width() || e->y >= eb->get_allocated_height()) return false;
    sw->set_active(!sw->get_active());
    return true;
  });
  card.pack_start(*eb, false, false);
  return sw;
}

// A value stepped down and up by two buttons (settingsStepperRow). step(d) moves it by
// d (0: not at all) and says what it is now.
void stepperRow(Gtk::Box& card, const char* title, const char* help, const char* minus, const char* plus,
                std::function<std::string(int)> step) {
  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(10)));
  const int lh = lineH(*row, f14());
  const int bw = std::max(S.sc(44), std::max(textW(*row, tr(minus), f14()), textW(*row, tr(plus), f14())) + S.sc(14));
  const int vw = std::max(S.sc(64), textW(*row, "+00:00", f14(SEMI)) + S.sc(8));
  const int bh = std::max(S.sc(32), lh + S.sc(10));
  auto* text = rowText(title, help);
  text->set_margin_top(std::max(0, (bh - lh) / 2));
  row->pack_start(*text, true, true);
  auto* cl = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(4)));
  cl->set_valign(Gtk::ALIGN_START);
  auto* v = label(step(0), "semi f14");
  v->set_xalign(0.5);
  v->set_size_request(vw, bh);
  auto button = [&](const char* t, int d) {
    auto* b = Gtk::manage(new Gtk::Button(tr(t)));
    addClass(*b, "tight f14");
    b->set_size_request(bw, bh);
    b->signal_clicked().connect([v, step, d] { v->set_text(step(d)); });
    return b;
  };
  cl->pack_start(*button(minus, -1), false, false);
  cl->pack_start(*v, false, false);
  cl->pack_start(*button(plus, +1), false, false);
  row->pack_end(*cl, false, false);
  card.pack_start(*row, false, false);
}

// A row that opens something: its glyph, its name, what it is now, a chevron. Without
// the chevron, a row that does its thing there and then (General's Send advert now).
Gtk::Button* actionRow(Gtk::Box& card, const char* glyph, const std::string& name, const std::string& value,
                       bool chevron) {
  auto* b = Gtk::manage(new Gtk::Button());
  addClass(*b, "act");
  b->set_size_request(-1, S.sc(38));
  auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(9)));
  h->pack_start(*iconLabel(glyph, "glow"), false, false);
  auto* n = label(name, "f14");
  n->set_ellipsize(Pango::ELLIPSIZE_END);
  h->pack_start(*n, true, true);
  h->pack_start(*label(value, "sub"), false, false);
  if (chevron) h->pack_start(*iconLabel(UI_ICON_CHEVRON_RIGHT, "ter"), false, false);
  b->add(*h);
  card.pack_start(*b, false, false);
  return b;
}

namespace {

// One of a list, shown as the one picked and a chevron (lv_dropdown): a click opens the
// list under it, the picked one lit. `onPanel`: the Send advert page's look
// (styleDropdown); `big`: in the 14 px font. set() shows another without calling fn.
class DropDown : public Gtk::Button {
public:
  DropDown(std::vector<std::string> opts, int cur, std::function<void(int)> fn, bool onPanel, bool big)
      : opts_(std::move(opts)), fn_(std::move(fn)), onPanel_(onPanel), big_(big) {
    addClass(*this, onPanel ? "dd onpanel" : "dd");
    auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    text_ = label("", big ? "f14" : nullptr);
    text_->set_ellipsize(Pango::ELLIPSIZE_END);
    h->pack_start(*text_, true, true);
    h->pack_end(*iconLabel(WD_ICON_CHEVRON_DOWN), false, false);
    add(*h);
    set(cur);
  }
  ~DropDown() override { fire_.disconnect(); }
  void set(int i) {
    cur_ = i >= 0 && i < (int)opts_.size() ? i : 0;
    text_->set_text(opts_.empty() ? std::string() : opts_[(size_t)cur_]);
  }

protected:
  void on_clicked() override {
    // Bound to this button: gone with it, should the page be built again first.
    if (MainWindow* w = win()) w->dropList(*this, opts_, cur_, onPanel_, big_, sigc::mem_fun(*this, &DropDown::pick));
  }

private:
  std::vector<std::string> opts_;
  std::function<void(int)> fn_;
  bool onPanel_, big_;
  int cur_ = 0;
  Gtk::Label* text_ = nullptr;
  sigc::connection fire_;

  // Once the list has gone; never, should this dropdown go first (a slot of its own).
  void pick(int i) {
    if (i == cur_) return;
    set(i);
    fire_.disconnect();
    fire_ = Glib::signal_idle().connect(sigc::mem_fun(*this, &DropDown::fire));
  }
  bool fire() {
    if (fn_) fn_(cur_);
    return false;
  }
};

// A name and what it is, side by side (setInfoRow).
Gtk::Label* infoRow(Gtk::Box& card, const char* title, const std::string& value) {
  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
  row->set_homogeneous(true);
  auto* t = label(tr(title), "f14");
  t->set_ellipsize(Pango::ELLIPSIZE_END);
  row->pack_start(*t, true, true);
  auto* v = label(value, "f14 sub");
  v->set_xalign(1);
  v->set_ellipsize(Pango::ELLIPSIZE_END);
  row->pack_start(*v, true, true);
  card.pack_start(*row, false, false);
  return v;
}

// A list's options as LVGL has them, one to a line.
std::vector<std::string> lines(const std::string& s) {
  std::vector<std::string> out;
  for (size_t a = 0;;) {
    const size_t b = s.find('\n', a);
    out.push_back(s.substr(a, b == std::string::npos ? std::string::npos : b - a));
    if (b == std::string::npos) return out;
    a = b + 1;
  }
}

// A text that starts with an LVGL symbol (U+F000..U+F8FF, "\xEF\x82\x93  Flood"): what
// follows it, for a button that draws its own icon.
std::string unsymbol(const std::string& s) {
  size_t i = 0;
  if (s.size() >= 3 && (unsigned char)s[0] == 0xEF && (unsigned char)s[1] >= 0x80 && (unsigned char)s[1] <= 0xA3)
    i = 3;
  while (i < s.size() && s[i] == ' ') ++i;
  return s.substr(i);
}

// "Custom" / "Choose the colour": a tile with a dot of the colour in it.
Gtk::Button* dotButton(const std::string& text, uint32_t dot, bool picked) {
  auto* b = Gtk::manage(new Gtk::Button());
  addClass(*b, picked ? "tile act picked" : "tile act");
  b->set_size_request(-1, S.sc(32));
  b->set_halign(Gtk::ALIGN_START);
  auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(7)));
  auto* d = Gtk::manage(new Gtk::DrawingArea());
  d->set_size_request(S.sc(14), S.sc(14));
  d->set_valign(Gtk::ALIGN_CENTER);
  d->signal_draw().connect([d, dot](const Cr& cr) {
    const double r = d->get_allocated_width() / 2.0;
    cr->arc(r, d->get_allocated_height() / 2.0, r - 0.5, 0, 2 * M_PI);
    color(cr, dot);
    cr->fill_preserve();
    color(cr, 0, 60 / 255.0);
    cr->set_line_width(1);
    cr->stroke();
    return true;
  });
  h->pack_start(*d, false, false);
  h->pack_start(*label(text, "f14"), false, false);
  b->add(*h);
  return b;
}

// The colour chooser (the LVGL page's colour wheel); fn gets the colour once it is OK'd.
void pickColour(const std::string& title, uint32_t init, std::function<void(uint32_t)> fn) {
  if (!win()) return;
  auto* d = new Gtk::ColorChooserDialog(title, *win());
  d->set_use_alpha(false);
  Gdk::RGBA c;
  c.set_rgba(((init >> 16) & 0xFF) / 255.0, ((init >> 8) & 0xFF) / 255.0, (init & 0xFF) / 255.0, 1.0);
  d->set_rgba(c);
  d->set_modal(true);
  d->signal_response().connect([d, fn](int r) {
    d->hide();
    if (r == Gtk::RESPONSE_OK) {
      const Gdk::RGBA v = d->get_rgba();
      const uint32_t rgb = ((uint32_t)std::lround(v.get_red() * 255) << 16) |
                           ((uint32_t)std::lround(v.get_green() * 255) << 8) | (uint32_t)std::lround(v.get_blue() * 255);
      later([fn, rgb] { fn(rgb); });
    }
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show();
}

// ---- Pickers ------------------------------------------------------------------------
// One of a few, as Settings' tiles (setTileStyle): the picked one in the glow. A tile
// may have a little picture over its name (the Night and Day screens, the backgrounds).
using Pic = std::function<void(const Cr&, Gtk::Widget&, int, int)>;
struct Opt {
  std::string text;
  Pic pic;
  int value = -1;               // what picking it sets; -1: its index
  const char* glyph = nullptr;  // an icon before its name (Night's moon, Day's sun)
};

void pickRow(Gtk::Box& card, const char* title, const char* help, const std::vector<Opt>& opts, int picked,
             bool enabled, std::function<void(int)> fn, int picH = 0) {
  if (title) {
    auto* t = rowText(title, help);
    if (!enabled) t->set_opacity(0.45);
    card.pack_start(*t, false, false);
  }
  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
  row->set_homogeneous(true);
  auto btns = std::make_shared<std::vector<Gtk::Button*>>();
  for (size_t i = 0; i < opts.size(); ++i) {
    const int v = opts[i].value >= 0 ? opts[i].value : (int)i;
    auto* b = Gtk::manage(new Gtk::Button());
    addClass(*b, v == picked ? "tile picked" : "tile");
    b->set_sensitive(enabled);
    b->set_name(fmt("k:%s:%d", title ? title : opts[0].text.c_str(), v));
    auto* col = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(5)));
    col->set_valign(Gtk::ALIGN_CENTER);
    if (opts[i].pic && picH > 0) {
      auto* d = Gtk::manage(new Gtk::DrawingArea());
      d->set_size_request(-1, picH);
      Pic pic = opts[i].pic;
      d->signal_draw().connect([d, pic](const Cr& cr) {
        pic(cr, *d, d->get_allocated_width(), d->get_allocated_height());
        return true;
      });
      col->pack_start(*d, false, false);
      col->set_margin_top(S.sc(6));
      col->set_margin_bottom(S.sc(6));
    }
    auto* l = label(opts[i].text, "f14");
    l->set_xalign(0.5);
    l->set_ellipsize(Pango::ELLIPSIZE_END);
    if (opts[i].glyph) {
      auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(5)));
      h->set_halign(Gtk::ALIGN_CENTER);
      h->pack_start(*iconLabel(opts[i].glyph, v == picked ? "glow" : "sub"), false, false);
      h->pack_start(*l, false, false);
      col->pack_start(*h, false, false);
    } else {
      col->pack_start(*l, false, false);
    }
    b->add(*col);
    if (picH <= 0) b->set_size_request(-1, S.sc(34));
    b->signal_clicked().connect([btns, b, v, fn] {
      if (b->get_style_context()->has_class("picked")) return;
      for (Gtk::Button* o : *btns) setClass(*o, "picked", o == b);
      fn(v);
    });
    btns->push_back(b);
    row->pack_start(*b, true, true);
  }
  card.pack_start(*row, false, false);
}

// Lights pickRow's tile for v and no other (setChoicePick): for a pick that asks first,
// whose tile lit on the click and must go back unless the answer is yes.
void repick(Gtk::Widget& in, const char* title, int v) {
  Gtk::Widget* t = findNamed(in, fmt("k:%s:%d", title, v));
  if (auto* row = t ? dynamic_cast<Gtk::Container*>(t->get_parent()) : nullptr)
    for (Gtk::Widget* o : row->get_children()) setClass(*o, "picked", o == t);
}

// Round colour dots, one picked (Settings > Theme > Accent and the muted tones).
void swatchRow(Gtk::Box& card, const std::vector<uint32_t>& cols, const std::vector<std::string>& tips, int picked,
               bool enabled, std::function<void(int)> fn) {
  auto* fb = Gtk::manage(new Gtk::FlowBox());
  fb->set_selection_mode(Gtk::SELECTION_NONE);
  fb->set_homogeneous(true);
  fb->set_min_children_per_line(4);
  fb->set_max_children_per_line(16);
  fb->set_column_spacing(S.sc(6));
  fb->set_row_spacing(S.sc(6));
  fb->set_sensitive(enabled);
  auto btns = std::make_shared<std::vector<Gtk::Button*>>();
  const int sz = S.sc(34);
  for (size_t i = 0; i < cols.size(); ++i) {
    auto* b = Gtk::manage(new Gtk::Button());
    addClass(*b, (int)i == picked ? "tile tight picked" : "tile tight");
    b->set_size_request(sz, sz);
    b->set_name(fmt("k:swatch:%d", (int)i));
    if (i < tips.size() && !tips[i].empty()) b->set_tooltip_text(tips[i]);
    auto* d = Gtk::manage(new Gtk::DrawingArea());
    const uint32_t c = cols[i];
    d->signal_draw().connect([d, c](const Cr& cr) {
      const double w = d->get_allocated_width(), h = d->get_allocated_height();
      cr->arc(w / 2, h / 2, std::min(w, h) / 2 - S.sc(6), 0, 2 * M_PI);
      color(cr, c);
      cr->fill_preserve();
      color(cr, T.text, 0.25);
      cr->set_line_width(1);
      cr->stroke();
      return true;
    });
    b->add(*d);
    b->signal_clicked().connect([btns, b, i, fn] {
      if (b->get_style_context()->has_class("picked")) return;
      for (Gtk::Button* o : *btns) setClass(*o, "picked", o == b);
      fn((int)i);
    });
    btns->push_back(b);
    fb->add(*b);
  }
  for (Gtk::Widget* ch : fb->get_children()) {
    ch->set_can_focus(false);   // the buttons take the focus, not their FlowBox cells
    ch->set_halign(Gtk::ALIGN_START);
  }
  card.pack_start(*fb, false, false);
}

// Night's and Day's little screens (the LVGL page's mode cards): the ground, a card
// and a line of text on it, the glow's dot at the right.
void miniScreen(const Cr& cr, int w, int h, const WadaDeskLook& lk, bool hc) {
  const double x = 2, y = 1, iw = w - 4, ih = h - 2;
  rrect(cr, x, y, iw, ih, S.sc(6));
  color(cr, lk.bg);
  cr->fill_preserve();
  color(cr, hc ? lk.text : lk.border);
  cr->set_line_width(1);
  cr->stroke();
  rrect(cr, x + S.sc(5), y + ih * 6 / 30, iw * 0.52, ih * 9 / 30, S.sc(3));
  color(cr, lk.panel);
  cr->fill();
  rrect(cr, x + S.sc(5), y + ih * 19 / 30, iw * 0.32, std::max(2.0, ih * 4 / 30), 2);
  color(cr, lk.sub);
  cr->fill();
  const double d = std::min<double>(S.sc(11), ih - 4);
  cr->arc(x + iw - S.sc(6) - d / 2, y + ih / 2, d / 2, 0, 2 * M_PI);
  color(cr, lk.glow);
  cr->fill();
}

// A colour style's three dots: the glow and two section hues (Neon's glow a little).
void styleDots(const Cr& cr, int w, int h, const std::array<uint32_t, 3>& cs, bool neon) {
  const double r = S.sc(9) / 2.0, gap = S.sc(5), cy = h / 2.0;
  double x = (w - 6 * r - 2 * gap) / 2 + r;
  for (uint32_t c : cs) {
    const double cr_ = ((c >> 16) & 255) / 255.0, cg = ((c >> 8) & 255) / 255.0, cb = (c & 255) / 255.0;
    if (neon) {
      auto g = Cairo::RadialGradient::create(x, cy, r * 0.5, x, cy, r + S.sc(5));
      g->add_color_stop_rgba(0, cr_, cg, cb, 0.6);
      g->add_color_stop_rgba(1, cr_, cg, cb, 0);
      cr->set_source(g);
      cr->arc(x, cy, r + S.sc(5), 0, 2 * M_PI);
      cr->fill();
    }
    cr->arc(x, cy, r, 0, 2 * M_PI);
    color(cr, c);
    cr->fill();
    x += 2 * r + gap;
  }
}

// A muted tone's two squares side by side: its ground and its glow.
void toneDots(const Cr& cr, int w, int h, const WadaDeskTone& t) {
  const double s = S.sc(11), x = std::round((w - 2 * s) / 2), y = std::round((h - s) / 2);
  for (int k = 0; k < 2; ++k) {
    cr->rectangle(x + k * s + 0.5, y + 0.5, s - 1, s - 1);
    color(cr, k ? t.glow : t.bg);
    cr->fill_preserve();
    color(cr, t.border);
    cr->set_line_width(1);
    cr->stroke();
  }
}

// Background's tiles: a little sky in the look's colours (the auroras' and the
// picture's), the colour as it would show, or the plain ground.
void bgSwatch(const Cr& cr, Gtk::Widget& wd, int w, int h, int kind, const WadaDeskLook& lk, bool day, bool rainbow) {
  const double sw = S.sc(46), sh = std::min<double>(S.sc(26), h);
  const double x = std::round((w - sw) / 2), y = std::round((h - sh) / 2);
  rrect(cr, x, y, sw, sh, S.sc(6));
  if (kind == 2) {
    color(cr, lk.bg_color);
    cr->fill();
    return;
  }
  if (kind == 4) {
    color(cr, lk.bg);
    cr->fill_preserve();
    color(cr, lk.border);
    cr->set_line_width(1);
    cr->stroke();
    return;
  }
  const uint8_t t = day ? 90 : 130;
  const uint32_t a = wadaDeskMix(lk.bg, rainbow ? 0xC050FFu : lk.glow, t);
  const uint32_t b = rainbow ? wadaDeskMix(lk.bg, 0x30E0A0u, t) : lk.bg;
  auto g = rainbow ? Cairo::LinearGradient::create(x, 0, x + sw, 0) : Cairo::LinearGradient::create(0, y, 0, y + sh);
  g->add_color_stop_rgb(0, ((a >> 16) & 255) / 255.0, ((a >> 8) & 255) / 255.0, (a & 255) / 255.0);
  g->add_color_stop_rgb(1, ((b >> 16) & 255) / 255.0, ((b >> 8) & 255) / 255.0, (b & 255) / 255.0);
  cr->set_source(g);
  cr->fill();
  if (kind == 1 || kind == 3)
    icon(cr, wd, kind == 1 ? UI_ICON_WAVES : UI_ICON_IMAGE, x + sw / 2, y + sh / 2, S.sc(16), T.text);
}

// ---- The landing page ---------------------------------------------------------------
const char* const kTitles[SET_PAGES] = {"Settings", "Device",   "Quick replies", "Display",       "Theme",
                                        "Sound",    "Keyboard", "Language",      "Clock & time",  "Profile",
                                        "Contact Management",   "Radio & Mesh",  "Known regions", "Send advert",
                                        "GPS",      "General",  "Backups",       "Import settings",
                                        "App permissions",      "MQTT bridge",   "Wi-Fi",         "Bluetooth"};
const char* const kGlyphs[SET_PAGES] = {nullptr,          UI_ICON_INFO,     UI_ICON_REPLY,     UI_ICON_SUN,
                                        UI_ICON_PALETTE,  UI_ICON_BELL,     UI_ICON_KEYBOARD,  UI_ICON_LANGUAGES,
                                        UI_ICON_TIMER,    UI_ICON_USER,     UI_ICON_USER_PLUS, UI_ICON_RADIO_TOWER,
                                        UI_ICON_HASH,     UI_ICON_RADIO_TOWER, UI_ICON_SATELLITE, UI_ICON_SETTINGS,
                                        UI_ICON_HISTORY,  UI_ICON_HISTORY,  UI_ICON_SHIELD_CHECK, UI_ICON_SHARE_2,
                                        UI_ICON_WIFI,     UI_ICON_BLUETOOTH};
// Where a page's Back goes: Known regions and Send advert open from Radio & Mesh, Import
// settings from Backups.
int parentOf(int p) {
  if (p == SET_REGIONS || p == SET_ADVERT) return SET_RADIO;
  return p == SET_BACKUP_PICK ? SET_BACKUPS : SET_LANDING;
}

// A category: its tile, its name, what it is set to, a chevron (settingsLandingRow).
class CatRow : public Painted {
public:
  CatRow(int page, std::string value, uint32_t hue) : page_(page), value_(std::move(value)), hue_(hue) {
    setClickable(true);
    set_has_tooltip(true);
    signal_query_tooltip().connect([this](int, int, bool, const Glib::RefPtr<Gtk::Tooltip>& tip) {
      if (clipped_.empty()) return false;
      tip->set_text(clipped_);
      return true;
    });
  }
  int page() const { return page_; }
  void setOn(bool on) {   // its page is the one beside the list
    if (on == on_) return;
    on_ = on;
    queue_draw();
  }
  void setValue(const std::string& v) {
    if (v == value_) return;
    value_ = v;
    queue_draw();
  }
  static int rowH(Gtk::Widget& w) { return std::max(S.sc(48), lineH(w, f14()) + S.sc(18)); }

protected:
  int heightFor(int) override { return rowH(*this); }
  void paint(const Cr& cr, int w, int h) override {
    if (on_ || hovered() || pressed()) {
      rrect(cr, 0, 0, w, h, S.sc(10));
      color(cr, T.text, on_ || pressed() ? 0.10 : 0.05);
      cr->fill();
    }
    const int ts = S.sc(32), x0 = S.sc(8);
    const double ty = std::round((h - ts) / 2.0), rr = ts * 28 / 100.0;
    const uint32_t col = T.high_contrast ? T.text : hue_;
    tile(cr, x0, ty, ts, rr, col);
    if (T.high_contrast) {
      rrect(cr, x0 + 1, ty + 1, ts - 2, ts - 2, rr);
      color(cr, col);
      cr->set_line_width(2);
      cr->stroke();
    }
    icon(cr, *this, kGlyphs[page_], x0 + ts / 2.0, h / 2.0, S.icon(), col);
    const int chev = S.sc(16), right = w - S.sc(6) - chev;
    icon(cr, *this, UI_ICON_CHEVRON_RIGHT, right + chev / 2.0, h / 2.0, S.icon(), T.tertiary);
    const int nx = x0 + ts + S.sc(12);
    const std::string title = tr(kTitles[page_]);
    auto name = layout(*this, title, f14());
    const int nw = std::min(layoutW(name), std::max(0, right - nx - S.sc(8)));
    clipped_ = nw < layoutW(name) ? title : "";
    auto nl = layout(*this, title, f14(), nw);
    wd::draw(cr, nl, nx, std::round((h - layoutH(nl)) / 2.0), T.text);
    const int vx = nx + nw + S.sc(12), vw = right - S.sc(8) - vx;
    const bool shown = vw > S.sc(20) && !value_.empty();
    if (shown) {
      auto vl = layout(*this, value_, f12(), vw);
      wd::draw(cr, vl, right - S.sc(8) - layoutW(vl), std::round((h - layoutH(vl)) / 2.0), T.sub);
    }
    if (!value_.empty() && (!shown || textW(*this, value_, f12()) > vw))
      clipped_ = title + ": " + value_;
  }

private:
  int page_;
  bool on_ = false;
  std::string value_;
  uint32_t hue_;
  std::string clipped_;   // the name and value in full when they don't fit, for the tooltip
};

// The landing's groups under Device (makeSettings): two columns where there is room,
// the first ones down the left and the rest down the right, else one column with all
// of them in order. It turns between the two as its width crosses `two`.
class LandingCols : public Gtk::Box {
public:
  LandingCols(int two, bool wide) : two_(two) {
    for (Gtk::Box* b : {&left_, &right_}) {
      b->set_orientation(Gtk::ORIENTATION_VERTICAL);
      b->set_valign(Gtk::ALIGN_START);
      pack_start(*b, true, true);
    }
    lay(wide);
  }
  Gtk::Box& left() { return left_; }
  Gtk::Box& right() { return right_; }

protected:
  void on_size_allocate(Gtk::Allocation& a) override {
    Gtk::Box::on_size_allocate(a);
    // Not from inside the allocation: the next idle turns it, and lays it out again.
    if ((a.get_width() >= two_) != wide_ && !turn_.connected())
      turn_ = Glib::signal_idle().connect(sigc::mem_fun(*this, &LandingCols::turn));
  }

private:
  Gtk::Box left_, right_;
  int two_;
  bool wide_ = true;
  sigc::connection turn_;

  void lay(bool wide) {
    wide_ = wide;
    set_orientation(wide ? Gtk::ORIENTATION_HORIZONTAL : Gtk::ORIENTATION_VERTICAL);
    set_homogeneous(wide);
    set_spacing(wide ? S.z(14) : 0);
  }
  bool turn() {
    lay(get_allocated_width() >= two_);
    return false;
  }
};

void restoreScroll(Gtk::ScrolledWindow& sw, double want) {
  if (want <= 0) return;
  auto adj = sw.get_vadjustment();
  auto conn = std::make_shared<sigc::connection>();
  *conn = adj->signal_changed().connect([adj, want, conn] {
    const double top = std::max(0.0, adj->get_upper() - adj->get_page_size());
    adj->set_value(std::min(want, top));
    if (top >= want) conn->disconnect();
  });
  Glib::signal_timeout().connect_once([conn] { conn->disconnect(); }, 600);
}

class SettingsTab : public Page {
public:
  SettingsTab() : split_(list_, page_) {
    pack_start(split_, true, true);
    split_.show();
    show();
  }
  ~SettingsTab() override {
    regionsPoll_.disconnect();
    gpsPoll_.disconnect();
  }
  void build() override;
  bool back() override {
    if (split_.closeList()) return true;
    if (cur_ == SET_LANDING) return false;
    open(parentOf(cur_));
    return true;
  }
  void update(const WadaDeskGens& g, bool force) override {
    (void)g;
    // The link and the device's model can change under the list and Device.
    if (force) return;
    refreshList();
    if (cur_ == SET_DEVICE && linkSeen_ != linkKey()) page();
  }
  void tick() override { refreshList(); }   // what a page beside it sets, the GPS, the system's Wi-Fi
  void left() override { split_.closeList(); }
  void open(int p) {
    if (p < 0 || p >= SET_PAGES) p = SET_LANDING;
    if (!pageShown(p)) p = SET_LANDING;
    split_.closeList();
    if (p == cur_) return;
    cur_ = p;
    page();
  }

private:
  int cur_ = SET_LANDING, built_ = -1;   // SET_LANDING: no page is open, the list alone
  Gtk::Box list_{Gtk::ORIENTATION_VERTICAL}, page_{Gtk::ORIENTATION_VERTICAL};
  Split split_;
  Gtk::ScrolledWindow* listSw_ = nullptr;
  std::vector<CatRow*> cats_;
  std::vector<std::vector<int>> listed_;   // the pages in the list, by group
  double radioAt_ = 0;     // Radio & Mesh's, for coming back from Known regions or Send advert
  Gtk::ScrolledWindow* sw_ = nullptr;
  std::string linkSeen_;
  // Known regions while it is shown: the list, the scan's button and its line, and the
  // timer that keeps them up with the scan.
  Gtk::Box* regionList_ = nullptr;
  Gtk::Button* scanBtn_ = nullptr;
  Gtk::Label* scanStatus_ = nullptr;
  uint32_t regionsGen_ = 0;
  sigc::connection regionsPoll_;
  sigc::connection gpsPoll_;   // the GPS page's line, kept up with the GPS

  // Wi-Fi and Bluetooth are the system's, on the Cardputer Zero alone.
  static bool pageShown(int p) {
#if defined(WADA_GTK_ZERO)
    if (p == SET_WIFI) return sysWifiAvailable();
    if (p == SET_BLUETOOTH) return sysBtAvailable();
    return true;
#else
    return p != SET_WIFI && p != SET_BLUETOOTH;
#endif
  }

  static std::string linkKey() { return std::string(g_link.up ? "1" : "0") + g_link.node + "|" + g_link.via; }
  void page();        // the open page again
  void buildList();
  void refreshList();
  void markList();
  std::string focused();
  static std::vector<std::vector<int>> groups();
  static std::string valueOf(int p);
  void landing(Gtk::Box& col, const ThemeState& ts);
  void device(Gtk::Box& col);
  void replies(Gtk::Box& col);
  void display(Gtk::Box& col);
  void theme(Gtk::Box& col, const ThemeState& ts);
  void sound(Gtk::Box& col);
  void keyboard(Gtk::Box& col);
  void language(Gtk::Box& col);
  void clock(Gtk::Box& col);
  void profile(Gtk::Box& col);
  void autoAdd(Gtk::Box& col);
  void radio(Gtk::Box& col);
  void regions(Gtk::Box& col);
  void fillRegions();
  void pollRegions();
  void advert(Gtk::Box& col);
  void gps(Gtk::Box& col);
  void general(Gtk::Box& col);
  void backups(Gtk::Box& col);
  void backupPick(Gtk::Box& col);
  void importBackup();
  void pickBackup();
  void adoptBackup(const std::string& src);
  void appPerms(Gtk::Box& col);
  std::set<std::string> permsOpen_;   // App permissions: the apps opened to their switches
  void mqtt(Gtk::Box& col);
};

std::string SettingsTab::valueOf(int p) {
  char dev[96] = "";
  wadaDeskDeviceSummary(dev, sizeof dev);
  const int lang = i18nGetLang();
  char langFile[40] = "";
  wadaDeskLanguageFile(langFile, sizeof langFile);
  WadaDeskProfile prof;
  wadaDeskProfile(prof);
  WadaDeskRadio radio;
  wadaDeskRadio(radio);
  WadaDeskGps gps;
  wadaDeskGps(gps);
  switch (p) {
      case SET_DEVICE: return wadaDeskUpdateAvailable() ? tr("Update available") : utf8(dev);
      case SET_PROFILE: return utf8(prof.name);
      case SET_RADIO: return std::string(radio.freq) + " MHz";
      case SET_GPS: return utf8(gps.state);
#if defined(WADA_GTK_ZERO)
      case SET_WIFI: return sysWifiBrief();
      case SET_BLUETOOTH: return sysBtBrief();
#endif
      case SET_THEME: return themeValue(ThemeState());
      case SET_DISPLAY: {
        static const char* const kSizes[3] = {"Normal", "Large", "Huge"};
        return tr(kSizes[std::min<uint32_t>(get(WADA_DESK_SET_TEXT_SIZE), 2)]);
      }
      case SET_SOUND: return tr(!on(WADA_DESK_SET_SOUND) ? "Off" : on(WADA_DESK_SET_DND) ? "Do Not Disturb" : "On");
      case SET_LANGUAGE:
        if (langFile[0]) return utf8(langFile);   // a language file is in use
        return lang >= 0 && lang < LANG_COUNT ? kUiLangNames[lang] : "";
      case SET_CLOCK: return tr(on(WADA_DESK_SET_CLOCK_12H) ? "12-hour" : "24-hour");
      default: return "";
    }
}

// The list's pages: Device, then the groups landing() names.
std::vector<std::vector<int>> SettingsTab::groups() {
  std::vector<int> system = {SET_GENERAL, SET_BACKUPS};
  if (wadaDeskAppPermsOnBoard()) system.push_back(SET_APPPERMS);
  std::vector<int> connections;
  for (int p : {SET_WIFI, SET_BLUETOOTH})
    if (pageShown(p)) connections.push_back(p);
  connections.push_back(SET_GPS);
  if (wadaDeskMqttListed()) connections.push_back(SET_MQTT);
  return {{SET_DEVICE},
          {SET_PROFILE, SET_RADIO, SET_AUTOADD, SET_REPLIES},
          connections,
          {SET_DISPLAY, SET_THEME, SET_SOUND, SET_KEYBOARD, SET_LANGUAGE, SET_CLOCK},
          system};
}

void SettingsTab::landing(Gtk::Box& col, const ThemeState& ts) {
  listed_ = groups();
  cats_.clear();
  struct Group { const char* title; std::vector<int> pages; };
  const std::vector<Group> groups = {{"Mesh", listed_[1]},
                                     {"Connections", listed_[2]},
                                     {"Display & lock", listed_[3]},
                                     {"System", listed_[4]}};
  auto rows = [&](Gtk::Box& into, const char* title, const std::vector<int>& pages) {
    if (title) {
      Gtk::Label* t = sectionLabel(into, title);
      // MORE COLORS!: the group's name in the colour of its first page.
      if (ts.more)
        t->set_markup("<span foreground=\"" + hex(catHue(pages[0], ts)) + "\">" + esc(t->get_text()) + "</span>");
    }
    auto* c = cardBox(into, nullptr, S.z(4));
    c->set_spacing(0);
    for (int p : pages) {
      auto* r = Gtk::manage(new CatRow(p, valueOf(p), catHue(p, ts)));
      r->set_name(fmt("k:cat:%d", p));
      r->on_click = [this, p] { later([this, p] { open(p); }); };
      c->pack_start(*r, false, false);
      cats_.push_back(r);
    }
  };
  // Device on its own across the top, as LVGL's untitled group spans both columns. Below
  // it the groups, in two columns where there is room: the first k down the left and the
  // rest down the right, split where the taller column is shortest.
  rows(col, nullptr, {SET_DEVICE});
  const int n = (int)groups.size();
  const int over = lineH(col, f12(SEMI)) + S.z(6) + 2 * S.z(4) + S.z(14);   // a group's name and card
  std::vector<int> h;
  int total = 0;
  for (const Group& g : groups) {
    h.push_back(over + (int)g.pages.size() * CatRow::rowH(col));
    total += h.back();
  }
  int split = n, best = total, acc = 0;
  for (int k = 1; k < n; ++k) {
    acc += h[(size_t)k - 1];
    const int tallest = std::max(acc, total - acc);
    if (tallest < best) {
      best = tallest;
      split = k;
    }
  }
  // Each column needs room for a row's name and value (LVGL's two_cols, hor >= 440).
  const int two = 2 * S.z(340) + S.z(14), at = list_.get_allocated_width();
  auto* cols = Gtk::manage(new LandingCols(two, at <= 1 || at - 2 * S.z(6) >= two));
  for (int i = 0; i < n; ++i)
    rows(i < split ? cols->left() : cols->right(), groups[(size_t)i].title, groups[(size_t)i].pages);
  col.pack_start(*cols, false, false);
}

// ---- Device, Profile, Contact Management, Quick replies -----------------------------
void SettingsTab::device(Gtk::Box& col) {
  char hw[640] = "", fw[192] = "";
  wadaDeskHardware(hw, sizeof hw);
  wadaDeskFirmware(fw, sizeof fw);
  auto block = [&](const char* title, const std::string& text) {
    auto* c = cardBox(col, title);
    auto* l = label(text, "f14", true);
    l->set_selectable(true);
    l->set_can_focus(false);
    c->pack_start(*l, false, false);
    return c;
  };
  block("Hardware", utf8(hw));
  block("Firmware", utf8(fw));
  block("Connection", g_link.up ? fmt(tr("%s, over %s").c_str(), g_link.node.c_str(), tr(g_link.via.c_str()).c_str())
                                : tr("Not connected"));
  auto* c = block("Data folder", wadaHostDataDir());
  auto* open = Gtk::manage(new Gtk::Button(tr("Open the folder")));
  open->set_halign(Gtk::ALIGN_START);
  open->signal_clicked().connect([] {
    try {
      Gio::AppInfo::launch_default_for_uri(Glib::filename_to_uri(wadaHostDataDir()));
    } catch (const Glib::Error& e) {
      if (win()) win()->toast(e.what(), true);
    }
  });
  c->pack_start(*open, false, false);
}

// A text field under its name, as a form (setField). `hint`: what the empty field says,
// when not its name. `grow`: in a row, it takes the room the others leave.
Gtk::Entry* fieldUnder(Gtk::Box& box, const char* title, int max, const char* hint = nullptr, bool grow = true) {
  auto* col = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(4)));
  auto* t = label(tr(title), "sub");
  t->set_ellipsize(Pango::ELLIPSIZE_END);
  col->pack_start(*t, false, false);
  auto* e = Gtk::manage(new Gtk::Entry());
  e->set_max_length(max);
  e->set_placeholder_text(tr(hint ? hint : title));
  e->set_name(std::string("k:") + title);
  col->pack_start(*e, false, false);
  box.pack_start(*col, grow, grow);
  return e;
}

void SettingsTab::profile(Gtk::Box& col) {
  WadaDeskProfile p;
  wadaDeskProfile(p);
  // The name you go by on the mesh. Enter or leaving the field saves it.
  auto* n = cardBox(col, nullptr);
  Gtk::Entry* name = fieldUnder(*n, "Node name", 31);
  name->set_text(utf8(p.name));
  auto saveName = [name] {
    // Unedited saves nothing, compared in the form the field was filled with, so a name
    // that isn't valid UTF-8 (one cut mid-character) isn't rewritten by passing through.
    WadaDeskProfile now;
    wadaDeskProfile(now);
    const std::string shown = name->get_text();
    if (shown == utf8(now.name)) return;
    wadaDeskSaveName(clipUtf8(shown, 31).c_str());
    if (MainWindow* w = win()) w->poke();
  };
  name->signal_activate().connect(saveName);
  name->signal_focus_out_event().connect([saveName](GdkEventFocus*) {
    saveName();
    return false;
  });

  // Where your adverts say you are, and whether they say it at all. The pair saves as
  // one, from either field, and Pick on the map sets it from the map's centre.
  auto* a = cardBox(col, "Advert location");
  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
  row->set_homogeneous(true);
  Gtk::Entry* lat = fieldUnder(*row, "Latitude", 20);
  Gtk::Entry* lon = fieldUnder(*row, "Longitude", 20);
  lat->set_text(p.lat);
  lon->set_text(p.lon);
  a->pack_start(*row, false, false);
  auto savePos = [lat, lon](bool quiet) {
    wadaDeskSavePosition(lat->get_text().c_str(), lon->get_text().c_str(), quiet);
    if (MainWindow* w = win()) w->poke();
  };
  for (Gtk::Entry* e : {lat, lon}) {
    e->signal_activate().connect([savePos] { savePos(false); });
    e->signal_focus_out_event().connect([savePos](GdkEventFocus*) {
      savePos(true);
      return false;
    });
  }
  // With GPS on and a fix, the fix rewrites the position every loop, so a picked one
  // would not stay: no row then.
  if (!wadaDeskMapPickGpsOwns())
    actionRow(*a, UI_ICON_MAP_PIN, tr("Pick on the map"), "")->signal_clicked().connect([savePos] {
      savePos(true);   // a typed lat/lon first, so the map starts from it
      later([] { mapPick(); });
    });
  switchRow(*a, "Share location in advert",
            "Adverts reach every node in range, unencrypted. GPS > Location privacy can shift the position they carry.",
            p.share_loc, true,
            [](bool v) {
              wadaDeskSetShareLocation(v);
              if (MainWindow* w = win()) w->poke();
            },
            nullptr);

  // The identity behind the name: the public key on the field's ground, copied when
  // held (or right-clicked, the desktop's hold), and the QR that hands it over.
  auto* id = cardBox(col, "Identity (public key)");
  auto* box = Gtk::manage(new Gtk::EventBox());
  box->set_visible_window(false);
  box->signal_draw().connect(
      [box](const Cr& cr) {
        rrect(cr, 0, 0, box->get_allocated_width(), box->get_allocated_height(), S.sc(6));
        color(cr, T.field);
        cr->fill();
        return false;
      },
      false);
  auto* key = label(p.key, "glow", true);
  key->set_line_wrap_mode(Pango::WRAP_CHAR);
  key->set_margin_start(S.sc(6));
  key->set_margin_end(S.sc(6));
  key->set_margin_top(S.sc(6));
  key->set_margin_bottom(S.sc(6));
  box->add(*key);
  const std::string hex = p.key;
  auto copy = [hex] {
    Gtk::Clipboard::get()->set_text(hex);
    std::string t = tr("Copied %s");
    const size_t at = t.find("%s");
    if (at != std::string::npos) t.replace(at, 2, "pubkey");
    if (MainWindow* w = win()) w->toast(t);
  };
  struct Hold { bool down = false; guint32 at = 0; };
  auto hold = std::make_shared<Hold>();
  box->add_events(Gdk::BUTTON_PRESS_MASK | Gdk::BUTTON_RELEASE_MASK);
  box->signal_button_press_event().connect([hold, copy](GdkEventButton* e) {
    if (e->type != GDK_BUTTON_PRESS) return false;
    if (e->button == 3 || (e->button == 1 && (e->state & GDK_CONTROL_MASK))) {
      copy();
      return true;
    }
    if (e->button != 1) return false;
    *hold = {true, e->time};
    return true;
  });
  box->signal_button_release_event().connect([hold, copy](GdkEventButton* e) {
    if (e->button != 1 || !hold->down) return false;
    hold->down = false;
    if (e->time - hold->at >= 400) copy();   // LVGL's long press
    return true;
  });
  id->pack_start(*box, false, false);
  id->pack_start(*label(tr("Hold the key to copy it."), "sub", true), false, false);
  actionRow(*id, UI_ICON_QR_CODE, tr("Share QR"), "")->signal_clicked().connect([] { later([] { shareMine(); }); });
}

}  // namespace

// A number typed into a short field at the right of its name and help (setNumFieldRow).
Gtk::Entry* numFieldRow(Gtk::Box& card, const char* title, const char* help, int max) {
  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(10)));
  const int lh = lineH(*row, f14());
  const int bh = std::max(S.sc(32), lh + S.sc(10));
  auto* text = rowText(title, help);
  text->set_margin_top(std::max(0, (bh - lh) / 2));
  row->pack_start(*text, true, true);
  auto* e = Gtk::manage(new Gtk::Entry());
  e->set_max_length(max);
  e->set_width_chars(max + 1);
  e->set_alignment(0.5);
  e->set_input_purpose(Gtk::INPUT_PURPOSE_DIGITS);
  e->set_valign(Gtk::ALIGN_START);
  e->set_size_request(-1, bh);
  e->set_name(std::string("k:") + title);
  row->pack_end(*e, false, false);
  card.pack_start(*row, false, false);
  return e;
}

namespace {

// Which nodes join Contacts by themselves, what gives way when it's full, and old contacts
// (buildAutoAddSettings). The switches save on a flip, the fields on Enter or leaving them.
void SettingsTab::autoAdd(Gtk::Box& col) {
  WadaDeskAutoAdd a;
  wadaDeskAutoAdd(a);
  struct Ws {
    Gtk::Switch *chat = nullptr, *rep = nullptr, *room = nullptr, *sensor = nullptr, *over = nullptr;
    Gtk::Entry* hops = nullptr;
  };
  auto w = std::make_shared<Ws>();
  // The switches and the hop limit save as one, as autoAddSwitchCb re-reads them all.
  auto state = [w] {
    WadaDeskAutoAdd s{};
    s.chat = w->chat && w->chat->get_active();
    s.repeater = w->rep && w->rep->get_active();
    s.room = w->room && w->room->get_active();
    s.sensor = w->sensor && w->sensor->get_active();
    s.overwrite = w->over && w->over->get_active();
    return s;
  };
  auto flip = [w, state](bool) {
    wadaDeskSetAutoAdd(state(), w->hops ? w->hops->get_text().c_str() : nullptr);
  };
  auto saveHops = [w, state](bool quiet) {
    wadaDeskSaveMaxHops(state(), w->hops->get_text().c_str(), quiet);
    if (MainWindow* mw = win()) mw->poke();
  };

  auto* c = cardBox(col, "Add automatically");
  c->pack_start(*label(tr("A node you hear an advert from joins Contacts when its type is on here."), "sub", true),
                false, false);
  w->chat = switchRow(*c, "Chat users", nullptr, a.chat, true, flip, nullptr);
  w->rep = switchRow(*c, "Repeaters", nullptr, a.repeater, true, flip, nullptr);
  w->room = switchRow(*c, "Room servers", nullptr, a.room, true, flip, nullptr);
  w->sensor = switchRow(*c, "Sensors", nullptr, a.sensor, true, flip, nullptr);
  w->hops = numFieldRow(*c, "Max hops (0..64)",
                        "0 adds from any distance, 1 only nodes heard directly, and N up to N-1 hops away.", 3);
  w->hops->set_text(std::to_string(a.max_hops));
  w->hops->signal_activate().connect([saveHops] { saveHops(false); });
  w->hops->signal_focus_out_event().connect([saveHops](GdkEventFocus*) {
    saveHops(true);
    return false;
  });

  auto* f = cardBox(col, "When Contacts is full");
  w->over = switchRow(*f, "Overwrite oldest non-favorite",
                      "A new node replaces the oldest contact. Favourites are never replaced.", a.overwrite, true, flip,
                      nullptr);

  if (a.has_purge) {
    auto* r = cardBox(col, "Remove old contacts");
    switchRow(*r, "Auto-delete old contacts",
              "Deletes contacts not heard from in the number of days below. Favourites are never deleted.", a.purge,
              true,
              [](bool v) {
                wadaDeskSetContactPurge(v);
                if (MainWindow* mw = win()) mw->poke();
              },
              nullptr);
    Gtk::Entry* days = numFieldRow(*r, "Days", "Not heard from for this many days, 1 to 999.", 3);
    days->set_text(std::to_string(a.purge_days));
    auto saveDays = [days] {
      days->set_text(std::to_string(wadaDeskSaveContactPurgeDays(days->get_text().c_str())));
      if (MainWindow* mw = win()) mw->poke();
    };
    days->signal_activate().connect(saveDays);
    days->signal_focus_out_event().connect([saveDays](GdkEventFocus*) {
      saveDays();
      return false;
    });
  }

  auto* n = cardBox(col, "Notifications");
  switchRow(*n, "Notify on new contact", "A short note on screen when a node is added.", touchPrefsGetNewContactToast(),
            true, [](bool v) { touchPrefsSetNewContactToast(v); }, nullptr);
}

// ---- Radio & Mesh, Known regions, Send advert ----------------------------------------
// The radio and how this node takes part in the mesh (buildRadioSettings, then
// buildExperimentalSettings). Switches and picks save at once. The radio's fields and
// the region scope apply as one form, on Enter or when one is left (quietly then, and
// only what changed).
void SettingsTab::radio(Gtk::Box& col) {
  WadaDeskRadio r;
  wadaDeskRadio(r);
  struct Form {
    Gtk::Entry *freq = nullptr, *bw = nullptr, *sf = nullptr, *cr = nullptr, *tx = nullptr, *af = nullptr,
               *region = nullptr;
    Gtk::Label *duty = nullptr, *toa = nullptr;
  };
  auto f = std::make_shared<Form>();
  // The readout under the fields, from what is saved now (radioAirtimeRefresh). The
  // preset list is left as it is, as the LVGL page leaves it.
  auto airtime = [f] {
    WadaDeskRadio now;
    wadaDeskRadio(now);
    f->duty->set_text(now.duty);
    f->toa->set_text(now.toa);
  };
  auto save = [f, airtime](bool quiet) {
    if (!f->region) return;
    const std::string freq = f->freq->get_text(), bw = f->bw->get_text(), sf = f->sf->get_text(),
                      cr = f->cr->get_text(), tx = f->tx->get_text(), af = f->af->get_text(),
                      region = f->region->get_text();
    const WadaDeskRadioForm form = {freq.c_str(), bw.c_str(), sf.c_str(),    cr.c_str(),
                                    tx.c_str(),   af.c_str(), region.c_str()};
    char max[12];
    if (wadaDeskRadioSave(form, quiet, max, sizeof max)) f->tx->set_text(max);
    airtime();
    if (MainWindow* w = win()) w->poke();
  };
  auto wire = [save](Gtk::Entry* e) {
    e->signal_activate().connect([save] { save(false); });
    e->signal_focus_out_event().connect([save](GdkEventFocus*) {
      save(true);
      return false;
    });
  };

  // The radio itself: a community preset, or the numbers by hand.
  auto* c = cardBox(col, "Radio");
  c->pack_start(*rowText("Community preset", "Picking one applies it straight away."), false, false);
  std::vector<std::string> presets{"Custom (manual)"};   // the LVGL page doesn't translate these
  for (int i = 0; i < wadaDeskRadioPresets(); ++i) presets.push_back(utf8(wadaDeskRadioPresetName(i)));
  auto* dd = Gtk::manage(new DropDown(
      std::move(presets), r.preset,
      [f, airtime](int pick) {
        WadaDeskRadio form{};
        const std::string region = f->region->get_text();
        wadaDeskRadioPickPreset(pick, region.c_str(), form);
        if (pick <= 0) return;   // "Custom (manual)" only forgets the preset
        f->freq->set_text(form.freq);
        f->bw->set_text(form.bw);
        f->sf->set_text(form.sf);
        f->cr->set_text(form.cr);
        f->tx->set_text(form.tx);
        f->af->set_text(form.af);
        airtime();
        if (MainWindow* w = win()) w->poke();
      },
      false, true));
  dd->set_size_request(-1, S.sc(34));
  dd->set_name("k:Community preset");
  c->pack_start(*dd, false, false);
  auto fieldRow = [&] {
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
    row->set_homogeneous(true);
    c->pack_start(*row, false, false);
    return row;
  };
  Gtk::Box* r1 = fieldRow();
  f->freq = fieldUnder(*r1, "Frequency (MHz)", 15, "MHz");
  f->bw = fieldUnder(*r1, "Bandwidth (kHz)", 10, "kHz");
  Gtk::Box* r2 = fieldRow();
  f->sf = fieldUnder(*r2, "SF", 2, "SF");
  f->cr = fieldUnder(*r2, "CR", 2, "CR");
  f->tx = fieldUnder(*r2, "TX dBm", 4, "TX");
  f->af = fieldUnder(*r2, "AF", 6, "AF");
  f->freq->set_text(r.freq);
  f->bw->set_text(r.bw);
  f->sf->set_text(r.sf);
  f->cr->set_text(r.cr);
  f->tx->set_text(r.tx);
  f->af->set_text(r.af);
  for (Gtk::Entry* e : {f->freq, f->bw, f->sf, f->cr, f->tx, f->af}) {
    e->set_width_chars(2);   // the row shares out its width: no field asks for more
    wire(e);
  }
  c->pack_start(*label(tr("SF is the spreading factor, CR the coding rate, AF the airtime factor. A field applies when "
                          "you leave it."),
                       "sub", true),
                false, false);
  f->duty = infoRow(*c, "Max duty cycle", r.duty);
  f->toa = infoRow(*c, "Time on air", r.toa);

  // What this node answers and what it drops.
  auto* m = cardBox(col, "Mesh");
  Gtk::Switch* telem = switchRow(
      *m, "Answer telemetry requests",
      "Battery and sensor readings, for nodes that ask. Your location has its own setting below.",
      on(WADA_DESK_SET_TELEMETRY), true,
      [](bool v) {
        if (v != on(WADA_DESK_SET_TELEMETRY)) put(WADA_DESK_SET_TELEMETRY, v);
      },
      nullptr);
  switchRow(*m, "Ignore 1-character messages",
            "Most mesh spam is a single character, because it is the cheapest message to send. Dropped silently: no "
            "chat entry, no notification, no sound.",
            on(WADA_DESK_SET_IGNORE_TINY), true, setter(WADA_DESK_SET_IGNORE_TINY), nullptr);
  switchRow(*m, "Hide MediaMesh and TAK texts",
            "Apps like MeshCore Open TAK send photos, voice and team tracking as text. Messages between apps are "
            "dropped, and the rest become a short label such as Photo. A connected phone app still gets everything.",
            on(WADA_DESK_SET_HIDE_TAK), true, setter(WADA_DESK_SET_HIDE_TAK), nullptr);

  // Position on request: encrypted to the contact that asked, never broadcast. Sharing
  // turns Answer telemetry requests on too, so its switch follows.
  auto* l = cardBox(col, "Location sharing");
  pickRow(*l, "Share my location when asked",
          "Sent only when that contact asks, encrypted to them. Nothing is broadcast. Needs \"Answer telemetry "
          "requests\" on. Pick contacts in a contact's menu.",
          {{tr("Never")}, {tr("Chosen contacts only")}, {tr("Anyone who asks")}}, (int)get(WADA_DESK_SET_LOC_SHARE),
          true, [telem](int v) {
            put(WADA_DESK_SET_LOC_SHARE, (uint32_t)v);
            const bool t = on(WADA_DESK_SET_TELEMETRY);
            if (telem->get_active() != t) telem->set_active(t);
          });
  switchRow(*l, "Exact position to those contacts",
            "Off sends them the shifted position your adverts use (GPS > Location privacy).",
            on(WADA_DESK_SET_TELEM_LOC_EXACT), true, setter(WADA_DESK_SET_TELEM_LOC_EXACT), nullptr);

  // Paths and regions: how this node's floods are stamped and scoped.
  auto* rt = cardBox(col, "Routing");
  pickRow(*rt, "Multi-byte routing (path hash)",
          "More bytes tell repeaters apart in a big mesh. Repeaters older than MeshCore 1.14 drop 2 and 3 byte "
          "packets.",
          {{tr("1 byte")}, {tr("2 bytes")}, {tr("3 bytes")}}, (int)get(WADA_DESK_SET_PATH_HASH), true,
          [](int v) { put(WADA_DESK_SET_PATH_HASH, (uint32_t)v); });
  auto* scope = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(4)));
  f->region = fieldUnder(*scope, "Region scope (#tag, blank = none)", kRegionScopeMax, "#region");
  f->region->set_text(utf8(r.region));
  wire(f->region);
  scope->pack_start(*label(tr("Channel-specific regions can be set in each channel's settings."), "sub", true), false,
                    false);
  rt->pack_start(*scope, false, false);
  auto* known = actionRow(*rt, UI_ICON_HASH, tr("Known regions"), "");
  known->set_name(fmt("k:cat:%d", SET_REGIONS));
  known->signal_clicked().connect([this] { later([this] { open(SET_REGIONS); }); });
  switchRow(*rt, "Scope direct msgs to region",
            "Turn on only if your repeater re-floods just one region. Otherwise it can block logins and direct "
            "messages across regions.",
            on(WADA_DESK_SET_SCOPE_DIRECT), true, setter(WADA_DESK_SET_SCOPE_DIRECT), nullptr);

  // The receiver and the sending side.
  auto* sg = cardBox(col, "Signal");
  switchRow(*sg, "Buffered receive (experimental)",
            "Reads packets on a background task so a busy screen can't drop them.", on(WADA_DESK_SET_RX_QUEUE), true,
            setter(WADA_DESK_SET_RX_QUEUE), nullptr);
  switchRow(*sg, "Retry sends until heard",
            "Resends a message until a repeater echoes it or the recipient ACKs. Turn off to send once only.",
            on(WADA_DESK_SET_RETRY_ECHO), true, setter(WADA_DESK_SET_RETRY_ECHO), nullptr);

  // The signal probe: the same setting as Home's Signal popup.
  auto* sp = cardBox(col, "Signal probe");
  switchRow(*sp, "Auto-discover",
            "While the screen is on, asks nearby repeaters for a signal reading when none has been heard for a "
            "while. Neighbours only; nothing is repeated.",
            on(WADA_DESK_SET_SIG_PROBE), true, setter(WADA_DESK_SET_SIG_PROBE), nullptr);
  if (r.has_gps)
    switchRow(*sp, "Only when moving (GPS)",
              "With a GPS fix, asks again only after you move about 250 m, or once an hour.",
              on(WADA_DESK_SET_SIG_MOVING), true, setter(WADA_DESK_SET_SIG_MOVING), nullptr);
  Gtk::Entry* poll = numFieldRow(*sp, "Poll every", "Minutes, 1 to 1440.", 4);
  poll->set_text(std::to_string(r.sig_poll_mins));
  auto savePoll = [poll] {
    poll->set_text(std::to_string(wadaDeskSaveSigPollMins(poll->get_text().c_str())));
    if (MainWindow* w = win()) w->poke();
  };
  poll->signal_activate().connect(savePoll);
  poll->signal_focus_out_event().connect([savePoll](GdkEventFocus*) {
    savePoll();
    return false;
  });

  // Adverts live in the Advertise app: surfaced here so Radio & Mesh leads to them.
  auto* aa = cardBox(col, "Auto advert");
  auto* adv = actionRow(*aa, UI_ICON_RADIO_TOWER, tr("Open Advertise app"), "");
  adv->set_name(fmt("k:cat:%d", SET_ADVERT));
  adv->signal_clicked().connect([this] { later([this] { open(SET_ADVERT); }); });
  aa->pack_start(*label(tr("Send an advert now, or set how often you re-advertise."), "sub", true), false, false);

  auto* ex = cardBox(col, "Experimental");
  switchRow(*ex, "Multi ACKs", "Sends an extra copy of each ACK, so the sender is likelier to hear one.",
            on(WADA_DESK_SET_MULTI_ACKS), true, setter(WADA_DESK_SET_MULTI_ACKS), nullptr);
  switchRow(*ex, "Client repeat", "Forwards other nodes' packets, like a repeater. Costs airtime and battery.",
            on(WADA_DESK_SET_CLIENT_REPEAT), true, setter(WADA_DESK_SET_CLIENT_REPEAT), nullptr);
  switchRow(*ex, "RX boosted gain", "A little more receive sensitivity for a little more current.",
            on(WADA_DESK_SET_RX_BOOST), true, setter(WADA_DESK_SET_RX_BOOST), nullptr);
}

// Known regions (openRegionsModal): add one by name, or scan the repeaters in range for
// theirs. The lists and the scan's line keep up while it runs.
void SettingsTab::regions(Gtk::Box& col) {
  auto* top = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
  top->set_margin_top(S.sc(4));
  auto* name = Gtk::manage(new Gtk::Entry());
  name->set_max_length(kRegionScopeMax);
  name->set_placeholder_text(tr("#region"));
  name->set_name("k:#region");
  name->set_size_request(-1, S.sc(32));
  top->pack_start(*name, true, true);
  auto* add = Gtk::manage(new Gtk::Button(tr("Add")));
  add->set_size_request(S.sc(64), S.sc(32));
  add->set_name("k:region:add");
  top->pack_start(*add, false, false);
  auto doAdd = [this, name] {
    const std::string t = name->get_text();
    if (wadaDeskRegionAdd(t.c_str())) name->set_text("");
    if (MainWindow* w = win()) w->poke();
    later([this] { pollRegions(); });
  };
  name->signal_activate().connect(doAdd);
  add->signal_clicked().connect(doAdd);
  col.pack_start(*top, false, false);

  auto* scan = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
  scan->set_margin_top(S.sc(6));
  scan->set_margin_bottom(S.sc(6));
  scanBtn_ = Gtk::manage(new Gtk::Button(tr("Scan")));
  scanBtn_->set_size_request(S.sc(72), S.sc(30));
  scanBtn_->set_name("k:region:scan");
  scanBtn_->signal_clicked().connect([this] {
    wadaDeskRegionScan();
    if (MainWindow* w = win()) w->poke();
    later([this] { pollRegions(); });
  });
  scan->pack_start(*scanBtn_, false, false);
  scanStatus_ = label("", "sub");
  scanStatus_->set_ellipsize(Pango::ELLIPSIZE_END);
  scan->pack_start(*scanStatus_, true, true);
  col.pack_start(*scan, false, false);

  regionList_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(5)));
  col.pack_start(*regionList_, false, false);
  fillRegions();
  pollRegions();
  regionsPoll_ = Glib::signal_timeout().connect(
      [this] {
        pollRegions();
        return true;
      },
      250);
}

// The two lists as regionsRenderList draws them. A row's button only asks for this
// again (later): it is never rebuilt from inside its own click.
void SettingsTab::fillRegions() {
  if (!regionList_) return;
  regionsGen_ = wadaDeskRegionsGen();
  std::string focus;
  if (auto* top = dynamic_cast<Gtk::Window*>(get_toplevel()))
    if (Gtk::Widget* fw = top->get_focus())
      if (fw->is_ancestor(*regionList_)) focus = fw->get_name();
  for (Gtk::Widget* ch : regionList_->get_children()) {
    regionList_->remove(*ch);
    delete ch;
  }
  WadaDeskRegion known[32], found[32];
  const int nk = wadaDeskRegions(known, 32);
  const int nf = wadaDeskRegionFinds(found, 32);
  auto row = [this](const WadaDeskRegion& rg, const char* action, std::function<void()> fn) {
    auto* item = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    item->set_size_request(-1, S.sc(36));
    item->signal_draw().connect(
        [item](const Cr& cr) {
          const int w = item->get_allocated_width(), h = item->get_allocated_height();
          if (T.glass && !T.high_contrast) {
            card(cr, 0, 0, w, h, S.z(6));
          } else {
            rrect(cr, 0, 0, w, h, S.z(6));
            color(cr, T.panel);
            cr->fill();
          }
          return false;
        },
        false);
    auto* n = label(utf8(rg.name), "f14");
    n->set_ellipsize(Pango::ELLIPSIZE_END);
    n->set_valign(Gtk::ALIGN_CENTER);
    n->set_margin_start(S.sc(6));
    item->pack_start(*n, true, true);
    auto* b = Gtk::manage(new Gtk::Button(tr(action)));
    b->set_size_request(S.sc(72), S.sc(28));
    b->set_valign(Gtk::ALIGN_CENTER);
    b->set_margin_end(S.sc(5));
    b->set_name(std::string("k:region:") + action + ":" + rg.name);
    b->signal_clicked().connect([this, fn] {
      fn();
      if (MainWindow* w = win()) w->poke();
      later([this] { pollRegions(); });
    });
    item->pack_end(*b, false, false);
    regionList_->pack_start(*item, false, false);
  };
  if (nk > 0) regionList_->pack_start(*label(tr("Known regions"), "sub"), false, false);
  for (int i = 0; i < nk; ++i) {
    const int slot = known[i].id;
    row(known[i], "Remove", [slot] { wadaDeskRegionRemove(slot); });
  }
  if (nf > 0) regionList_->pack_start(*label(tr("Discovered"), "sub"), false, false);
  for (int i = 0; i < nf; ++i) {
    const int index = found[i].id;
    row(found[i], "Add", [index] { wadaDeskRegionAddFound(index); });
  }
  if (nk == 0 && nf == 0)
    regionList_->pack_start(
        *label(tr("No regions yet.\n\nAdd a #region to have messages\nscoped to it named in message details."), "sub",
               true),
        false, false);
  regionList_->show_all();
  if (!focus.empty())
    if (Gtk::Widget* w = findNamed(*regionList_, focus)) w->grab_focus();
}

void SettingsTab::pollRegions() {
  if (!regionList_) return;
  if (wadaDeskRegionsGen() != regionsGen_) fillRegions();
  char st[96];
  const bool scanning = wadaDeskRegionScanStatus(st, sizeof st);
  const std::string s = utf8(st);
  if (scanStatus_->get_text().raw() != s) scanStatus_->set_text(s);
  if (scanBtn_->get_sensitive() == scanning) scanBtn_->set_sensitive(!scanning);
}

// The Advertise app (openAdvertPage): an advert now, flood or zero-hop, which goes back
// to Radio & Mesh as the LVGL page closes; then how often to re-advertise.
void SettingsTab::advert(Gtk::Box& col) {
  auto* hint = label(tr("Flood: relayed across the mesh (multi-hop).\nZero-hop: neighbours only (no relaying)."), "sub",
                     true);
  hint->set_margin_start(2);
  hint->set_margin_bottom(10);
  col.pack_start(*hint, false, false);

  auto* btns = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, 6));
  btns->set_homogeneous(true);
  btns->set_margin_start(2);
  btns->set_margin_bottom(S.sc(14));
  auto button = [&](const char* glyph, const char* text, bool flood) {
    auto* b = Gtk::manage(new Gtk::Button());
    b->set_size_request(-1, S.sc(40));
    b->set_name(flood ? "k:advert:flood" : "k:advert:zero");
    auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    h->set_halign(Gtk::ALIGN_CENTER);
    h->pack_start(*iconLabel(glyph), false, false);
    h->pack_start(*label(unsymbol(tr(text)), "f14"), false, false);
    b->add(*h);
    b->signal_clicked().connect([this, flood] {
      wadaDeskAdvertApp(flood);
      if (MainWindow* w = win()) w->poke();
      later([this] { open(SET_RADIO); });
    });
    btns->pack_start(*b, true, true);
  };
  button("\xEE\x86\x9E", "\xEF\x82\x93  Flood", true);   // Lucide's upload, for LV_SYMBOL_UPLOAD
  button(UI_ICON_WIFI, "\xEF\x87\xAB  Zero-hop", false);   // LV_SYMBOL_WIFI
  col.pack_start(*btns, false, false);

  auto* sec = label(tr("AUTOMATIC ADVERTS"), "acc");
  sec->set_margin_start(2);
  sec->set_margin_bottom(S.sc(22) - lineH(*sec, f12()));
  col.pack_start(*sec, false, false);
  // A name at the left, its control at the right, `h` apart as the LVGL page spaces them.
  auto line = [&](const char* name, Gtk::Widget& ctl, int h, int drop) {
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(10)));
    row->set_size_request(-1, h);
    auto* n = label(tr(name));
    n->set_valign(Gtk::ALIGN_START);
    n->set_margin_start(2);
    n->set_margin_top(drop);
    row->pack_start(*n, true, true);
    ctl.set_valign(Gtk::ALIGN_START);
    ctl.set_margin_end(4);
    row->pack_end(ctl, false, false);
    col.pack_start(*row, false, false);
  };
  auto* boot = Gtk::manage(new Gtk::Switch());
  boot->set_active(on(WADA_DESK_SET_BOOT_ADVERT));
  boot->set_name("k:On boot");
  boot->property_active().signal_changed().connect([boot] { put(WADA_DESK_SET_BOOT_ADVERT, boot->get_active()); });
  line("On boot", *boot, S.sc(40), S.sc(6));
  auto list = [](const char* opts, uint8_t which, const char* key) {
    auto* dd = Gtk::manage(new DropDown(lines(tr(opts)), (int)get(which),
                                        [which](int i) { put(which, (uint32_t)i); }, true, false));
    dd->set_size_request(S.sc(120), S.sc(32));
    dd->set_name(key);
    return dd;
  };
  line("Flood every", *list("Off\n1 day\n2 days\n3 days\n7 days", WADA_DESK_SET_FLOOD_ADVERT, "k:Flood every"),
       S.sc(44), S.sc(8));
  line("Local every", *list("Off\n60 min\n90 min\n2 hours\n3 hours\n4 hours", WADA_DESK_SET_LOCAL_ADVERT, "k:Local every"),
       S.sc(46), S.sc(8));

  auto* note = label(tr("Mesh health: a flood advert is rebroadcast by every repeater in range, so frequent floods add "
                        "airtime for the whole network. Keep them infrequent (a day or more). Your neighbours still "
                        "see you from zero-hop adverts and your message replies, so flood mainly when distant nodes "
                        "need to rediscover you. Leave both Off to advertise only when you tap the buttons above."),
                     "sub", true);
  note->set_margin_start(2);
  col.pack_start(*note, false, false);
}

void SettingsTab::replies(Gtk::Box& col) {
  auto* c = cardBox(col, "Quick replies");
  c->pack_start(*label(tr("Sent with one click from a conversation's quick replies. Up to 100 characters each; "
                          "Enter or leaving the field saves it."),
                       "sub", true),
                false, false);
  for (int i = 0; i < kQuickReplies; ++i) {
    char b[kQuickReplyMax] = "";
    touchPrefsGetQuickReply(i, b, sizeof b);
    auto* e = Gtk::manage(new Gtk::Entry());
    e->set_text(utf8(b));
    e->set_max_length(kQuickReplyMax - 1);
    e->set_placeholder_text(fmt("%s %d", tr("Quick reply").c_str(), i + 1));
    auto save = [e, i] {
      const std::string t = clipUtf8(e->get_text(), kQuickReplyMax - 1);
      char cur[kQuickReplyMax] = "";
      touchPrefsGetQuickReply(i, cur, sizeof cur);
      if (t == cur) return;
      if (touchPrefsSetQuickReply(i, t.c_str())) {
        if (MainWindow* w = win()) {
          w->toast(tr("Quick reply saved"));
          w->poke();
        }
      } else if (MainWindow* w = win()) {
        w->toast(tr("Save failed"), true);
      }
    };
    e->signal_activate().connect(save);
    e->signal_focus_out_event().connect([save](GdkEventFocus*) {
      save();
      return false;
    });
    c->pack_start(*e, false, false);
  }
}

// ---- GPS ------------------------------------------------------------------------------
// The line under the GPS switch (buildGpsPage's gps_status): what the GPS is doing, in
// the small font. Its height is the tallest text it can hold, so a fix arriving never
// moves the rows below; a click on it flips the switch, as a tap on the LVGL line does.
class GpsLine : public Painted {
public:
  explicit GpsLine(const WadaDeskGps& g) : g_(g) {
    setClickable(true);
    set_can_focus(false);   // the switch above it is the Tab stop
  }
  void set(const WadaDeskGps& g) {
    if (!strcmp(g.line, g_.line) && !strcmp(g.probe_search, g_.probe_search)) return;
    g_ = g;
    const int w = get_allocated_width();
    if (w > 1 && heightFor(w) != get_allocated_height()) queue_resize();
    queue_draw();
  }

protected:
  int heightFor(int w) override {
    int h = 0;
    for (const char* s : {g_.probe_search, g_.probe_fix, g_.line})
      h = std::max(h, layoutH(layout(*this, utf8(s), f12(), std::max(1, w - 2), 0)));
    return h;
  }
  void paint(const Cr& cr, int w, int) override {
    wd::draw(cr, layout(*this, utf8(g_.line), f12(), std::max(1, w - 2), 0), 2, 0, T.sub);
  }

private:
  WadaDeskGps g_;
};

// A computer has no receiver of its own (a position comes from WADA_GPS), so of
// buildGpsPage there are the switch, its line and Location privacy; on the Cardputer
// Zero the line is its receiver's (gpsd or the Cap's), and City on Home is there too.
void SettingsTab::gps(Gtk::Box& col) {
  WadaDeskGps g;
  wadaDeskGps(g);
  auto* line = Gtk::manage(new GpsLine(g));
  auto refresh = [line] {
    WadaDeskGps now;
    wadaDeskGps(now);
    line->set(now);
  };
  auto* c = cardBox(col, nullptr);
  Gtk::Switch* sw = switchRow(*c, "GPS", nullptr, on(WADA_DESK_SET_GPS), true,
                              [refresh](bool v) {
                                if (v != on(WADA_DESK_SET_GPS)) put(WADA_DESK_SET_GPS, v ? 1 : 0);
                                refresh();
                              },
                              nullptr);
  line->on_click = [sw] { sw->set_active(!sw->get_active()); };
  c->pack_start(*line, false, false);
  if (wadaDeskHasCityLocator())
    switchRow(*c, "City on Home",
              "With cities.bin in /var/lib/wadamesh-zero, Home shows the city you are in instead of the node name.",
              on(WADA_DESK_SET_CITY_ON_HOME), true, setter(WADA_DESK_SET_CITY_ON_HOME), nullptr);
  // Re-texted every second while the page is open (refreshSettingsSectionSubtitles),
  // and the switch kept with the GPS should something else turn it on or off.
  gpsPoll_ = Glib::signal_timeout().connect(
      [sw, line, refresh] {
        if (!line->get_mapped()) return true;
        refresh();
        const bool o = on(WADA_DESK_SET_GPS);
        if (sw->get_active() != o) sw->set_active(o);
        return true;
      },
      1000);

  auto* p = cardBox(col, "Privacy");
  pickRow(*p, "Location privacy",
          "Others see your advertised position shifted by up to this much; your own map keeps the real fix.",
          {{tr("Exact")}, {"100 m"}, {"250 m"}, {"1 km"}}, (int)get(WADA_DESK_SET_GPS_FUZZ), true,
          [](int v) { put(WADA_DESK_SET_GPS_FUZZ, (uint32_t)v); });
}

// ---- Display, Sound, Keyboard ---------------------------------------------------------
void SettingsTab::display(Gtk::Box& col) {
  auto* c = cardBox(col, "Layout");
  pickRow(*c, "Text size", "Makes every screen's text and controls bigger.",
          {{tr("Normal")}, {tr("Large")}, {tr("Huge")}}, (int)get(WADA_DESK_SET_TEXT_SIZE), true,
          [](int v) { put(WADA_DESK_SET_TEXT_SIZE, (uint32_t)v); });
  pickRow(*c, "Navigation bar", "On the left or right it becomes a rail.",
          {{tr("Bottom"), nullptr, WADA_DESK_NAV_BOTTOM},
           {tr("Top"), nullptr, WADA_DESK_NAV_TOP},
           {tr("Left"), nullptr, WADA_DESK_NAV_LEFT},
           {tr("Right"), nullptr, WADA_DESK_NAV_RIGHT}},
          (int)get(WADA_DESK_SET_NAV_POS), true, [](int v) { put(WADA_DESK_SET_NAV_POS, (uint32_t)v); });
  auto* u = cardBox(col, "Status bar & units");
  switchRow(*u, "Hide device name", "Keeps your node's name off the status bar.", on(WADA_DESK_SET_HIDE_NAME), true,
            setter(WADA_DESK_SET_HIDE_NAME), nullptr);
  switchRow(*u, "Distance in miles", nullptr, on(WADA_DESK_SET_MILES), true, setter(WADA_DESK_SET_MILES), nullptr);
}

std::string slotText(uint32_t slot) {
  slot %= 48;
  if (on(WADA_DESK_SET_CLOCK_12H)) {
    const unsigned h = slot / 2 % 12;
    return fmt("%u:%02u %s", h ? h : 12, slot % 2 * 30, slot < 24 ? "AM" : "PM");
  }
  return fmt("%02u:%02u", slot / 2, slot % 2 * 30);
}

void SettingsTab::sound(Gtk::Box& col) {
  auto* s = cardBox(col, "Sound");
  const bool snd = on(WADA_DESK_SET_SOUND);
  switchRow(*s, "Sound", "Off silences everything below.", snd, true,
            [this](bool v) {
              put(WADA_DESK_SET_SOUND, v);
              later([this] { page(); });   // the rows under it follow
            },
            nullptr);
  bool muted = false;
  const int vol = wadaDeskSystemVolume(&muted);
  if (vol != -2) {   // the system's volume: set in the system's Settings, the chimes play at it
    infoRow(*s, "Volume", muted ? tr("Off") : vol < 0 ? tr("System") : fmt("%d%%", vol));
    s->pack_start(*label(tr("Volume follows the system Settings."), "sub", true), false, false);
  }
  auto* c = cardBox(col, "Play a sound for");
  switchRow(*c, "Messages", nullptr, on(WADA_DESK_SET_SOUND_MESSAGES), snd, setter(WADA_DESK_SET_SOUND_MESSAGES),
            nullptr);
  switchRow(*c, "Direct messages", nullptr, on(WADA_DESK_SET_SOUND_DIRECT), snd, setter(WADA_DESK_SET_SOUND_DIRECT),
            nullptr);
  switchRow(*c, "@ mentions", "A mention has its own sound and switch, so it can get through when messages are quiet.",
            on(WADA_DESK_SET_SOUND_MENTIONS), snd, setter(WADA_DESK_SET_SOUND_MENTIONS), nullptr);
  auto* d = cardBox(col, "Do Not Disturb");
  switchRow(*d, "Do Not Disturb", "Between these times every day, messages arrive without a sound, a buzz or a lit screen.",
            on(WADA_DESK_SET_DND), true, setter(WADA_DESK_SET_DND), nullptr);
  auto slotStep = [](uint8_t which) {
    return [which](int dir) {
      uint32_t v = get(which) % 48;
      if (dir) {
        v = (v + 48 + (uint32_t)(dir > 0 ? 1 : 47)) % 48;
        put(which, v);
      }
      return slotText(v);
    };
  };
  stepperRow(*d, "From", nullptr, "-30m", "+30m", slotStep(WADA_DESK_SET_DND_START));
  stepperRow(*d, "Until", nullptr, "-30m", "+30m", slotStep(WADA_DESK_SET_DND_END));
}

void SettingsTab::keyboard(Gtk::Box& col) {
  auto* c = cardBox(col, "Keyboard");
  switchRow(*c, "Enter key sends message", "Off: Enter adds a new line, and Send sends.", on(WADA_DESK_SET_ENTER_SENDS),
            true, setter(WADA_DESK_SET_ENTER_SENDS), nullptr);
  c->pack_start(*label(tr("Shift+Enter always adds a new line, Ctrl+Enter always sends. Ctrl+1 to Ctrl+5 switch the tabs; Esc goes back."),
                       "sub", true),
                false, false);
}

// ---- Language, Clock & time ----------------------------------------------------------
void SettingsTab::language(Gtk::Box& col) {
  auto* c = cardBox(col, "Language");
  // With a language file from the Store in use, no button is it: its base language's
  // button (English, mostly) switches to that one too.
  const int cur = wadaDeskLanguageFile(nullptr, 0) ? -1 : i18nGetLang();
  auto* fb = Gtk::manage(new Gtk::FlowBox());
  fb->set_selection_mode(Gtk::SELECTION_NONE);
  fb->set_homogeneous(true);
  fb->set_min_children_per_line(1);
  fb->set_max_children_per_line(3);
  fb->set_column_spacing(S.sc(8));
  fb->set_row_spacing(S.sc(8));
  for (int i = 0; i < LANG_COUNT; ++i) {
    auto* b = Gtk::manage(new Gtk::Button(kUiLangNames[i]));
    addClass(*b, i == cur ? "tile picked f14" : "tile f14");
    b->set_size_request(S.sc(150), S.sc(34));
    b->signal_clicked().connect([i, cur] {
      if (i != cur) put(WADA_DESK_SET_LANGUAGE, (uint32_t)i);
    });
    fb->add(*b);
  }
  for (Gtk::Widget* ch : fb->get_children()) ch->set_can_focus(false);
  c->pack_start(*fb, false, false);
}

// The time zones as Settings' picker lists them, the one in use picked.
void pickTimezone(std::function<void()> done) {
  if (!win()) return;
  auto* d = new Gtk::Dialog(tr("Time zone"), *win(), true);
  d->set_default_size(S.z(420), S.z(480));
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  auto* sw = scroller();
  auto* list = Gtk::manage(new Gtk::ListBox());
  list->set_selection_mode(Gtk::SELECTION_SINGLE);
  list->set_activate_on_single_click(true);
  const int cur = (int)get(WADA_DESK_SET_TIMEZONE), n = touchPrefsTimezoneCount();
  Gtk::ListBoxRow* sel = nullptr;
  for (int r = 0; r < n; ++r) {
    const int id = touchPrefsTimezoneAt(r);
    auto* row = Gtk::manage(new Gtk::ListBoxRow());
    auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
    h->set_border_width(S.sc(7));
    auto* l = label(utf8(touchPrefsTimezoneLabel(id)), id == cur ? "f14 semi" : "f14");
    h->pack_start(*l, true, true);
    if (id == cur) h->pack_end(*iconLabel(UI_ICON_CHECK, "glow"), false, false);
    row->add(*h);
    row->set_data("tz", GINT_TO_POINTER(id + 1));
    list->append(*row);
    if (id == cur) sel = row;
  }
  list->signal_row_activated().connect([d, done](Gtk::ListBoxRow* row) {
    const int id = GPOINTER_TO_INT(row->get_data("tz")) - 1;
    d->response(Gtk::RESPONSE_OK);
    if (id >= 0) {
      put(WADA_DESK_SET_TIMEZONE, (uint32_t)id);
      later(done);
    }
  });
  sw->add(*list);
  d->get_content_area()->pack_start(*sw, true, true);
  d->signal_response().connect([d](int) {
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show_all();
  if (sel) {
    list->select_row(*sel);
    sel->grab_focus();
  }
}

void SettingsTab::clock(Gtk::Box& col) {
  auto* c = cardBox(col, "Time zone");
  auto* tz = actionRow(*c, UI_ICON_GLOBE, tr("Time zone"), utf8(touchPrefsTimezoneLabel((int)get(WADA_DESK_SET_TIMEZONE))));
  tz->signal_clicked().connect([this] { later([this] { pickTimezone([this] { page(); }); }); });
  stepperRow(*c, "Custom UTC offset", "Used only when the time zone is Custom (UTC offset).", "-1 h", "+1 h", [](int dir) {
    int off = (int)(int32_t)get(WADA_DESK_SET_TIME_OFFSET);
    if (dir) {
      off = std::max(-23, std::min(23, off + dir));
      put(WADA_DESK_SET_TIME_OFFSET, (uint32_t)(int32_t)off);
    }
    return off ? fmt("%+d h", off) : std::string("0 h");
  });
  switchRow(*c, "12-hour clock", nullptr, on(WADA_DESK_SET_CLOCK_12H), true, setter(WADA_DESK_SET_CLOCK_12H), nullptr);
}

// ---- Theme ----------------------------------------------------------------------------
// Background > Image: a JPEG from this computer, copied in among the app's own files
// (it reads its picture from its storage, where the device's picker leaves one).
void usePicture(const std::string& src) {
  MainWindow* w = win();
  auto fail = [w](const std::string& why) {
    if (w) w->toast(why, true);
  };
  std::string data;
  try {
    data = Glib::file_get_contents(src);
  } catch (const Glib::Error& e) {
    return fail(e.what());
  }
  if (data.size() < 4 || (unsigned char)data[0] != 0xFF || (unsigned char)data[1] != 0xD8)
    return fail(tr("Only JPEG pictures can be used"));
  if (data.size() > 4u * 1024 * 1024) return fail(tr("That picture is over 4 MB"));
  std::string base = Glib::path_get_basename(src), ext;
  const size_t dot = base.rfind('.');
  if (dot != std::string::npos && dot > 0) {
    ext = clipUtf8(base.substr(dot), 8);
    base.erase(dot);
  }
  base = clipUtf8(base, 60);
  const std::string dir = Glib::build_filename(wadaHostDataDir(), "spiffs", "pictures");
  g_mkdir_with_parents(dir.c_str(), 0755);
  std::string name;
  for (int k = 1;; ++k) {   // its own name, or name-2 when another picture has that
    if (k > 99) return fail(tr("Save failed"));
    name = k == 1 ? base + ext : fmt("%s-%d%s", base.c_str(), k, ext.c_str());
    const std::string at = Glib::build_filename(dir, name);
    if (!Glib::file_test(at, Glib::FILE_TEST_EXISTS)) {
      try {
        Glib::file_set_contents(at, data);
      } catch (const Glib::Error& e) {
        return fail(e.what());
      }
      break;
    }
    std::string have;
    try {
      have = Glib::file_get_contents(at);
    } catch (const Glib::Error&) {
    }
    if (have == data) break;   // in already
  }
  if (!wadaDeskSetBackgroundImage(("/pictures/" + name).c_str())) return fail(tr("Save failed"));
  if (w) {
    w->barsChanged();
    w->poke();
  }
}

void pickPicture() {
  if (!win()) return;
  auto* d = new Gtk::FileChooserDialog(*win(), tr("Choose an image"), Gtk::FILE_CHOOSER_ACTION_OPEN);
  d->set_modal(true);
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  d->add_button(tr("Choose"), Gtk::RESPONSE_ACCEPT);
  d->set_default_response(Gtk::RESPONSE_ACCEPT);
  auto f = Gtk::FileFilter::create();
  f->set_name(tr("JPEG pictures"));
  for (const char* pat : {"*.jpg", "*.jpeg", "*.JPG", "*.JPEG", "*.jpe", "*.jfif"}) f->add_pattern(pat);
  d->add_filter(f);
  if (const char* pics = g_get_user_special_dir(G_USER_DIRECTORY_PICTURES)) d->set_current_folder(pics);
  d->signal_response().connect([d](int r) {
    const std::string src = r == Gtk::RESPONSE_ACCEPT ? std::string(d->get_filename()) : std::string();
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
    if (!src.empty()) later([src] { usePicture(src); });
  });
  d->show();
}

void SettingsTab::theme(Gtk::Box& col, const ThemeState& ts) {
  // Mode: Night and Day, each a little screen in its colours, then High contrast.
  {
    auto* c = cardBox(col, "Mode");
    std::vector<Opt> o;
    const bool hc = ts.hc, day = ts.day;
    for (int d = 0; d < 2; ++d) {
      WadaDeskLook lk;
      wadaDeskLookFor(modeOf(d == 1, hc), ts.more, ts.style, true, lk);
      o.push_back({tr(d ? "Day" : "Night"), [lk, hc](const Cr& cr, Gtk::Widget&, int w, int h) {
                     miniScreen(cr, w, h, lk, hc);
                   },
                   -1, d ? UI_ICON_SUN : UI_ICON_MOON});
    }
    pickRow(*c, nullptr, nullptr, o, day ? 1 : 0, true,
            [hc](int d) { put(WADA_DESK_SET_THEME_MODE, modeOf(d == 1, hc)); }, S.sc(30));
    switchRow(*c, "High contrast", "Black and white with heavy outlines, for bright sun or low vision.", hc, true,
              [day](bool v) { put(WADA_DESK_SET_THEME_MODE, modeOf(day, v)); }, nullptr);
  }

  // Accent colour: the swatches, the one in use picked, and Custom for any colour.
  {
    auto* c = cardBox(col, "Accent colour");
    const uint32_t* sw = nullptr;
    const int n = std::max(0, wadaDeskAccentSwatches(&sw));
    const std::vector<uint32_t> cols(sw, sw + n);
    const uint32_t acc = get(WADA_DESK_SET_ACCENT) & 0xFFFFFFu;
    const int at = (int)(std::find(cols.begin(), cols.end(), acc) - cols.begin());
    const bool listed = at < n;
    swatchRow(*c, cols, {}, listed ? at : -1, !ts.locked,
              [cols](int i) { put(WADA_DESK_SET_ACCENT, cols[(size_t)i]); });
    auto* cu = dotButton(tr("Custom"), listed ? T.sub : acc, !listed);
    cu->set_name("k:custom");
    cu->set_sensitive(!ts.locked);
    cu->signal_clicked().connect([acc] {
      pickColour(tr("Custom"), acc, [](uint32_t v) { put(WADA_DESK_SET_ACCENT, v); });
    });
    c->pack_start(*cu, false, false);
    if (ts.locked) c->pack_start(*lockNote(ts.hc), false, false);
  }

  // Colour: Mute colours and animations (its tones under it while it is on), then
  // MORE COLORS! with its styles right under it, then Taste the rainbow.
  {
    auto* c = cardBox(col, "Colour");
    switchRow(*c, "Mute colours and animations",
              "Nothing moves, no boot animation, quiet colours and solid panels. Your other colour choices come back "
              "when it is off.",
              ts.muted, true, setter(WADA_DESK_SET_MUTED), nullptr);
    if (ts.muted && !ts.hc) {
      WadaDeskTone tones[16];
      const int n = wadaDeskMuteTones(tones, 16);
      std::vector<Opt> o;
      for (int i = 0; i < n; ++i) {
        const WadaDeskTone t = tones[i];
        o.push_back({utf8(t.name), [t](const Cr& cr, Gtk::Widget&, int w, int h) { toneDots(cr, w, h, t); }});
      }
      pickRow(*c, nullptr, nullptr, o, (int)get(WADA_DESK_SET_MUTE_TONE), true,
              [](int i) { put(WADA_DESK_SET_MUTE_TONE, (uint32_t)i); }, S.sc(13));
      switchRow(*c, "Tone the whole screen", "Off: only the accent takes the tone.", on(WADA_DESK_SET_MUTE_WHOLE), true,
                setter(WADA_DESK_SET_MUTE_WHOLE), nullptr);
    }
    switchRow(*c, "MORE COLORS!", "A colour for every section, coloured status icons, names and glyphs in their own hue.",
              ts.more, !ts.locked, setter(WADA_DESK_SET_MORE_COLORS), nullptr);
    static const char* const kStyles[4] = {"Regular", "Neon", "Pastel", "Phosphor"};
    std::vector<Opt> o;
    for (int i = 0; i < 4; ++i) {
      WadaDeskLook lk;
      wadaDeskLookFor(ts.mode, true, (uint8_t)i, false, lk);
      const std::array<uint32_t, 3> cs = {lk.glow, lk.hue_people, lk.hue_radio};
      const bool neon = i == 1;
      o.push_back({tr(kStyles[i]), [cs, neon](const Cr& cr, Gtk::Widget&, int w, int h) {
                     styleDots(cr, w, h, cs, neon);
                   }});
    }
    pickRow(*c, nullptr, nullptr, o, ts.more ? ts.style : -1, ts.more,
            [](int i) { put(WADA_DESK_SET_COLOR_STYLE, (uint32_t)i); }, S.sc(16));
    switchRow(*c, "Taste the rainbow", "Every app and page its own colour, with a little motion.", ts.rainbow, !ts.locked,
              setter(WADA_DESK_SET_RAINBOW), nullptr);
    if (ts.locked) c->pack_start(*lockNote(ts.hc), false, false);
  }

  // Background: what is behind every screen. Muted, it is the plain theme.
  {
    auto* c = cardBox(col, "Background");
    WadaDeskLook lk;
    wadaDeskLookFor(ts.mode, ts.more, ts.style, true, lk);
    const int set = (int)get(WADA_DESK_SET_BACKGROUND), kind = ts.muted ? 4 : set;
    static const char* const kNames[5] = {"Still aurora", "Moving aurora", "Colour", "Image", "None"};
    std::vector<Opt> o;
    const bool day = ts.day, rainbow = ts.rainbow;
    for (int i = 0; i < 5; ++i) {
      if (i == 3 && !wadaDeskCanPicture()) continue;
      o.push_back({tr(kNames[i]), [i, lk, day, rainbow](const Cr& cr, Gtk::Widget& wd, int w, int h) {
                     bgSwatch(cr, wd, w, h, i, lk, day, rainbow);
                   },
                   i});
    }
    pickRow(*c, nullptr, nullptr, o, ts.hc ? -1 : kind, !ts.locked,
            [](int v) { put(WADA_DESK_SET_BACKGROUND, (uint32_t)v); }, S.sc(26));
    if (!ts.locked && set == 2) {
      const uint32_t bgc = get(WADA_DESK_SET_BG_COLOR), init = bgc == 0xFFFFFFFFu ? lk.glow : bgc;
      auto* b = dotButton(tr("Choose the colour"), lk.bg_color, false);
      b->set_name("k:bgcolour");
      b->signal_clicked().connect([init] {
        pickColour(tr("Choose the colour"), init, [](uint32_t v) { put(WADA_DESK_SET_BG_COLOR, v & 0xFFFFFFu); });
      });
      c->pack_start(*b, false, false);
    }
    if (!ts.locked && set == 3 && wadaDeskCanPicture()) {
      char path[192] = "";
      wadaDeskBackgroundImage(path, sizeof path);
      const char* base = strrchr(path, '/');
      base = base ? base + 1 : (strncmp(path, "sd:", 3) ? path : path + 3);
      auto* b = Gtk::manage(new Gtk::Button());
      addClass(*b, "tile act");
      b->set_name("k:picture");
      b->set_size_request(-1, S.sc(32));
      b->set_halign(Gtk::ALIGN_START);
      auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(7)));
      h->pack_start(*iconLabel(UI_ICON_IMAGE, "sub"), false, false);
      auto* l = label(base[0] ? utf8(base) : tr("Choose an image"), "f14");
      l->set_ellipsize(Pango::ELLIPSIZE_MIDDLE);
      l->set_max_width_chars(40);
      h->pack_start(*l, false, false);
      b->add(*h);
      b->signal_clicked().connect([] { later(pickPicture); });
      c->pack_start(*b, false, false);
      pickRow(*c, "Picture dimming", "Darker with Night, lighter with Day, so the text on it stays readable.",
              {{tr("Off")}, {tr("Light")}, {tr("Medium")}, {tr("Strong")}}, (int)get(WADA_DESK_SET_BG_DIM), true,
              [](int v) { put(WADA_DESK_SET_BG_DIM, (uint32_t)v); });
    }
    switchRow(*c, "Glass tiles", "Widgets, cards and panel tiles let the background show through. Off: solid tiles.",
              on(WADA_DESK_SET_GLASS) && !ts.muted, !ts.locked && set != 4, setter(WADA_DESK_SET_GLASS), nullptr);
    if (ts.locked) c->pack_start(*lockNote(ts.hc), false, false);
  }

  // Chats: the icons (three sample names as each kind), the bubbles, compact messages.
  {
    auto* c = cardBox(col, "Chats");
    c->pack_start(*label(tr("Chat icons"), "f14"), false, false);
    static const char* const kSample[3] = {"Kees", "#hiking", "Mira"};
    std::vector<Opt> o;
    for (int i = 0; i < 2; ++i) {
      std::array<WadaDeskAvatar, 3> av;
      for (int k = 0; k < 3; ++k) wadaDeskAvatarAs(kSample[k], k == 1, i == 1, av[(size_t)k]);
      o.push_back({tr(i ? "Initials" : "Glyphs"), [av](const Cr& cr, Gtk::Widget& wd, int w, int h) {
                     const double sz = std::min<double>(h, S.sc(24)), gap = S.sc(6);
                     double x = std::round((w - 3 * sz - 2 * gap) / 2);
                     for (const WadaDeskAvatar& a : av) {
                       avatar(cr, wd, a, x, std::round((h - sz) / 2), sz);
                       x += sz + gap;
                     }
                   }});
    }
    pickRow(*c, nullptr, nullptr, o, (int)get(WADA_DESK_SET_CHAT_ICONS), true,
            [](int v) { put(WADA_DESK_SET_CHAT_ICONS, (uint32_t)v); }, S.sc(24));
    switchRow(*c, "Colourful bubbles", "Names are always in colour; this colours the bubbles too.",
              on(WADA_DESK_SET_COLORFUL_BUBBLES), true, setter(WADA_DESK_SET_COLORFUL_BUBBLES), nullptr);
    switchRow(*c, "Compact messages (IRC style)", nullptr, on(WADA_DESK_SET_COMPACT_CHAT), true,
              setter(WADA_DESK_SET_COMPACT_CHAT), nullptr);
  }
}

// ---- General --------------------------------------------------------------------------
void SettingsTab::general(Gtk::Box& col) {
  {
    auto* c = cardBox(col, "Mesh");
    auto* b = actionRow(*c, UI_ICON_RADIO, tr("Send advert now"), "", false);
    b->set_name("k:advert-now");
    b->signal_clicked().connect([] {
      wadaDeskAdvertNow();
      if (MainWindow* w = win()) w->poke();
    });
  }
  {
    auto* c = cardBox(col, "Chat history");
    std::vector<Opt> caps = {{"100"}, {"250"}, {"500"}, {"1000"}, {"2000"}, {tr("No limit")}};
    pickRow(*c, "Keep per chat",
            "Older messages in a chat are dropped past this. A very large or unlimited history makes the chat list "
            "slower.",
            caps, (int)get(WADA_DESK_SET_HIST_CAP), true, [this](int v) {
              if (v < 5) {
                put(WADA_DESK_SET_HIST_CAP, (uint32_t)v);
                return;
              }
              // Only the confirm commits: a dismissed one leaves the old limit, and its tile lit.
              repick(*this, "Keep per chat", (int)get(WADA_DESK_SET_HIST_CAP));
              if (MainWindow* w = win())
                confirm(*w,
                        tr("Turn the history limit off?\n\nA busy channel can then fill the whole message store, "
                           "which uses more space and makes the chat list and app noticeably slower. Only do this "
                           "if you really need the full backlog."),
                        tr("Turn off"), false, [this] {
                          put(WADA_DESK_SET_HIST_CAP, 5);
                          repick(*this, "Keep per chat", 5);
                        });
            });
    pickRow(*c, "Save in the foreground after",
            "After this many failed background saves the chat is saved straight away, which can stutter the screen "
            "for a moment. Off keeps retrying in the background.",
            {{tr("Off")}, {"1"}, {"2"}, {"3"}, {"5"}, {"8"}}, (int)get(WADA_DESK_SET_HIST_SYNC), true,
            [](int v) { put(WADA_DESK_SET_HIST_SYNC, (uint32_t)v); });
  }
}

// ---- Backups, Import settings ---------------------------------------------------------
}  // namespace

// A full-width button with its glyph and name centred on it (setButton): "primary", the
// page's one main action, in the glow; "dangerbtn", in red letters.
Gtk::Button* wideButton(Gtk::Box& card, const char* glyph, const std::string& name, const char* cls) {
  auto* b = Gtk::manage(new Gtk::Button());
  addClass(*b, cls);
  b->set_size_request(-1, S.sc(36));
  auto* h = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(7)));
  h->set_halign(Gtk::ALIGN_CENTER);
  h->pack_start(*iconLabel(glyph), false, false);
  auto* n = label(name, strcmp(cls, "primary") == 0 ? "f14 semi" : "f14");
  n->set_ellipsize(Pango::ELLIPSIZE_END);
  h->pack_start(*n, true, true);
  b->add(*h);
  card.pack_start(*b, false, false);
  return b;
}

void note(Gtk::Box& card, const std::string& text) { card.pack_start(*label(text, "sub", true), false, false); }

namespace {

// The import, once asked (confirmBackupImport). It restarts the app a moment later, with
// the counts up meanwhile, so the window takes nothing more till then.
void confirmImport(const std::string& path) {
  MainWindow* w = win();
  if (!w) return;
  confirm(*w, tr("Import this backup?\nReplaces identity,\nchannels & contacts,\nthen reboots."), tr("Import"), false,
          [path] {
            const bool restarting = wadaDeskBackupImport(path.c_str());
            if (MainWindow* m = win()) {
              if (restarting) m->restarting();
              m->poke();
            }
          },
          true);
}

// A picked file's name among the app's own, as the browser names it (app.js): each
// character but a letter, digit, '.', '_' and '-' an '_' (two for one JavaScript counts
// as two), no dot first, 48 at most, and .json at the end.
std::string backupFileName(const std::string& picked) {
  std::string n;
  for (unsigned char ch : picked) {
    if (ch < 0x80 && (g_ascii_isalnum(ch) || ch == '.' || ch == '_' || ch == '-')) n += (char)ch;
    else if (ch >= 0xF0) n += "__";
    else if (ch < 0x80 || ch >= 0xC0) n += '_';   // not a continuation byte
  }
  n.erase(0, n.find_first_not_of('.'));
  if (n.size() > 48) n.resize(48);
  if (n.empty()) n = "import.json";
  if (n.size() < 5 || g_ascii_strcasecmp(n.c_str() + n.size() - 5, ".json") != 0) n += ".json";
  return n;
}

// Import from this computer: the file copied in among the app's own, where the browser's
// picker leaves one, then the same confirm as for a saved one.
void SettingsTab::adoptBackup(const std::string& src) {
  MainWindow* w = win();
  auto bad = [w] {
    if (w) w->toast(tr("Import failed (bad/unreadable JSON)"), true, 2400);
  };
  GStatBuf st;
  if (g_stat(src.c_str(), &st) != 0 || st.st_size > 4 * 1024 * 1024) return bad();   // a backup is ~60 KB
  std::string data;
  try {
    data = Glib::file_get_contents(src);
  } catch (const Glib::Error&) {
    return bad();
  }
  const std::string name = backupFileName(Glib::path_get_basename(src));
  const std::string dir = Glib::build_filename(wadaHostDataDir(), "spiffs");
  g_mkdir_with_parents(dir.c_str(), 0755);
  try {
    Glib::file_set_contents(Glib::build_filename(dir, name), data);
  } catch (const Glib::Error& e) {
    if (w) w->toast(e.what(), true);
    return;
  }
  if (cur_ == SET_BACKUPS) page();   // among the saved backups now
  confirmImport("int:/" + name);
}

void SettingsTab::pickBackup() {
  if (!win()) return;
  auto* d = new Gtk::FileChooserDialog(*win(), tr("Import from this computer"), Gtk::FILE_CHOOSER_ACTION_OPEN);
  d->set_modal(true);
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  d->add_button(tr("Choose"), Gtk::RESPONSE_ACCEPT);
  d->set_default_response(Gtk::RESPONSE_ACCEPT);
  auto f = Gtk::FileFilter::create();
  f->set_name(tr("Backup files"));
  f->add_mime_type("application/json");
  for (const char* pat : {"*.json", "*.JSON"}) f->add_pattern(pat);   // GTK 3 matches case and all
  d->add_filter(f);
  const char* downloads = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
  d->set_current_folder(downloads ? std::string(downloads) : Glib::get_home_dir());
  d->signal_response().connect([this, d](int r) {
    const std::string src = r == Gtk::RESPONSE_ACCEPT ? std::string(d->get_filename()) : std::string();
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
    if (!src.empty()) later([this, src] { adoptBackup(src); });
  });
  d->show();
}

// Import backup (openBackupPicker): none, a word; one, straight to its confirm; more,
// Import settings to pick one from.
void SettingsTab::importBackup() {
  std::vector<WadaDeskBackup> list(24);   // as many as the device lists (kBackupMax)
  const int n = wadaDeskBackups(list.data(), (int)list.size());
  if (n <= 0) {
    if (MainWindow* w = win()) w->toast(tr("No backups available to restore."), true, 2000);
  } else if (n == 1) {
    confirmImport(list[0].path);
  } else {
    later([this] { open(SET_BACKUP_PICK); });
  }
}

void SettingsTab::backups(Gtk::Box& col) {
  // One backup file. Timestamped, every export is a new snapshot; without, it reuses the
  // fixed name the MeshCore app reads and writes.
  {
    auto* c = cardBox(col, "Export");
    auto* b = wideButton(*c, WD_ICON_SAVE, tr("Export backup"), "primary");
    b->set_name("k:export");
    b->signal_clicked().connect([this] {
      wadaDeskBackupExport();
      if (MainWindow* w = win()) w->poke();
      later([this] { page(); });   // its file in the list
    });
    switchRow(*c, "Append timestamp", "Off reuses meshcore-backup.json, the file name the MeshCore app uses.",
              on(WADA_DESK_SET_BACKUP_STAMP), true, setter(WADA_DESK_SET_BACKUP_STAMP), nullptr);
    std::string where = tr("Kept in the app, with a copy in %s.");
    const size_t at = where.find("%s");
    if (at != std::string::npos) where.replace(at, 2, Glib::build_filename(wadaHostDataDir(), "downloads"));
    note(*c, where);
  }
  // Restore: every saved backup in a picker, then a confirmation.
  {
    auto* c = cardBox(col, "Import");
    auto* b = actionRow(*c, WD_ICON_DOWNLOAD, tr("Import backup"), "");
    b->set_name(fmt("k:cat:%d", SET_BACKUP_PICK));   // Back from Import settings lands here
    b->signal_clicked().connect([this] { importBackup(); });
    b = actionRow(*c, WD_ICON_UPLOAD, tr("Import from this computer"), "");
    b->set_name("k:import-file");
    b->signal_clicked().connect([this] { pickBackup(); });
    note(*c, tr("Replaces identity, channels and contacts with the backup's, then restarts."));
  }
  // What is saved now, each with its own delete.
  {
    auto* c = cardBox(col, "Saved backups");
    std::vector<WadaDeskBackup> list(24);
    list.resize((size_t)std::max(0, wadaDeskBackups(list.data(), (int)list.size())));
    if (list.empty()) note(*c, tr("No backups yet. Use Export backup above to create one."));
    for (size_t i = 0; i < list.size(); ++i) {
      auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(10)));
      auto* n = label(utf8(list[i].label), "f14");
      n->set_ellipsize(Pango::ELLIPSIZE_END);
      n->set_margin_start(2);
      row->pack_start(*n, true, true);
      auto* del = Gtk::manage(new Gtk::Button());
      addClass(*del, "dangerbtn tight");
      del->add(*iconLabel(UI_ICON_TRASH_2));
      del->set_size_request(S.sc(40), S.sc(32));
      del->set_valign(Gtk::ALIGN_CENTER);
      del->set_tooltip_text(tr("Delete"));
      del->set_name(fmt("k:del:%d", (int)i));
      const std::string path = list[i].path;
      del->signal_clicked().connect([this, path, i] {
        MainWindow* w = win();
        if (!w) return;
        confirm(*w, tr("Delete this backup file?\nThis cannot be undone."), tr("Delete"), true, [this, path, i] {
          wadaDeskBackupDelete(path.c_str());
          if (MainWindow* m = win()) m->poke();
          page();
          // Under the keyboard: on the row that took its place, else the one above, else Export.
          if (!focusVisible(*this) || findNamed(*this, fmt("k:del:%d", (int)i))) return;
          Gtk::Widget* f = i > 0 ? findNamed(*this, fmt("k:del:%d", (int)i - 1)) : nullptr;
          if (!f) f = findNamed(*this, "k:export");
          if (f) f->grab_focus();
        });
      });
      row->pack_start(*del, false, false);
      row->set_size_request(-1, S.sc(34));
      c->pack_start(*row, false, false);
    }
  }
  {
    auto* c = cardBox(col, "Danger zone");
    auto* b = wideButton(*c, UI_ICON_TRASH_2, tr("Factory reset"), "dangerbtn");
    b->set_name("k:factory-reset");
    b->signal_clicked().connect([] {
      if (MainWindow* w = win())
        confirm(*w,
                tr("Factory reset?\n\nErases identity, contacts,\nchannels, messages, Wi-Fi\nand every setting. This\n"
                   "cannot be undone."),
                tr("Erase all"), true, [] { wadaDeskFactoryReset(); });
    });
    note(*c, tr("Erases identity, contacts, channels, messages, Wi-Fi and all settings, then reboots."));
  }
}

// Import settings (openBackupPicker's list): a click closes it for that backup's confirm.
void SettingsTab::backupPick(Gtk::Box& col) {
  std::vector<WadaDeskBackup> list(24);
  list.resize((size_t)std::max(0, wadaDeskBackups(list.data(), (int)list.size())));
  if (list.empty()) note(col, tr("No backups available to restore."));
  auto* box = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(6)));
  for (size_t i = 0; i < list.size(); ++i) {
    auto* b = Gtk::manage(new Gtk::Button());
    b->set_size_request(-1, S.sc(36));
    auto* l = label(utf8(list[i].label), "f14");
    l->set_ellipsize(Pango::ELLIPSIZE_END);
    b->add(*l);
    b->set_name(fmt("k:pick:%d", (int)i));
    const std::string path = list[i].path;
    b->signal_clicked().connect([this, path] {
      later([this, path] {
        open(SET_BACKUPS);
        confirmImport(path);
      });
    });
    box->pack_start(*b, false, false);
  }
  col.pack_start(*box, false, false);
}

// ---- App permissions ------------------------------------------------------------------
// What each app may do (buildAppPermsSettings): a card per app with its summary, which
// opens in place to the app's switches. A flip is saved there and then.
void SettingsTab::appPerms(Gtk::Box& col) {
  auto* intro = cardBox(col, nullptr);
  note(*intro, tr("What each installed app is allowed to do. Anything an app sends goes out "
                  "under your node name and cannot be told apart from a message you "
                  "typed. Private covers direct messages and room posts, and is kept "
                  "separate from channels on purpose. Turn one off to take it back."));
  std::vector<WadaDeskAppPerm> apps(96);   // as many as the device lists (kAppPermMax)
  apps.resize((size_t)std::max(0, wadaDeskAppPerms(apps.data(), (int)apps.size())));
  if (apps.empty()) note(*intro, tr("No apps installed."));
  for (const WadaDeskAppPerm& a : apps) {
    const std::string id = a.id;
    sectionName(col, utf8(a.name));
    auto* c = cardBox(col, nullptr);
    if (!permsOpen_.count(id)) {
      auto* b = actionRow(*c, UI_ICON_SHIELD_CHECK, tr("Permissions"), utf8(a.summary));
      b->set_name("k:perms:" + id);
      b->signal_clicked().connect([this, id] {
        later([this, id] {
          const bool keys = focusVisible(*this);
          permsOpen_.insert(id);
          page();
          if (Gtk::Widget* f = keys ? findNamed(*this, "k:perm:" + id + ":0") : nullptr) f->grab_focus();
        });
      });
      continue;
    }
    int bit = 0;
    for (int k = 0; const char* name = wadaDeskAppPermName(k, &bit); ++k) {
      const int on = bit;
      switchRow(*c, name, nullptr, (a.mask & on) != 0, true,
                [id, on](bool v) { wadaDeskAppPermSet(id.c_str(), on, v); },
                fmt("k:perm:%s:%d", id.c_str(), k).c_str());
    }
    if (!a.asked) note(*c, tr("Not asked yet"));
  }
}

// ---- MQTT bridge ----------------------------------------------------------------------
// Something worth stopping at (setNote's warning): an alert glyph and the text on a wash
// of the warning colour, ringed in it; in high contrast the ring alone.
void warnNote(Gtk::Box& card, const char* text) {
  auto* box = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
  box->signal_draw().connect(
      [box](const Cr& cr) {
        rrect(cr, 0.5, 0.5, box->get_allocated_width() - 1, box->get_allocated_height() - 1, S.sc(8));
        if (!T.high_contrast) {
          color(cr, T.warn, 30 / 255.0);
          cr->fill_preserve();
        }
        color(cr, T.warn, T.high_contrast ? 1.0 : 90 / 255.0);
        cr->set_line_width(1);
        cr->stroke();
        return false;
      },
      false);
  auto* ic = iconLabel(UI_ICON_CIRCLE_ALERT, "warn");
  ic->set_valign(Gtk::ALIGN_START);
  ic->set_margin_start(S.sc(8));
  ic->set_margin_top(S.sc(8));
  auto* t = label("", nullptr, true);
  t->set_markup("<span foreground=\"" + hex(T.day ? T.text : mix(T.text, T.warn, 70)) + "\">" + esc(tr(text)) +
                "</span>");
  t->set_margin_end(S.sc(8));
  t->set_margin_top(S.sc(8));
  t->set_margin_bottom(S.sc(8));
  box->pack_start(*ic, false, false);
  box->pack_start(*t, true, true);
  card.pack_start(*box, false, false);
}

// A switch row made usable or not after it was built (setSwitchEnable): the switch, and
// its name dimmed as switchRow dims one built off.
void enableSwitchRow(Gtk::Switch& sw, bool enabled) {
  sw.set_sensitive(enabled);
  if (auto* row = dynamic_cast<Gtk::Box*>(sw.get_parent()))
    for (Gtk::Widget* w : row->get_children())
      if (w != &sw) w->set_opacity(enabled ? 1.0 : 0.45);
}

// Only digits go in (lv_textarea_set_accepted_chars): typed or pasted, anything else is
// dropped and the digits among it kept.
void digitsOnly(Gtk::Entry& e) {
  e.signal_insert_text().connect(
      [&e](const Glib::ustring& text, int* pos) {
        std::string d;
        for (char ch : text.raw())
          if (ch >= '0' && ch <= '9') d += ch;
        if (d.size() == text.bytes()) return;
        if (!d.empty()) e.insert_text(d, (int)d.size(), *pos);   // back through here, all digits
        g_signal_stop_emission_by_name(e.gobj(), "insert-text");
      },
      false);
}

// A field whose text doesn't show (lv_textarea_set_password_mode).
void secret(Gtk::Entry& e) {
  e.set_visibility(false);
  e.set_input_purpose(Gtk::INPUT_PURPOSE_PASSWORD);
}

// Where the node's messages go out to a broker (buildMqttSettings): what leaves it and
// the consent that unlocks the bridge, the broker, what is forwarded and its key. The
// switches and fields apply only on Save, as one.
void SettingsTab::mqtt(Gtk::Box& col) {
  WadaDeskMqtt m;
  if (!wadaDeskMqtt(m)) {
    note(*cardBox(col, nullptr), tr("The MQTT bridge is not in this build."));
    return;
  }
  struct Ws {
    Gtk::Switch *consent = nullptr, *en = nullptr, *ch = nullptr, *dm = nullptr;
    Gtk::Entry *host = nullptr, *port = nullptr, *user = nullptr, *pwd = nullptr, *psk = nullptr;
  };
  auto w = std::make_shared<Ws>();
  auto none = [](bool) {};
  // Read before enabling: what leaves the node, and the consent that unlocks it
  // (mqttConsentCb: withdrawn, it turns the bridge off and locks it).
  {
    auto* c = cardBox(col, nullptr);
    warnNote(*c, "Highly experimental. This forwards the text, sender name and timestamp of every message your node "
                 "receives to an MQTT broker, where anyone able to read the broker can read them. Direct messages are "
                 "private messages from other people who never agreed to be shared. Use a broker you control, set an "
                 "encryption key below, and never a public broker.");
    w->consent = switchRow(*c, "I accept the privacy risk", nullptr, m.consent, true,
                           [w](bool v) {
                             if (!v) w->en->set_active(false);
                             enableSwitchRow(*w->en, v);
                           },
                           nullptr);
    w->en = switchRow(*c, "Enable MQTT bridge", nullptr, m.en, m.consent, none, nullptr);
  }
  // Where the messages go: the port a short field at the end of the host's row.
  {
    auto* c = cardBox(col, "Broker");
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
    w->host = fieldUnder(*row, "Broker host / IP", 63, "192.168.1.x");
    w->port = fieldUnder(*row, "Port", 5, "1883", false);
    w->port->get_parent()->set_size_request(S.sc(72), -1);
    w->port->set_width_chars(5);
    digitsOnly(*w->port);
    c->pack_start(*row, false, false);
    w->user = fieldUnder(*c, "Username (optional)", 31, "Leave empty if not required");
    w->pwd = fieldUnder(*c, "Password (optional)", 31, "Leave empty if not required");
    secret(*w->pwd);
  }
  // What is forwarded: channels on by default, direct messages opt-in.
  {
    auto* c = cardBox(col, "Publish");
    w->ch = switchRow(*c, "Publish channel messages", nullptr, m.ch, true, none, nullptr);
    w->dm = switchRow(*c, "Publish direct messages",
                      "Other people's private messages to you. Only to a broker you control.", m.dm, true, none,
                      nullptr);
  }
  // The key seals the payloads with AES-GCM; empty sends plaintext.
  {
    auto* c = cardBox(col, "Encryption");
    w->psk = fieldUnder(*c, "Encryption key (optional)", 32, "Empty = plaintext to a private broker");
    secret(*w->psk);
  }
  w->host->set_text(utf8(m.host));
  w->port->set_text(m.port);
  w->user->set_text(utf8(m.user));
  w->pwd->set_text(utf8(m.pwd));
  w->psk->set_text(utf8(m.psk));
  // One Save for the lot: the bridge reconnects with the new settings. Each text as many
  // bytes as the page reads back, cut between characters.
  {
    auto* c = cardBox(col, nullptr);
    auto* save = wideButton(*c, WD_ICON_SAVE, tr("Save"), "primary");
    save->set_name("k:mqtt-save");
    save->signal_clicked().connect([w] {
      const std::string host = clipUtf8(w->host->get_text(), 63), port = w->port->get_text(),
                        user = clipUtf8(w->user->get_text(), 31), pwd = clipUtf8(w->pwd->get_text(), 31),
                        psk = clipUtf8(w->psk->get_text(), 32);
      wadaDeskMqttSave({host.c_str(), port.c_str(), user.c_str(), pwd.c_str(), psk.c_str(), w->consent->get_active(),
                        w->en->get_active(), w->ch->get_active(), w->dm->get_active()});
      if (MainWindow* mw = win()) mw->poke();
    });
    note(*c, tr("Nothing above applies until you save."));
  }
}

// ---- The tab --------------------------------------------------------------------------
// The focused widget's name, when the keyboard put it there: a rebuild keeps its place.
std::string SettingsTab::focused() {
  auto* top = dynamic_cast<Gtk::Window*>(get_toplevel());
  Gtk::Widget* f = top ? top->get_focus() : nullptr;
  return f && focusVisible(*this) && f->is_ancestor(*this) ? std::string(f->get_name()) : std::string();
}

void SettingsTab::build() {
  const std::string focus = focused();   // a theme change redraws everything
  split_.setEmpty(tr("Pick a setting"));
  buildList();
  page();
  split_.lay();
  if (focus.compare(0, 2, "k:") == 0)
    if (Gtk::Widget* f = findNamed(*this, focus)) f->grab_focus();
}

void SettingsTab::buildList() {
  const double keep = listSw_ ? listSw_->get_vadjustment()->get_value() : 0;
  for (Gtk::Widget* w : list_.get_children()) {
    list_.remove(*w);
    delete w;   // remove() leaves a managed widget to us (Page::clear)
  }
  list_.pack_start(*headerRow(tr("Settings"), nullptr), false, false);
  listSw_ = scroller();
  auto* body = Gtk::manage(new Clamp(S.z(788)));
  body->set_valign(Gtk::ALIGN_START);
  body->set_margin_start(S.z(6));
  body->set_margin_end(S.z(6));
  body->set_margin_top(S.z(2));
  body->set_margin_bottom(S.z(10));
  landing(*body, ThemeState());
  listSw_->add(*body);
  list_.pack_start(*listSw_, true, true);
  list_.show_all();
  restoreScroll(*listSw_, keep);
  markList();
}

void SettingsTab::refreshList() {
  if (groups() != listed_) {   // a page came or went
    buildList();
    return;
  }
  for (CatRow* r : cats_) r->setValue(valueOf(r->page()));
}

// The row of the open page, or of the one it opens from.
void SettingsTab::markList() {
  int top = cur_;
  while (top != SET_LANDING && parentOf(top) != SET_LANDING) top = parentOf(top);
  for (CatRow* r : cats_) r->setOn(r->page() == top);
}

void SettingsTab::page() {
  double keep = 0;
  if (sw_) {
    const double at = sw_->get_vadjustment()->get_value();
    if (built_ == cur_) keep = at;
    else if (built_ == SET_RADIO) radioAt_ = at;
  }
  if (cur_ == SET_RADIO && (built_ == SET_REGIONS || built_ == SET_ADVERT)) keep = radioAt_;
  std::string focus;
  if (built_ == cur_) focus = focused();
  // Back from a page the keyboard opened: on the row that opened it.
  if (built_ >= 0 && built_ != cur_ && cur_ == parentOf(built_) && focusVisible(*this))
    focus = fmt("k:cat:%d", built_);
  // Known regions' scan runs while the page is open, as the LVGL page's does: opening
  // it and leaving it both stop one. Rebuilding it in place lets it run on.
  regionsPoll_.disconnect();
  gpsPoll_.disconnect();
  regionList_ = nullptr;
  scanBtn_ = nullptr;
  scanStatus_ = nullptr;
  if (built_ != cur_ && (built_ == SET_REGIONS || cur_ == SET_REGIONS)) wadaDeskRegionScanStop();
  if (cur_ != SET_APPPERMS) permsOpen_.clear();   // they open again from their summaries
  for (Gtk::Widget* w : page_.get_children()) {
    page_.remove(*w);
    delete w;
  }
  sw_ = nullptr;
  split_.picked(cur_ != SET_LANDING);
  markList();
  if (cur_ == SET_LANDING) {
    built_ = cur_;
    if (!focus.empty())
      if (Gtk::Widget* f = findNamed(*this, focus)) f->grab_focus();
    return;
  }
  {
    auto* hdr = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(4)));
    hdr->set_size_request(-1, S.sc(28));
    hdr->set_margin_start(S.z(6));
    hdr->set_margin_end(S.z(8));
    hdr->set_margin_top(S.z(2));
    hdr->set_margin_bottom(S.z(4));
    auto* back = iconButton(UI_ICON_CHEVRON_LEFT, tr("Back") + "  (Esc)", "flat");
    back->set_valign(Gtk::ALIGN_CENTER);
    back->set_size_request(S.z(34), S.z(34));
    back->signal_clicked().connect([this] { later([this] { open(parentOf(cur_)); }); });
    hdr->pack_start(*back, false, false);
    hdr->pack_start(*split_.listButton(), false, false);
    if (parentOf(cur_) == SET_LANDING) split_.narrowOnly(*back);   // its list is beside it
    auto* t = label(tr(kTitles[cur_]), "title");
    t->set_valign(Gtk::ALIGN_CENTER);
    t->set_ellipsize(Pango::ELLIPSIZE_END);
    hdr->pack_start(*t, true, true);
    page_.pack_start(*hdr, false, false);
  }
  sw_ = scroller();
  auto* body = Gtk::manage(new Clamp(S.z(778)));
  body->set_valign(Gtk::ALIGN_START);
  body->set_margin_start(S.z(6));
  body->set_margin_end(S.z(6));
  body->set_margin_top(S.z(2));
  body->set_margin_bottom(S.z(10));
  // The Device page shows the link: update() rebuilds it when it changes, and only then.
  linkSeen_ = linkKey();
  const ThemeState ts;
  switch (cur_) {
    case SET_DEVICE: device(*body); break;
    case SET_REPLIES: replies(*body); break;
    case SET_DISPLAY: display(*body); break;
    case SET_THEME: theme(*body, ts); break;
    case SET_SOUND: sound(*body); break;
    case SET_KEYBOARD: keyboard(*body); break;
    case SET_LANGUAGE: language(*body); break;
    case SET_CLOCK: clock(*body); break;
    case SET_PROFILE: profile(*body); break;
    case SET_AUTOADD: autoAdd(*body); break;
    case SET_RADIO: radio(*body); break;
    case SET_REGIONS: regions(*body); break;
    case SET_ADVERT: advert(*body); break;
    case SET_GPS: gps(*body); break;
    case SET_GENERAL: general(*body); break;
    case SET_BACKUPS: backups(*body); break;
    case SET_BACKUP_PICK: backupPick(*body); break;
    case SET_APPPERMS: appPerms(*body); break;
    case SET_MQTT: mqtt(*body); break;
#if defined(WADA_GTK_ZERO)
    case SET_WIFI: sysWifiPage(*body); break;
    case SET_BLUETOOTH: sysBtPage(*body); break;
#endif
    default: break;
  }
  sw_->add(*body);
  page_.pack_start(*sw_, true, true);
  page_.show_all();
  restoreScroll(*sw_, keep);
  if (!focus.empty() && focus.compare(0, 2, "k:") == 0)
    if (Gtk::Widget* f = findNamed(*this, focus)) f->grab_focus();
  built_ = cur_;
}

SettingsTab* s_tab = nullptr;
}  // namespace

Page* makeSettings() {
  s_tab = Gtk::manage(new SettingsTab());
  return s_tab;
}

void openSettings(int p) {
  if (s_tab) s_tab->open(p);
  if (win()) win()->showTab(TAB_SETTINGS);
}
}  // namespace wd
