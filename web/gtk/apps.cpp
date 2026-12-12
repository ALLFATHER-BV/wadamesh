// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): the tools Home's app drawer opens over itself, drawn from what
// DesktopBridge.h hands out, as the LVGL pages show it: Signal & traffic
// (openSignalInfoPopup), Discover (openDiscoverPage) and the Lua Store
// (openLuaStorePage). Each is laid out as Settings' pages are: a header with the back
// chevron, then cards of rows in a column.
#include "pages.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>

#include "i18n.h"
#include "ui_icons.h"
#if defined(WADA_GTK_ZERO)
#include "zero_phone.h"
#endif

namespace wd {

Gtk::Box* toolHeader(const std::string& title, std::function<void()> back, Gtk::Box** right) {
  auto* hdr = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(4)));
  hdr->set_size_request(-1, S.sc(28));
  hdr->set_margin_start(S.z(6));
  hdr->set_margin_end(S.z(8));
  hdr->set_margin_top(S.z(2));
  hdr->set_margin_bottom(S.z(4));
  auto* b = iconButton(UI_ICON_CHEVRON_LEFT, tr("Back") + "  (Esc)", "flat");
  b->set_valign(Gtk::ALIGN_CENTER);
  b->set_size_request(S.z(34), S.z(34));
  b->signal_clicked().connect([back] { later(back); });
  hdr->pack_start(*b, false, false);
  auto* t = label(title, "title");
  t->set_valign(Gtk::ALIGN_CENTER);
  t->set_ellipsize(Pango::ELLIPSIZE_END);
  hdr->pack_start(*t, true, true);
  auto* r = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(6)));
  r->set_valign(Gtk::ALIGN_CENTER);
  hdr->pack_end(*r, false, false);
  if (right) *right = r;
  return hdr;
}

namespace {

// The column every tool's rows go in, in a scroller (as Settings' pages have it).
Gtk::Box* toolBody(Gtk::Box& page, Gtk::ScrolledWindow** swOut = nullptr) {
  auto* sw = scroller();
  auto* body = Gtk::manage(new Clamp(S.z(778)));
  body->set_valign(Gtk::ALIGN_START);
  body->set_margin_start(S.z(6));
  body->set_margin_end(S.z(6));
  body->set_margin_top(S.z(2));
  body->set_margin_bottom(S.z(10));
  sw->add(*body);
  page.pack_start(*sw, true, true);
  if (swOut) *swOut = sw;
  return body;
}

// A label the LVGL page writes as "SYMBOL  text": the text alone, translated.
std::string withoutSymbol(const char* key) {
  std::string s = tr(key);
  if (s.size() >= 3 && (unsigned char)s[0] == 0xEF) {
    s.erase(0, 3);
    s.erase(0, s.find_first_not_of(' '));
  }
  return s;
}

// ---- Signal & traffic ---------------------------------------------------------------
class SignalApp : public Page {
public:
  void build() override {
    clear();
    pack_start(*toolHeader(tr("Signal & traffic"), [] { homeCloseTool(); }), false, false);
    Gtk::Box* col = toolBody(*this);
    WadaDeskSignal s;
    wadaDeskSignal(s);

    auto* rd = cardBox(*col, nullptr);
    head_ = label("", "f14 semi");
    head_->set_xalign(0);
    rd->pack_start(*head_, false, false);
    auto* cells = Gtk::manage(new Gtk::Grid());
    cells->set_column_spacing(S.sc(24));
    cells->set_row_spacing(S.sc(2));
    snr_ = label("");
    rssi_ = label("");
    bars_ = label("");
    ago_ = label("", "sub");
    for (Gtk::Label* l : {snr_, rssi_, bars_, ago_}) l->set_xalign(0);
    cells->attach(*snr_, 0, 0, 1, 1);
    cells->attach(*rssi_, 1, 0, 1, 1);
    cells->attach(*bars_, 0, 1, 1, 1);
    cells->attach(*ago_, 1, 1, 1, 1);
    rd->pack_start(*cells, false, false);

    auto* pr = cardBox(*col, "Signal probe");
    switchRow(*pr, "Auto-discover",
              "While the screen is on, asks nearby repeaters for a signal reading when none has been heard for a "
              "while. Neighbours only; nothing is repeated.",
              s.probe, true, [](bool on) { wadaDeskSignalSetProbe(on); }, nullptr);
    if (s.has_gps)
      switchRow(*pr, "Only when moving (GPS)",
                "With a GPS fix, asks again only after you move about 250 m, or once an hour.", s.moving, true,
                [](bool on) { wadaDeskSetSetting(WADA_DESK_SET_SIG_MOVING, on ? 1 : 0); }, nullptr);
    Gtk::Entry* poll = numFieldRow(*pr, "Poll every", "Minutes, 1 to 1440.", 4);
    poll->set_text(std::to_string(s.poll_mins));
    auto savePoll = [poll] { poll->set_text(std::to_string(wadaDeskSaveSigPollMins(poll->get_text().c_str()))); };
    poll->signal_activate().connect(savePoll);
    poll->signal_focus_out_event().connect([savePoll](GdkEventFocus*) {
      savePoll();
      return false;
    });
    actionRow(*pr, UI_ICON_REFRESH_CW, withoutSymbol("\xEF\x80\xA1  Probe now"), "", false)
        ->signal_clicked()
        .connect([] { wadaDeskSignalProbeNow(); });

    auto* tc = cardBox(*col, nullptr);
    traffic_ = label("", nullptr, true);
    traffic_->set_xalign(0);
    tc->pack_start(*traffic_, false, false);
    show_all();
    refresh();
  }
  void update(const WadaDeskGens&, bool) override { refresh(); }
  void tick() override { refresh(); }

private:
  Gtk::Label *head_ = nullptr, *snr_ = nullptr, *rssi_ = nullptr, *bars_ = nullptr, *ago_ = nullptr,
             *traffic_ = nullptr;

