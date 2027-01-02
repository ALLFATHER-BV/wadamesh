// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): the window and its screens. Each screen draws what
// DesktopBridge.h hands out, in the look desk.h shares, laid out as the LVGL
// screens of the large-screen layout are.
#pragma once

#include <algorithm>
#include <functional>

#include "desk.h"

namespace wd {

// The tabs, in the LVGL tab bar's order.
enum Tab { TAB_CHATS = 0, TAB_CONTACTS, TAB_HOME, TAB_MAP, TAB_SETTINGS, TAB_COUNT };

// The companion link as g_wada_link_hook last reported it (main_gtk.cpp).
struct LinkInfo {
  bool up = false;
  std::string node, via, key;   // when up: the node's name, "Wi-Fi" / "USB" / "Bluetooth" / "demo"
};
extern LinkInfo g_link;

// A screen. It makes its widgets from the theme as it stands, and makes them again
// when the theme or the text size changes: every size and colour comes from those.
class Page : public Gtk::Box {
public:
  Page() : Gtk::Box(Gtk::ORIENTATION_VERTICAL) {}
  virtual void build() = 0;
  // The app's data moved (the generations in `g` against what it last drew), or
  // `force`: show it again.
  virtual void update(const WadaDeskGens& g, bool force) { (void)g; (void)force; }
  virtual bool back() { return false; }   // Esc: true when it went back a level
  virtual bool key(GdkEventKey* e) { (void)e; return false; }   // before the focused widget: true if taken
  virtual void shown() {}                 // it came into view
  virtual void left() {}                  // another tab (or a conversation) took its place
  virtual void tick() {}                  // once a second: clocks, ages
  // A screen that runs on under the bars (the Map, as applyMapChrome lays it) paints
  // the window's background itself, over `area` of `frame` (all of it, or beside a
  // rail; cr has its origin at the area's corner): true when it did. Its chrome() is
  // then the bars' colours over it: 1 black (over light tiles), 2 off-white (over
  // dark ones); 0, the theme's own over the theme's background.
  virtual bool backdrop(const Cr& cr, Gtk::Widget& frame, const Gdk::Rectangle& area) {
    (void)cr;
    (void)frame;
    (void)area;
    return false;
  }
  virtual int chrome() const { return 0; }

protected:
  void clear();                           // drops every child, before a build
};

// A list beside what was picked from it, or, in a narrow window, one of them with the
// list sliding over the other (split.cpp). Every screen's list has the same width.
class Split : public Gtk::Overlay {
public:
  Split(Gtk::Widget& list, Gtk::Widget& detail);
  ~Split() override;
  static void available(int w);           // the width the screens have now (MainWindow)
  static bool narrow();                   // one at a time
  void setEmpty(const std::string& text); // beside the list while nothing is picked
  void picked(bool on);                   // something is, or nothing
  void lay();                             // again: the theme's sizes changed
  // Narrow: the button that slides the list in, for the picked one's header. Hidden
  // while there is room for both.
  Gtk::Button* listButton();
  void narrowOnly(Gtk::Widget& w);        // shows while there is no room for both
  bool closeList();                       // true: it was open

private:
  Gtk::Widget& list_;
  Gtk::Paned paned_{Gtk::ORIENTATION_HORIZONTAL};
  Gtk::Box listSlot_, detailSlot_, detailBox_, drawer_;
  Gtk::Label empty_;
  Gtk::EventBox scrim_;
  Gtk::Revealer slide_;
  sigc::signal<void, bool> turned_;
  bool picked_ = false, placing_ = false;
  void openList();
  bool listOpen() const;
  void dragged();
};

// Chats: the list, and the open conversation beside it or over it.
class ChatsBase : public Page {
public:
  virtual void convOpened(bool again) = 0;   // the thread wadaDeskActiveThread() names (again: it was open)
  virtual void convClosed() = 0;
};
ChatsBase* makeChats();
Page* makeContacts();
Page* makeHome();
Page* makeMap();
// Profile > Pick on the map (mapPickStart): the Map tab, its centre the point to save,
// under a crosshair with Cancel and Save position (map.cpp).
void mapPick();
Page* makeSettings();

// Settings' pages, for a screen that opens one (Home's clock opens Clock & time).
// Known regions and Send advert open from Radio & Mesh, and go back to it; Import
// settings (the backups to pick from) opens from Backups.
enum SettingsPage {
  SET_LANDING = 0, SET_DEVICE, SET_REPLIES, SET_DISPLAY, SET_THEME, SET_SOUND, SET_KEYBOARD,
  SET_LANGUAGE, SET_CLOCK, SET_PROFILE, SET_AUTOADD, SET_RADIO, SET_REGIONS, SET_ADVERT, SET_GPS,
  SET_GENERAL, SET_BACKUPS, SET_BACKUP_PICK, SET_APPPERMS, SET_MQTT, SET_WIFI, SET_BLUETOOTH,
  SET_PAGES
};
void openSettings(int page);   // shows the Settings tab at that page (settings.cpp)
// The battery's glyph, as the LVGL Home card picks it (window.cpp).
const char* batteryGlyph(const WadaDeskBattery& b);
void shareMine();              // the Share my contact dialog (chats.cpp); Profile's Share QR too

// A contact's Telemetry window: its logged readings charted, and Request (contactpages.cpp).
void telemetryWindow(int meshIdx);
// A repeater's or room server's admin app: login, status, settings, console (contactpages.cpp).
void adminWindow(int meshIdx);
void losWindow(int meshIdx);       // Sightline: the terrain between us

// A contact's sheet, as a menu under `at` (or, with an event, at the pointer). From the
// map it is the map's shorter sheet, as on the device; elsewhere it adds "Show on map"
// for a contact with a position (contacts.cpp).
void contactMenu(Gtk::Widget& at, const WadaDeskContact& c, bool fromMap, const GdkEvent* ev = nullptr);

// A thread's sheet (openThreadActionSheet), as a menu: a chat row's and the open chat's
// header's. A room's password prompt, whatever opened it (chats.cpp).
void threadMenu(Gtk::Widget& at, int idx, const GdkEvent* ev = nullptr);
void roomLogin(const WadaDeskLogin& l);
void traceRouteResult(const char* body);   // Info's Trace route came back (openTraceResultPopup)

// The open conversation.
class ConvPage : public Page {
public:
  virtual void opened() = 0;              // the thread wadaDeskActiveThread() names was entered
  virtual void focusComposer() = 0;
};
// `list`: the button that slides the chats in, for its header.
ConvPage* makeConv(std::function<Gtk::Button*()> list, std::function<void(Gtk::Widget&)> narrowOnly);

// ---- Settings' rows (settings.cpp), for the pages laid out as it is -------------------
// A column no wider than the LVGL page's, centred in a wide window.
class Clamp : public Gtk::Box {
public:
  explicit Clamp(int natW) : Gtk::Box(Gtk::ORIENTATION_VERTICAL), nat_(natW) {
    set_halign(Gtk::ALIGN_CENTER);
    set_hexpand(true);
  }

protected:
  void get_preferred_width_vfunc(int& min, int& nat) const override {
    Gtk::Box::get_preferred_width_vfunc(min, nat);
    nat = std::max(min, nat_);
  }

private:
  int nat_;
};
Gtk::Label* sectionName(Gtk::Box& col, const std::string& shown);   // as shown (not translated)
Gtk::Label* sectionLabel(Gtk::Box& col, const char* title);
// A card of rows under a section title (null: none); the rows go in the box it returns.
Gtk::Box* cardBox(Gtk::Box& col, const char* title, int pad = -1);
Gtk::Box* rowText(const char* title, const char* help);
Gtk::Switch* switchRow(Gtk::Box& card, const char* title, const char* help, bool value, bool enabled,
                       std::function<void(bool)> fn, const char* key);
void stepperRow(Gtk::Box& card, const char* title, const char* help, const char* minus, const char* plus,
                std::function<std::string(int)> step);
Gtk::Button* actionRow(Gtk::Box& card, const char* glyph, const std::string& name, const std::string& value,
                       bool chevron = true);
Gtk::Entry* numFieldRow(Gtk::Box& card, const char* title, const char* help, int max);
// A full-width button (setButton): cls "primary" or "dangerbtn".
Gtk::Button* wideButton(Gtk::Box& card, const char* glyph, const std::string& name, const char* cls);
void note(Gtk::Box& card, const std::string& text);   // a line of help, wrapped

#if defined(WADA_GTK_ZERO)
// Settings > Wi-Fi and Bluetooth on the Cardputer Zero (sysnet.cpp): NetworkManager and
// BlueZ, through nmcli and bluetoothctl. Available when the tool is installed.
bool sysWifiAvailable();
bool sysBtAvailable();
std::string sysWifiBrief();   // the landing rows' values
std::string sysBtBrief();
void sysWifiPage(Gtk::Box& col);
void sysBtPage(Gtk::Box& col);
#endif

// ---- Home's app drawer (home.cpp) and the apps it opens (apps.cpp, luacanvas.cpp) ----
// The Home tab tapped again while on Home: the widgets and the drawer change places
// (an app open over the drawer closes back to it).
void homeToggleDrawer();
// The app open over the drawer has finished: back to the drawer.
void homeCloseTool();
// The Home tab held (openAppGridSheet): its Home button opens choice, as Home shows it.
void homeOpensDrawer(bool drawer);
// The Settings tab held (openControlCenter): the quick toggles (control.cpp).
void controlCentre();
// A sub-page's header, as Settings' pages have it: the back chevron and the title.
Gtk::Box* toolHeader(const std::string& title, std::function<void()> back, Gtk::Box** right = nullptr);
Page* makeSignalApp();
Page* makeDiscoverApp();
Page* makeStoreApp();
#if defined(WADA_GTK_ZERO)
Page* makeRemoteApp();   // the phone app link (zero_phone.h)
#endif
Page* makeLuaApp(int act, const std::string& name);   // a Lua app or Web; null when it would not start

Gtk::Widget* findNamed(Gtk::Widget& w, const std::string& name);   // by set_name(), in or under w
bool focusVisible(Gtk::Widget& w);                                // the keyboard is in use
// A list that is rebuilt keeps its place: call before taking the rows down; the
// value comes back once the new rows have their size.
void keepScroll(Gtk::ScrolledWindow& sw);
// A vertical scroller as every list has it: no sideways scrolling, overlay bars.
Gtk::ScrolledWindow* scroller();
// A screen's header row (the "Chats" title and its chips), as chatsBuildHeader lays it out.
Gtk::Box* headerRow(const std::string& title, Gtk::Box** right);

class MainWindow : public Gtk::ApplicationWindow {
public:
  MainWindow();
  ~MainWindow() override;

