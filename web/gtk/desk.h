// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): what every screen shares. The theme as the app has it
// (DesktopBridge.h), the sizes UITask.cpp's LVGL screens use, the fonts and the
// drawing helpers, so the GTK screens look the way the LVGL ones do.
#pragma once

#include <gtkmm.h>

#include <functional>
#include <string>
#include <vector>

#include "DesktopBridge.h"

namespace wd {

using Cr = Cairo::RefPtr<Cairo::Context>;
using Layout = Glib::RefPtr<Pango::Layout>;
using Font = Pango::FontDescription;

// ---- The theme and the sizes ----------------------------------------------------
extern WadaDeskTheme T;   // as it stands (refresh() reads it again)

// UITask.cpp sizes everything for an 800x480 screen: SC() grows a size with Display >
// Text size, and each font comes in three sizes. The window adds a zoom on top of
// that (WADA_GTK_ZOOM, else from the screen: a TV across the room gets bigger type).
struct Sizes {
  int fscale = 100;           // 100, 140, 170: Normal, Large, Huge
  double zoom = 1.0;
  int sc(int px) const;       // grows with the text size and the zoom
  int z(int px) const;        // with the zoom only
  int f12() const;            // the fonts, in pixels: 12 / 16 / 20
  int f14() const;            // 14 / 20 / 24
  int f16() const;            // 16 / 24 / 28
  int icon() const;           // the icon font: 16, 20 at Huge
};
extern Sizes S;

void initZoom(GdkScreen* screen);   // once, before the first refresh()
// Reads the theme and the text size again and reloads the CSS (the theme generation moved).
void refresh();

// ---- Fonts --------------------------------------------------------------------
enum Weight { MED = 500, SEMI = 600, BOLD = 700 };
Font font(int px, int weight = MED);
Font iconFont(int px);
inline Font f12(int w = MED) { return font(S.f12(), w); }
inline Font f14(int w = MED) { return font(S.f14(), w); }
inline Font f16(int w = MED) { return font(S.f16(), w); }

// ---- Colours ------------------------------------------------------------------
void color(const Cr& cr, uint32_t rgb, double alpha = 1.0);
std::string hex(uint32_t rgb);                 // "#rrggbb"
std::string rgba(uint32_t rgb, double alpha);  // "rgba(r,g,b,a)"
inline uint32_t mix(uint32_t a, uint32_t b, int t) { return wadaDeskMix(a, b, (uint8_t)t); }
// A section's colour (HUE_* of WadaDeskTheme::hue) as the LVGL screens pick it.
enum { HUE_MSG = 0, HUE_PEOPLE, HUE_PLACE, HUE_RADIO, HUE_SYS, HUE_DEVICE };

// ---- Text ---------------------------------------------------------------------
std::string utf8(const char* s);               // valid UTF-8 (what came over the air may not be)
std::string esc(const std::string& s);         // for Pango markup
std::string upper(const std::string& s);
std::string tr(const char* en);                // TR(), as a string
// A layout: one line cut with an ellipsis at `width` (lines 1), wrapped to at most
// `lines` lines, or (lines 0) wrapped to any height. width < 0: one line, uncut.
Layout layout(Gtk::Widget& w, const std::string& text, const Font& fd, int width = -1, int lines = 1,
              bool markup = false);
int lineH(Gtk::Widget& w, const Font& fd);
int ascent(Gtk::Widget& w, const Font& fd);
int textW(Gtk::Widget& w, const std::string& text, const Font& fd);
int layoutW(const Layout& l);
int layoutH(const Layout& l);
void draw(const Cr& cr, const Layout& l, double x, double y, uint32_t rgb, double alpha = 1.0);
// An icon glyph (ui_icons.h), centred on cx, cy.
void icon(const Cr& cr, Gtk::Widget& w, const char* glyph, double cx, double cy, int px, uint32_t rgb,
          double alpha = 1.0);

// ---- Shapes -------------------------------------------------------------------
void rrect(const Cr& cr, double x, double y, double w, double h, double r);
// A card as styleCard and styleGlass draw it: the panel with an edge (2 px in high
// contrast), or glass over the background when Settings > Theme > Glass tiles is on.
void card(const Cr& cr, double x, double y, double w, double h, double r, bool pressed = false);
// A section-coloured tile (Settings' and Home's icon tiles): the hue over the ground.
void tile(const Cr& cr, double x, double y, double size, double r, uint32_t hue);
// A conversation's or a contact's icon (UITask.cpp's glyphDrawCb and initials).
void avatar(const Cr& cr, Gtk::Widget& w, const WadaDeskAvatar& a, double x, double y, double size);
// A count pill ending at `right`, centred on cy; its width.
double pill(const Cr& cr, Gtk::Widget& w, const std::string& text, double right, double cy, uint32_t bg,
            uint32_t fg);

// ---- Widgets ------------------------------------------------------------------
// A widget drawn with Cairo that is as tall as its width needs (a chat row, a
// bubble, a card). It lights up under the pointer; standalone it is a button too
// (on_click), and a right click asks for its menu (on_menu).
class Painted : public Gtk::DrawingArea {
public:
  Painted();
  ~Painted() override;
  std::function<void()> on_click;
  // The right click, and a hold (touch or mouse) as LVGL's long press is one.
  std::function<void(GdkEventButton*)> on_menu;
  void setClickable(bool on);
  bool hovered() const { return hover_; }
  bool pressed() const { return press_; }
  // The press now down went to a scroll (dragScroll): no click, no hold, unlit.
  void cancelPress();

protected:
  virtual int heightFor(int width) { (void)width; return 0; }
  virtual int widthWanted() { return 0; }
  virtual void paint(const Cr& cr, int w, int h) = 0;