  void refresh() {
    if (!head_) return;
    WadaDeskSignal s;
    wadaDeskSignal(s);
    head_->set_text(utf8(s.head));
    setClass(*head_, "warn", s.heard && s.stale);
    snr_->set_text(utf8(s.snr));
    rssi_->set_text(utf8(s.rssi));
    bars_->set_text(utf8(s.bars));
    ago_->set_text(utf8(s.ago));
    for (Gtk::Label* l : {snr_, rssi_, bars_}) l->set_visible(s.heard);
    traffic_->set_text(utf8(s.traffic));
  }
};

// ---- Discover -----------------------------------------------------------------------
// One node that answered: its name in its type's colour, the type's letter, our reading
// of it, "direct", the distance and how long ago (discoverBuildFeed's line).
class DiscRow : public Painted {
public:
  explicit DiscRow(const WadaDeskDiscoverRow& r) : r_(r) {
    setClickable(true);
    set_tooltip_text(r.known ? tr("Contact") : tr("Add to contacts"));
  }
  const WadaDeskDiscoverRow& row() const { return r_; }

protected:
  int heightFor(int) override { return lineH(*this, f12()) + S.sc(8); }
  void paint(const Cr& cr, int w, int h) override {
    if (pressed() || hovered()) {
      rrect(cr, 0, 0, w, h, S.sc(6));
      color(cr, pressed() ? T.control : T.text, pressed() ? 1.0 : 0.05);
      cr->fill();
    }
    const Font f = f12();
    const double y = (h - lineH(*this, f)) / 2.0;
    double x = S.sc(6);
    const int right = w - S.sc(6);
    Layout ago = layout(*this, std::string("\xC2\xB7 ") + r_.ago, f);
    const int agoW = layoutW(ago);
    wd::draw(cr, ago, right - agoW, y, T.sub);
    const int room = right - agoW - S.sc(8);
    auto put = [&](const std::string& t, uint32_t col, int gap) {
      if (t.empty() || x >= room) return;
      Layout l = layout(*this, t, f, std::max(1, (int)(room - x)));
      wd::draw(cr, l, x, y, col);
      x += layoutW(l) + gap;
    };
    const int nameW = std::min(textW(*this, utf8(r_.name), f12(SEMI)), std::max(S.sc(60), room / 3));
    Layout nl = layout(*this, utf8(r_.name), f12(SEMI), std::max(1, nameW));
    wd::draw(cr, nl, x, y, r_.name_fg);
    x += layoutW(nl) + S.sc(10);
    put(r_.type_short, T.sub, S.sc(10));
    put(r_.signal, T.text, S.sc(10));
    if (r_.direct) put(tr("direct"), r_.direct_fg, S.sc(10));
    put(r_.dist, T.sub, S.sc(10));
  }

private:
  WadaDeskDiscoverRow r_;
};

class DiscoverApp : public Page {
public:
  DiscoverApp() {
    wadaDeskDiscoverOpen();
    // The page's timer: it sweeps while the page is open, wherever the window is.
    timer_ = Glib::signal_timeout().connect(
        [this] {
          wadaDeskDiscoverTick();
          refresh(false);
          return true;
        },
        1000);
  }
  ~DiscoverApp() override {
    timer_.disconnect();
    wadaDeskDiscoverClose();
  }