  void showTab(int tab);
  int tab() const { return tab_; }
  void openThread(int idx);               // enters it and shows it
  void showConv();                        // shows the thread already entered, on the Chats tab
  void closeConv();                       // back to the screen it was opened from
  bool convOpen() const { return conv_open_; }
  void toast(const std::string& text, bool alert = false, unsigned ms = 2200);
  void poke();                            // something changed here: look at the generations now
  void barsChanged();                     // the status and tab bars have something new
  int chrome() const;                     // the bars' colours: the visible screen's Page::chrome()
  int navPos() const;                     // where the tab bar sits: WADA_DESK_NAV_*
  void openThreadFromNotification(int idx);
  // A dropdown's open list, in the window as lv_dropdown's is on the screen: under `at`
  // and as wide, or over it when there is more room there. pick(i) runs once it closes.
  void dropList(Gtk::Widget& at, const std::vector<std::string>& opts, int cur, bool onPanel, bool big,
                const sigc::slot<void, int>& pick);
  // The app restarts in a moment (an imported backup): the window stays as it is, its
  // toast still showing, but takes no more input, as the device's screen sits until it
  // reboots.
  void restarting();

private:
  struct Impl;
  Impl* m_;
  int tab_ = TAB_HOME;
  bool conv_open_ = false;                // only while on the Chats tab
  int conv_idx_ = -1;                     // its thread
  int conv_from_ = 0;                     // the tab it was opened from (TAB_CHATS)
  // The conversation that was open beside the list when another tab was shown: it opens
  // again on coming back. Closed meanwhile, so that what arrives counts as unread.
  int resume_ = -1;
  std::string resume_name_;
  void switchTab(int tab);
  void endConv();
  bool restarting_ = false;

  bool on_key_press_event(GdkEventKey* e) override;
  void on_size_allocate(Gtk::Allocation& a) override;
  friend struct Impl;
};
MainWindow* win();

}  // namespace wd