  bool on_draw(const Cr& cr) override;
  Gtk::SizeRequestMode get_request_mode_vfunc() const override;
  void get_preferred_width_vfunc(int& min, int& nat) const override;
  void get_preferred_height_for_width_vfunc(int width, int& min, int& nat) const override;
  void get_preferred_height_vfunc(int& min, int& nat) const override;
  void get_preferred_width_for_height_vfunc(int height, int& min, int& nat) const override;
  bool on_enter_notify_event(GdkEventCrossing* e) override;
  bool on_leave_notify_event(GdkEventCrossing* e) override;
  bool on_button_press_event(GdkEventButton* e) override;
  bool on_button_release_event(GdkEventButton* e) override;
  bool on_key_press_event(GdkEventKey* e) override;
  bool on_motion_notify_event(GdkEventMotion* e) override;

private:
  void holdCancel();
  bool hover_ = false, press_ = false, clickable_ = false, held_ = false;
  sigc::connection hold_;
  GdkEvent* holdEv_ = nullptr;   // the press a hold began with: how far it may wobble
};

// LVGL's long press time (LV_INDEV_DEF_LONG_PRESS_TIME).
constexpr int kHoldMs = 400;

// The content of `sw` follows a drag of the primary button and flings on, as LVGL's
// scroll does: the Pi's labwc hands a touch screen over as a mouse (mouseEmulation),
// whose drag GTK would not scroll by. A drag that scrolled is no click on what it
// began on. onDrag runs as a drag starts to scroll. Again on the same `sw`, it only
// sets onDrag.
void dragScroll(Gtk::ScrolledWindow& sw, std::function<void()> onDrag = nullptr);
// Every scrolled window from now on, the app's and GTK's own: no bars over the
// content (the wheel still scrolls it), and dragScroll, but over a text view, whose
// drag selects.
void nativeScrolling();

Gtk::Label* label(const std::string& text, const char* cls = nullptr, bool wrap = false);
Gtk::Label* iconLabel(const char* glyph, const char* cls = nullptr);
Gtk::Button* iconButton(const char* glyph, const std::string& tip, const char* cls = "flat");
// A rounded chip: an icon and/or a text ("▾ All").
Gtk::Button* chip(const char* glyph, const std::string& text, const std::string& tip);
void setChipText(Gtk::Button* chip, const char* glyph, const std::string& text);
void addClass(Gtk::Widget& w, const char* cls);
void setClass(Gtk::Widget& w, const char* cls, bool on);
// Lays `child` over ov's main child, the pointer going through it to what's under it.
void addPassThrough(Gtk::Overlay& ov, Gtk::Widget& child);

struct MenuItem {
  std::string text;
  std::function<void()> fn;      // run after the menu has closed
  int radio = -1;                // 0/1: a radio item, off/on; -1: a plain item
  bool check = false, checked = false;
  bool separator = false, sensitive = true;
  bool markup = false;           // text is Pango markup (an icon in a lucide span)
  std::vector<MenuItem> sub;     // a submenu, opened from this item
  const char* glyph = nullptr;   // its icon where the items are a page's rows (menus show none)
};
// A menu under `at` (or, with an event, at the pointer).
void popupMenu(Gtk::Widget& at, const std::vector<MenuItem>& items, const GdkEvent* ev = nullptr);
// A question with a Cancel and a `yes` button; fn runs on yes. Enter says Cancel, as the
// device's confirm starts on its X, unless `focusYes` (showConfirm's focus_confirm).
void confirm(Gtk::Window& parent, const std::string& text, const std::string& yes, bool destructive,
             std::function<void()> fn, bool focusYes = false);
// After the handler running now (a callback that may rebuild what called it).
void later(std::function<void()> fn);
// A key event's modifiers are the shortcut key alone: Ctrl, or on a Mac Command.
bool cmdKey(guint state);

// Chevrons, and Settings > Backups' save, download and upload (lucide), which ui_icons.h
// does not name.
#define WD_ICON_CHEVRON_DOWN "\xEE\x81\xAD"
#define WD_ICON_CHEVRON_UP   "\xEE\x81\xB0"
#define WD_ICON_SAVE         "\xEE\x85\x8D"
#define WD_ICON_DOWNLOAD     "\xEE\x82\xB2"
#define WD_ICON_UPLOAD       "\xEE\x86\x9E"

}  // namespace wd