  void build() override {
    clear();
    Gtk::Box* right = nullptr;
    pack_start(*toolHeader(tr("Discover"), [] { homeCloseTool(); }, &right), false, false);
    scan_ = Gtk::manage(new Gtk::Button());
    addClass(*scan_, "accent");
    scan_->signal_clicked().connect([this] {
      wadaDeskDiscoverToggle();
      wadaDeskDiscoverTick();
      refresh(true);
    });
    auto* map = chip(UI_ICON_MAP, tr("Map"), tr("Map"));
    map->signal_clicked().connect([] {
      if (MainWindow* w = win()) w->showTab(TAB_MAP);
    });
    right->pack_start(*map, false, false);
    right->pack_start(*scan_, false, false);
    Gtk::Box* col = toolBody(*this, &sw_);
    status_ = label("", "sub");
    status_->set_xalign(0);
    status_->set_margin_start(S.z(6));
    status_->set_margin_bottom(S.z(6));
    col->pack_start(*status_, false, false);
    list_ = cardBox(*col, nullptr, S.z(6));
    list_->set_spacing(0);
    footer_ = label("", "ter", true);
    footer_->set_xalign(0);
    footer_->set_margin_start(S.z(6));
    col->pack_start(*footer_, false, false);
    show_all();
    shown_.clear();
    refresh(true);
  }
  void update(const WadaDeskGens&, bool force) override { refresh(force); }

private:
  sigc::connection timer_;
  Gtk::Button* scan_ = nullptr;
  Gtk::ScrolledWindow* sw_ = nullptr;
  Gtk::Label *status_ = nullptr, *footer_ = nullptr;
  Gtk::Box* list_ = nullptr;
  std::string shown_;   // what the rows show, to rebuild them only when it moved

  void refresh(bool force) {
    if (!list_) return;
    WadaDeskDiscover st;
    std::vector<WadaDeskDiscoverRow> rows(40);
    rows.resize(std::max(0, wadaDeskDiscoverRows(st, rows.data(), (int)rows.size())));
    scan_->set_label(st.scanning ? tr("Stop") : tr("Scan"));
    status_->set_text(utf8(st.status));
    footer_->set_text(utf8(st.footer));
    std::string key;
    for (const auto& r : rows)
      key.append((const char*)&r, sizeof r);
    if (rows.empty()) key = st.empty;
    if (!force && key == shown_) return;
    shown_ = key;
    keepScroll(*sw_);
    for (Gtk::Widget* c : list_->get_children()) {
      list_->remove(*c);
      delete c;
    }
    if (rows.empty()) {
      auto* e = label(utf8(st.empty), "sub", true);
      e->set_xalign(0);
      e->set_margin_start(S.sc(6));
      list_->pack_start(*e, false, false);
    }
    for (const auto& r : rows) {
      auto* d = Gtk::manage(new DiscRow(r));
      d->on_click = [d] { tap(*d); };
      list_->pack_start(*d, false, false);
    }
    list_->show_all();
  }

  // discoverFeedTapCb: a stranger joins Contacts; a contact's sheet opens.
  static void tap(DiscRow& d) {
    const WadaDeskDiscoverRow r = d.row();
    if (r.known) {
      std::vector<WadaDeskContact> c(wadaDeskContactCount() + 1);
      const int n = wadaDeskContacts(WADA_DESK_CT_ALL, WADA_DESK_SORT_AZ, false, "", c.data(), (int)c.size(), nullptr);
      for (int i = 0; i < n; ++i)
        if (memcmp(c[i].key6, r.key, 6) == 0) {
          contactMenu(d, c[i], false);
          return;
        }
    }
    wadaDeskDiscoverAdd(r);
    if (MainWindow* w = win()) w->poke();
  }
};

// ---- The Lua Store ------------------------------------------------------------------
class StoreRow : public Gtk::Box {
public:
  explicit StoreRow(const WadaDeskStoreRow& r) : Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(10)) {
    auto* text = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, 2));
    auto* t = label(utf8(r.title), "f14", true);
    t->set_xalign(0);
    text->pack_start(*t, false, false);
    if (r.text[0]) {
      auto* d = label(utf8(r.text), r.action == WADA_DESK_STORE_NA ? "danger" : "sub", true);
      d->set_xalign(0);
      text->pack_start(*d, false, false);
    }
    pack_start(*text, true, true);
    if (r.action == WADA_DESK_STORE_NONE) return;
    const char* name = r.busy ? "\xE2\x80\xA6"
                       : r.action == WADA_DESK_STORE_NA     ? "N/A"
                       : r.action == WADA_DESK_STORE_GET    ? "Get"
                       : r.action == WADA_DESK_STORE_UPDATE ? "Update"
                       : r.action == WADA_DESK_STORE_REMOVE ? "Remove"
                                                            : "Clear";
    button_ = Gtk::manage(new Gtk::Button(r.busy ? std::string(name) : tr(name)));
    button_->set_valign(Gtk::ALIGN_CENTER);
    button_->set_size_request(S.sc(72), S.sc(32));
    addClass(*button_, r.action == WADA_DESK_STORE_GET      ? "accent"
                       : r.action == WADA_DESK_STORE_UPDATE ? "info"
                       : r.action == WADA_DESK_STORE_REMOVE ? "dangerfill"
                                                            : "f12");
    button_->set_sensitive(r.action != WADA_DESK_STORE_NA && !r.busy);
    const uint8_t act = r.action;
    const int arg = r.arg;
    button_->signal_clicked().connect([act, arg] {
      later([act, arg] {
        wadaDeskStoreAct(act, arg);
        if (MainWindow* w = win()) w->poke();
      });
    });
    pack_end(*button_, false, false);
  }

private:
  Gtk::Button* button_ = nullptr;
};

class StoreApp : public Page {
public:
  StoreApp() {
    wadaDeskStoreOpen();
    // luaStorePollCb's 250 ms timer, while the page is open.
    timer_ = Glib::signal_timeout().connect(
        [this] {
          const uint32_t h = wadaDeskStorePoll();
          if (h != seen_) {
            seen_ = h;
            fill();
          }
          return true;
        },
        250);
  }
  ~StoreApp() override {
    timer_.disconnect();
    wadaDeskStoreClose();
  }

  void build() override {
    clear();
    Gtk::Box* right = nullptr;
    pack_start(*toolHeader(tr("Store"), [] { homeCloseTool(); }, &right), false, false);
    auto* refresh = iconButton(UI_ICON_REFRESH_CW, tr("Refresh"), "flat");
    refresh->signal_clicked().connect([this] {
      wadaDeskStoreRefresh();
      fill();
    });
    if (wadaDeskStoreSearchable()) {
      char s[48] = "";
      wadaDeskStoreSortLabel(s, sizeof s);
      sort_ = chip(nullptr, utf8(s), tr("Sort"));
      sort_->signal_clicked().connect([this] {
        wadaDeskStoreNextSort();
        char t[48] = "";
        wadaDeskStoreSortLabel(t, sizeof t);
        setChipText(sort_, nullptr, utf8(t));
        fill();
      });
      right->pack_start(*sort_, false, false);
    }
    right->pack_start(*refresh, false, false);

    // The Apps and Built-in tabs.
    auto* tabs = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(6)));
    tabs->set_margin_start(S.z(12));
    tabs->set_margin_end(S.z(12));
    tabs->set_margin_bottom(S.z(6));
    for (int i = 0; i < 2; ++i) {
      auto* b = Gtk::manage(new Gtk::ToggleButton(tr(i ? "Built-in" : "Apps")));
      b->set_active(tab_ == i);
      b->signal_clicked().connect([this, i, b] {
        if (!b->get_active()) {
          if (tab_ == i) b->set_active(true);
          return;
        }
        if (tab_ == i) return;
        tab_ = i;
        later([this] { build(); });
      });
      tabs->pack_start(*b, false, false);
    }
    if (tab_ == 0 && wadaDeskStoreSearchable()) {
      search_ = Gtk::manage(new Gtk::SearchEntry());
      search_->set_placeholder_text(tr("Search apps"));
      search_->set_text(query_);
      search_->signal_search_changed().connect([this] {
        query_ = search_->get_text();
        if (wadaDeskStoreQuery(query_.c_str())) fill();
      });
      tabs->pack_end(*search_, true, true);
    } else {
      search_ = nullptr;
    }
    pack_start(*tabs, false, false);
    col_ = toolBody(*this, &sw_);
    show_all();
    fill();
  }

private:
  sigc::connection timer_;
  uint32_t seen_ = 0;
  int tab_ = 0;
  std::string query_;
  Gtk::Button* sort_ = nullptr;
  Gtk::SearchEntry* search_ = nullptr;
  Gtk::ScrolledWindow* sw_ = nullptr;
  Gtk::Box* col_ = nullptr;

  void fill() {
    if (!col_) return;
    keepScroll(*sw_);
    for (Gtk::Widget* c : col_->get_children()) {
      col_->remove(*c);
      delete c;
    }
    if (tab_ == 1) builtins();
    else           apps();
    col_->show_all();
  }

  void apps() {
    std::vector<WadaDeskStoreRow> rows(WADA_DESK_MAX_APPS * 2);
    rows.resize(std::max(0, wadaDeskStoreRows(rows.data(), (int)rows.size())));
    Gtk::Box* card = nullptr;
    for (const WadaDeskStoreRow& r : rows) {
      switch (r.kind) {
        case WADA_DESK_STORE_SECTION:
          sectionName(*col_, utf8(r.title));
          card = nullptr;
          break;
        case WADA_DESK_STORE_NOTE: {
          auto* c = cardBox(*col_, nullptr);
          auto* t = label(utf8(r.title), r.warn ? "f14 semi warn" : "f14 semi", true);
          t->set_xalign(0);
          c->pack_start(*t, false, false);
          auto* d = label(utf8(r.text), "sub", true);
          d->set_xalign(0);
          c->pack_start(*d, false, false);
          card = nullptr;
          break;
        }
        case WADA_DESK_STORE_NOMATCH: {
          auto* c = cardBox(*col_, nullptr);
          c->pack_start(*Gtk::manage(new StoreRow(r)), false, false);
          card = nullptr;
          break;
        }
        default:
          if (!card) card = cardBox(*col_, nullptr);
          card->pack_start(*Gtk::manage(new StoreRow(r)), false, false);
          break;
      }
    }
  }

  void builtins() {
    WadaDeskStoreBuiltin b[16];
    const int n = wadaDeskStoreBuiltins(b, 16);
    auto* card = cardBox(*col_, "Show in the app drawer");
    for (int i = 0; i < n; ++i) {
      const uint32_t bit = b[i].bit;
      // The names are the apps' own, untranslated as the LVGL list has them.
      auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(10)));
      auto* l = label(utf8(b[i].name), "f14");
      l->set_xalign(0);
      row->pack_start(*l, true, true);
      auto* sw = Gtk::manage(new Gtk::Switch());
      sw->set_active(b[i].shown);
      sw->set_valign(Gtk::ALIGN_CENTER);
      sw->property_active().signal_changed().connect([sw, bit] {
        wadaDeskStoreSetShown(bit, sw->get_active());
        if (MainWindow* w = win()) w->poke();
      });
      row->pack_end(*sw, false, false);
      card->pack_start(*row, false, false);
    }
  }
};

#if defined(WADA_GTK_ZERO)
// ---- Remote: the phone app link (#984), as openRemotePage has it on wadamesh-zero -------
class RemoteApp : public Page {
public:
  void build() override {
    clear();
    sw_ = nullptr;
    port_ = nullptr;
    note_ = nullptr;
    pack_start(*toolHeader(tr("Remote"), [] { homeCloseTool(); }), false, false);
    Gtk::Box* col = toolBody(*this);
    auto* card = cardBox(*col, "Phone app");
    if (!wadaZeroPhoneLinkAvailable()) {
      note(*card, tr("Not available: WADAMESH isn't using the companion radio service (wadamesh-radio)."));
      show_all();
      return;
    }
    sw_ = switchRow(*card, "Phone app link", nullptr, wadaZeroPhoneLinkOn(), true, [this](bool on) {
      if (syncing_) return;
      std::string err;
      if (!wadaZeroPhoneLinkSet(on, err))
        if (MainWindow* w = win()) w->toast(err, true);
      refresh();
    }, nullptr);
    port_ = numFieldRow(*card, "TCP port", "1024 to 65535. Change it while the link is off.", 5);
    auto save = [this] {
      const std::string t = port_->get_text();
      if (!t.empty()) {
        std::string err;
        if (MainWindow* w = win())
          w->toast(wadaZeroPhoneLinkSetPort(atoi(t.c_str()), err) ? tr("Port saved") : err, !err.empty());
      }
      refresh();
    };
    port_->signal_activate().connect(save);
    port_->signal_focus_out_event().connect([save](GdkEventFocus*) {
      save();
      return false;
    });
    note_ = label("", "sub", true);
    note_->set_xalign(0);
    card->pack_start(*note_, false, false);
    note(*card, tr("There's no pairing code over Wi-Fi: anyone on this network can connect while it's on."));
    show_all();
    refresh();
  }
  void tick() override {
    if (!sw_) return;
    const uint32_t g = wadaZeroPhoneLinkGen();
    if (g != gen_ || (wadaZeroPhoneLinkOn() && wadaZeroPhoneLinkAddress() != addr_)) refresh();
  }

private:
  Gtk::Switch* sw_ = nullptr;
  Gtk::Entry* port_ = nullptr;
  Gtk::Label* note_ = nullptr;
  bool syncing_ = false;
  uint32_t gen_ = 0;
  std::string addr_;

  void refresh() {
    if (!sw_) return;
    gen_ = wadaZeroPhoneLinkGen();
    const bool on = wadaZeroPhoneLinkOn(), busy = wadaZeroPhoneLinkBusy();
    syncing_ = true;
    sw_->set_active(on);
    syncing_ = false;
    sw_->set_sensitive(!busy);
    if (!port_->has_focus()) port_->set_text(std::to_string(wadaZeroPhoneLinkPort()));
    port_->set_sensitive(!on && !busy);
    char t[320];
    if (busy) {
      snprintf(t, sizeof t, "%s", on ? TR("Opening the port for the phone app\xE2\x80\xA6") : TR("Taking the radio back\xE2\x80\xA6"));
    } else if (on) {
      addr_ = wadaZeroPhoneLinkAddress();
      snprintf(t, sizeof t, TR("In the phone app, add this device by IP: %s, TCP port %d. Switch off to use the radio here again."),
               addr_.empty() ? TR("(not on a network)") : addr_.c_str(), wadaZeroPhoneLinkPort());
    } else {
      snprintf(t, sizeof t, "%s", TR("Lets the MeshCore phone app use this device's radio over Wi-Fi. While it's on, WADAMESH steps aside."));
    }
    note_->set_text(utf8(t));
  }
};
#endif

}  // namespace

Page* makeSignalApp() { return Gtk::manage(new SignalApp()); }
Page* makeDiscoverApp() { return Gtk::manage(new DiscoverApp()); }
Page* makeStoreApp() { return Gtk::manage(new StoreApp()); }
#if defined(WADA_GTK_ZERO)
Page* makeRemoteApp() { return Gtk::manage(new RemoteApp()); }
#endif

}  // namespace wd
