// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): Contacts, laid out as UITask.cpp's makeContactsTab and
// refreshContactsList lay it out. A contact's sheet is a page beside the list (and a
// menu on a right click), and the Discovered list a popover.
#include "pages.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "i18n.h"
#include "ui_icons.h"

namespace wd {

// A count on a header button's corner (Discovered), or a dot (a search narrows the list).
class CornerMark : public Painted {
public:
  explicit CornerMark(bool dot) : dot_(dot) {
    set_halign(Gtk::ALIGN_END);
    set_valign(Gtk::ALIGN_START);
    set_no_show_all(true);
  }
  void set(int n) {
    if (n == n_ && get_visible() == (n > 0)) return;
    n_ = n;
    set_visible(n > 0);
    queue_resize();
    queue_draw();
  }

protected:
  int widthWanted() override {
    if (dot_) return S.z(9);
    return std::max(S.z(14), textW(*this, text(), font(S.z(9), BOLD)) + 2 * S.z(3));
  }
  int heightFor(int) override { return dot_ ? S.z(9) : S.z(14); }
  void paint(const Cr& cr, int w, int h) override {
    (void)h;
    if (dot_) {
      cr->arc(w - S.z(2) - 2.5, S.z(2) + 2.5, 2.5, 0, 2 * M_PI);
      color(cr, T.glow);
      cr->fill();
      return;
    }
    const double bh = S.z(14);
    rrect(cr, 0, 0, w, bh, bh / 2);
    color(cr, T.high_contrast ? T.danger : T.glow);
    cr->fill();
    Layout l = layout(*this, text(), font(S.z(9), BOLD));
    wd::draw(cr, l, std::round((w - layoutW(l)) / 2.0), std::round((bh - layoutH(l)) / 2.0),
             T.high_contrast ? 0xFFFFFFu : T.on_glow);
  }

private:
  bool dot_;
  int n_ = 0;
  std::string text() const { return n_ > 99 ? "99+" : std::to_string(n_); }
};

// A contact as the LVGL list shows it: the icon, the name (a star after a
// favourite), what it is and how far by hops, when it was heard and how far away.
class ContactRow : public Painted {
public:
  WadaDeskContact c{};
  bool on = false;   // the one shown beside the list
  ContactRow() { setClickable(true); }

protected:
  int heightFor(int) override {
    return std::max(S.sc(38), lineH(*this, f14(SEMI)) + lineH(*this, f12()) + 2 * S.sc(2));
  }

  void paint(const Cr& cr, int w, int h) override {
    const double r = S.sc(10);
    if (on || pressed() || has_focus()) {
      rrect(cr, 0, 0, w, h, r);
      color(cr, T.control);
      cr->fill();
    } else if (hovered()) {
      rrect(cr, 0, 0, w, h, r);
      color(cr, T.text, 0.06);
      cr->fill();
    }
    const int padL = S.z(6), padR = S.z(6), av = S.sc(28);
    avatar(cr, *this, c.avatar, padL, std::round((h - av) / 2.0), av);
    const int tx = padL + av + S.z(10);
    const Font nameF = f14(SEMI), smallF = f12();
    const int rightW = std::max(textW(*this, "00.0 km", smallF), textW(*this, "000 ft", smallF));
    const int nameRoom = w - tx - padR - rightW - S.z(8);
    const int nameY = S.sc(2), subB = S.sc(2);
    const int nameBase = nameY + ascent(*this, nameF);
    const int starW = c.fav ? S.sc(16) : 0;
    Layout nl = layout(*this, utf8(c.name), nameF, std::max(S.z(40), nameRoom - starW));
    wd::draw(cr, nl, tx, nameY, c.blocked ? T.danger_text : T.text);
    if (c.fav) {
      const int px = std::max(8, S.icon() * 7 / 8);
      icon(cr, *this, UI_ICON_STAR, tx + layoutW(nl) + S.z(4) + px / 2.0, nameY + layoutH(nl) / 2.0, px, c.star_fg);
    }
    if (c.age[0]) {
      Layout al = layout(*this, utf8(c.age), smallF);
      wd::draw(cr, al, w - padR - layoutW(al), nameBase - ascent(*this, smallF), c.age_fg);
    }
    if (c.sub[0]) {
      Layout sl = layout(*this, utf8(c.sub), smallF, std::max(S.z(30), nameRoom));
      wd::draw(cr, sl, tx, h - subB - layoutH(sl), c.sub_fg);
    }
    if (c.dist[0]) {
      Layout dl = layout(*this, utf8(c.dist), smallF);
      wd::draw(cr, dl, w - padR - layoutW(dl), h - subB - layoutH(dl), T.tertiary);
    }
  }
};

// A node in the Discovered list: its icon, its name and what was heard of it.
class FoundRow : public Painted {
public:
  WadaDeskFound f{};

protected:
  int heightFor(int) override { return std::max(S.sc(36), lineH(*this, f14(SEMI)) + lineH(*this, f12()) + S.z(6)); }
  void paint(const Cr& cr, int w, int h) override {
    const int av = S.sc(24);
    avatar(cr, *this, f.avatar, 0, std::round((h - av) / 2.0), av);
    const int tx = av + S.z(10), tw = std::max(S.z(40), w - tx);
    Layout nl = layout(*this, utf8(f.name), f14(SEMI), tw);
    Layout ml = layout(*this, utf8(f.meta), f12(), tw);
    const double ty = std::round((h - layoutH(nl) - layoutH(ml)) / 2.0);
    wd::draw(cr, nl, tx, ty, T.text);
    wd::draw(cr, ml, tx, ty + layoutH(nl), T.sub);
  }
};

// openNicknameEditor: a name of my own for them; empty puts back the one they advertise.
static void nicknameDialog(int idx) {
  char nick[40] = "", adv[40] = "";
  if (!win() || !wadaDeskContactNick(idx, nick, sizeof nick, adv, sizeof adv)) return;
  auto* d = new Gtk::Dialog(tr("Nickname"), *win(), true);
  d->set_default_size(S.z(340), -1);
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  if (Gtk::Widget* ok = d->add_button(tr("OK"), Gtk::RESPONSE_OK)) addClass(*ok, "accent");
  d->set_default_response(Gtk::RESPONSE_OK);
  Gtk::Box* box = d->get_content_area();
  box->set_border_width(S.sc(12));
  auto* e = Gtk::manage(new Gtk::Entry());
  e->set_max_length(31);   // the store keeps 31 bytes
  e->set_text(utf8(nick));
  e->set_placeholder_text(utf8(adv));
  e->set_activates_default(true);
  box->pack_start(*e, false, false);
  d->signal_response().connect([d, e, idx](int r) {
    if (r == Gtk::RESPONSE_OK) {
      wadaDeskContactSetNick(idx, e->get_text().c_str());
      if (win()) win()->poke();
    }
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show_all();
}

// What openContactActionSheet offers here; Delete comes last, after a separator.
static std::vector<MenuItem> contactItems(const WadaDeskContact& c, bool fromMap) {
  const int idx = c.mesh_idx;
  auto act = [idx](uint8_t a) {
    return [idx, a] {
      wadaDeskContactAction(idx, a);
      if (win()) win()->poke();
    };
  };
  std::vector<MenuItem> items;
  MenuItem it;
  if (c.type == WADA_DESK_TYPE_ROOM) {   // Join first: the server takes posts once joined
    items.push_back({tr("Join"), act(WADA_DESK_ACT_JOIN)});
    items.push_back({tr("Open chat"), [idx] {
                       if (wadaDeskOpenContactDm(idx) >= 0 && win()) win()->showConv();
                     }});
    items.push_back({tr("Admin"), [idx] { adminWindow(idx); }});
  } else if (c.type == WADA_DESK_TYPE_CHAT) {
    it.text = tr("Message");
    it.fn = [idx] {
      if (wadaDeskOpenContactDm(idx) >= 0 && win()) win()->showConv();
    };
    items.push_back(it);
  } else {
    it.text = tr("Ping");
    it.fn = act(WADA_DESK_ACT_PING);
    items.push_back(it);
  }
  items.push_back({tr("Telemetry"), [idx] { telemetryWindow(idx); }});
  if (c.has_gps && !fromMap) {
    it = MenuItem();
    it.text = tr("Show on map");
    it.fn = [idx] {
      if (wadaDeskMapShowContact(idx) && win()) win()->showTab(TAB_MAP);
    };
    items.push_back(it);
  }
  if (c.type == WADA_DESK_TYPE_REPEATER) {
    items.push_back({tr("Trace SNR"), act(WADA_DESK_ACT_TRACE)});
    items.push_back({tr("Admin"), [idx] { adminWindow(idx); }});
  }
  items.push_back({tr("Range test"), act(WADA_DESK_ACT_RANGE_TEST)});
  if (c.has_gps && wadaDeskSelfPosition(nullptr, nullptr))   // has_los: both have a fix
    items.push_back({tr("Sightline"), [idx] { losWindow(idx); }});
  it = MenuItem();
  it.text = c.fav ? tr("Unfavorite") : tr("Favorite");
  it.fn = act(WADA_DESK_ACT_FAVOURITE);
  items.push_back(it);
  if (!fromMap) {
    items.push_back({tr("Nickname"), [idx] { nicknameDialog(idx); }});
    items.push_back({tr(wadaDeskContactLocShared(idx) ? "Stop sharing loc" : "Share my loc"),
                     act(WADA_DESK_ACT_SHARE_LOC)});
  }
  it = MenuItem();
  it.text = tr("Reset path");
  it.fn = act(WADA_DESK_ACT_RESET_PATH);
  items.push_back(it);
  if (!fromMap) {   // the map's sheet stays compact, as on the device
    it = MenuItem();
    it.text = tr("Share contact");
    it.fn = act(WADA_DESK_ACT_SHARE);
    items.push_back(it);
    it = MenuItem();
    it.text = c.blocked ? tr("Unblock") : tr("Block");
    it.fn = act(WADA_DESK_ACT_BLOCK);
    items.push_back(it);
  }
  it = MenuItem();
  it.text = tr("Copy public key");
  it.fn = [idx] {
    char key[2 * 32 + 8] = "";
    if (wadaDeskContactKey(idx, key, sizeof key)) Gtk::Clipboard::get()->set_text(key);
  };
  items.push_back(it);
  it = MenuItem();
  it.separator = true;
  items.push_back(it);
  it = MenuItem();
  it.text = tr("Delete");
  it.fn = [idx, name = utf8(c.name)] {
    if (!win()) return;
    char q[160];
    snprintf(q, sizeof q, "%s\n\n%s", TR("Delete this contact?"), name.c_str());
    confirm(*win(), q, tr("Delete"), true, [idx] {
      wadaDeskContactAction(idx, WADA_DESK_ACT_DELETE);
      if (win()) win()->poke();
    });
  };
  items.push_back(it);
  static const struct { const char* name; const char* glyph; } glyphs[] = {
      {"Join", UI_ICON_LOCK_OPEN},      {"Open chat", UI_ICON_MESSAGE_SQUARE},
      {"Message", UI_ICON_MESSAGE_SQUARE}, {"Admin", UI_ICON_SLIDERS_HORIZONTAL},
      {"Ping", UI_ICON_ACTIVITY},       {"Telemetry", UI_ICON_THERMOMETER},
      {"Show on map", UI_ICON_MAP_PIN}, {"Trace SNR", UI_ICON_ROUTE},
      {"Range test", UI_ICON_SIGNAL},   {"Sightline", UI_ICON_EYE},
      {"Favorite", UI_ICON_STAR},       {"Unfavorite", UI_ICON_STAR},
      {"Nickname", UI_ICON_PENCIL},     {"Share my loc", UI_ICON_CROSSHAIR},
      {"Stop sharing loc", UI_ICON_CROSSHAIR}, {"Reset path", UI_ICON_REFRESH_CW},
      {"Share contact", UI_ICON_SHARE_2}, {"Block", UI_ICON_BAN},
      {"Unblock", UI_ICON_BAN},         {"Copy public key", UI_ICON_COPY},
      {"Delete", UI_ICON_TRASH_2},
  };
  for (MenuItem& m : items)
    for (const auto& g : glyphs)
      if (!m.separator && m.text == tr(g.name)) m.glyph = g.glyph;
  return items;
}

void contactMenu(Gtk::Widget& at, const WadaDeskContact& c, bool fromMap, const GdkEvent* ev) {
  popupMenu(at, contactItems(c, fromMap), ev);
}

// The top of a contact's page: its icon, name and kind, when it was heard and how far away.
class ContactHead : public Painted {
public:
  WadaDeskContact c{};
  ContactHead() { set_can_focus(false); }

protected:
  int heightFor(int) override {
    return std::max(S.sc(56), lineH(*this, f16(SEMI)) + 2 * lineH(*this, f12()) + S.sc(4));
  }
  void paint(const Cr& cr, int w, int h) override {
    const int av = S.sc(48);
    avatar(cr, *this, c.avatar, 0, std::round((h - av) / 2.0), av);
    const int tx = av + S.z(14), px = std::max(8, S.icon() * 7 / 8);
    const int tw = std::max(S.z(40), w - tx - (c.fav ? px + S.z(6) : 0));
    Layout nl = layout(*this, utf8(c.name), f16(SEMI), tw);
    Layout sl = layout(*this, utf8(c.sub), f12(), tw);
    std::string heard = c.age[0] && c.age[0] != '?' ? tr("Last heard") + ": " + utf8(c.age) : "";
    if (c.dist[0]) heard += (heard.empty() ? "" : "  \xC2\xB7  ") + utf8(c.dist);
    Layout hl = layout(*this, heard, f12(), tw);
    double y = std::round((h - layoutH(nl) - layoutH(sl) - (heard.empty() ? 0 : layoutH(hl))) / 2.0);
    wd::draw(cr, nl, tx, y, c.blocked ? T.danger_text : T.text);
    if (c.fav) icon(cr, *this, UI_ICON_STAR, tx + layoutW(nl) + S.z(6) + px / 2.0, y + layoutH(nl) / 2.0, px, c.star_fg);
    y += layoutH(nl);
    wd::draw(cr, sl, tx, y, c.sub_fg);
    if (!heard.empty()) wd::draw(cr, hl, tx, y + layoutH(sl), T.sub);
  }
};

// A contact's page: what its sheet offers, as rows.
class ContactPage : public Page {
public:
  ContactPage(Split& split, std::function<void()> close) : split_(split), close_(std::move(close)) {}

  void build() override {
    clear();
    head_ = nullptr;
    sw_ = nullptr;
    said_.clear();
    auto* hdr = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(4)));
    hdr->set_size_request(-1, S.sc(28));
    hdr->set_margin_start(S.z(6));
    hdr->set_margin_top(S.z(2));
    hdr->set_margin_bottom(S.z(4));
    auto* back = iconButton(UI_ICON_CHEVRON_LEFT, tr("Back") + "  (Esc)", "flat");
    back->set_valign(Gtk::ALIGN_CENTER);
    back->set_size_request(S.z(34), S.z(34));
    back->signal_clicked().connect([this] { later(close_); });
    split_.narrowOnly(*back);
    hdr->pack_start(*back, false, false);
    hdr->pack_start(*split_.listButton(), false, false);
    pack_start(*hdr, false, false);
    sw_ = scroller();
    auto* body = Gtk::manage(new Clamp(S.z(560)));
    body->set_valign(Gtk::ALIGN_START);
    body->set_margin_start(S.z(12));
    body->set_margin_end(S.z(12));
    body->set_margin_bottom(S.z(10));
    head_ = Gtk::manage(new ContactHead());
    head_->set_margin_bottom(S.z(14));
    body->pack_start(*head_, false, false);
    rows_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL));
    body->pack_start(*rows_, false, false);
    sw_->add(*body);
    pack_start(*sw_, true, true);
    show_all();
  }

  void set(const WadaDeskContact& c, bool other) {
    head_->c = c;
    head_->queue_draw();
    if (other) sw_->get_vadjustment()->set_value(0);
    const std::vector<MenuItem> items = contactItems(c, false);
    std::string said = std::to_string(c.mesh_idx) + "\n" + utf8(c.name);   // what the rows say and act on
    for (const MenuItem& it : items) said += "\n" + it.text;
    if (said == said_) return;
    said_ = said;
    std::string focus;
    if (auto* top = dynamic_cast<Gtk::Window*>(get_toplevel()))
      if (Gtk::Widget* f = top->get_focus())
        if (!other && f->is_ancestor(*rows_)) focus = f->get_name();
    for (Gtk::Widget* w : rows_->get_children()) {
      rows_->remove(*w);
      delete w;   // remove() leaves a managed widget to us (Page::clear)
    }
    Gtk::Box* card = cardBox(*rows_, nullptr);
    int i = 0;
    for (const MenuItem& it : items) {
      if (it.separator) {
        card = cardBox(*rows_, nullptr);
        continue;
      }
      const char* glyph = it.glyph ? it.glyph : UI_ICON_CHEVRON_RIGHT;
      Gtk::Button* b = &it == &items.back() ? wideButton(*card, glyph, it.text, "dangerbtn")
                       : i == 0             ? wideButton(*card, glyph, it.text, "primary")
                                            : actionRow(*card, glyph, it.text, "", false);
      b->set_name("k:ct:" + std::to_string(i++));
      b->signal_clicked().connect([fn = it.fn] { later(fn); });   // it may take these rows down
    }
    rows_->show_all();
    if (!focus.empty())
      if (Gtk::Widget* f = findNamed(*rows_, focus)) f->grab_focus();
  }

private:
  Split& split_;
  std::function<void()> close_;
  ContactHead* head_ = nullptr;
  Gtk::ScrolledWindow* sw_ = nullptr;
  Gtk::Box* rows_ = nullptr;
  std::string said_;
};

// The list of contacts.
class ContactList : public Page {
public:
  std::function<void(const WadaDeskContact&)> on_pick;
  std::function<void()> on_refill;
  void mark(const uint8_t* key6) {   // the one shown beside it; null: none
    marked_ = key6 != nullptr;
    if (key6) memcpy(mark_, key6, sizeof mark_);
    for (ContactRow* r : rows_) syncMark(*r);
  }

  void build() override {
    clear();
    rows_.clear();
    valid_ = false;
    // The Discovered popover belongs to the old radar button, which clear() just
    // destroyed: it went with it, so the next open makes a new one.
    pop_ = nullptr;
    popList_ = nullptr;
    popSw_ = nullptr;
    purge_ = nullptr;
    popEmpty_ = nullptr;
    Gtk::Box* right = nullptr;
    pack_start(*headerRow(tr("Contacts"), &right), false, false);

    filterChip_ = chip(WD_ICON_CHEVRON_DOWN, shortLabel(filter_), tr("Show"));
    filterChip_->signal_clicked().connect([this] { filterMenu(); });
    discBtn_ = iconButton(UI_ICON_RADAR, tr("Discovered nodes"), "hdr");
    discBtn_->signal_clicked().connect([this] { openDiscovered(); });
    discMark_ = Gtk::manage(new CornerMark(false));
    auto* searchBtn = iconButton(UI_ICON_SEARCH, tr("Search contacts") + "  (" + shortcut("F") + ")", "hdr");
    searchBtn->signal_clicked().connect([this] {
      if (searchOpen_) closeSearch();
      else             openSearch();
    });
    searchMark_ = Gtk::manage(new CornerMark(true));
    sortBtn_ = iconButton(UI_ICON_ARROW_DOWN_WIDE_NARROW, tr("Sort"), "hdr");
    sortBtn_->signal_clicked().connect([this] { sortMenu(); });
    right->pack_start(*filterChip_, false, false);
    right->pack_start(*marked(*discBtn_, *discMark_), false, false);
    right->pack_start(*marked(*searchBtn, *searchMark_), false, false);
    right->pack_start(*sortBtn_, false, false);

    reveal_ = Gtk::manage(new Gtk::Revealer());
    reveal_->set_transition_type(Gtk::REVEALER_TRANSITION_TYPE_SLIDE_DOWN);
    reveal_->set_transition_duration(T.muted ? 0 : 150);
    search_ = Gtk::manage(new Gtk::SearchEntry());
    search_->set_placeholder_text(tr("Search contacts"));
    search_->set_margin_start(S.z(12));
    search_->set_margin_end(S.z(12));
    search_->set_margin_bottom(S.z(6));
    search_->set_text(query_);
    search_->signal_search_changed().connect([this] {
      const std::string q = search_->get_text();
      if (q == query_) return;
      query_ = q;
      searchMark_->set(!query_.empty());
      refill();
      sw_->get_vadjustment()->set_value(0);
    });
    search_->signal_stop_search().connect([this] { closeSearch(); });
    search_->signal_activate().connect([this] {
      if (!rows_.empty()) rows_.front()->grab_focus();
    });
    reveal_->add(*search_);
    pack_start(*reveal_, false, false);

    sw_ = scroller();
    list_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(2)));
    list_->set_margin_start(S.z(6));
    list_->set_margin_end(S.z(6));
    list_->set_margin_bottom(S.z(6));
    list_->set_valign(Gtk::ALIGN_START);
    sw_->add(*list_);
    list_->set_focus_vadjustment(sw_->get_vadjustment());
    empty_ = label("", "ter", true);
    empty_->set_justify(Gtk::JUSTIFY_CENTER);
    empty_->set_xalign(0.5);
    empty_->set_halign(Gtk::ALIGN_CENTER);
    empty_->set_valign(Gtk::ALIGN_CENTER);
    empty_->set_margin_start(S.z(40));
    empty_->set_margin_end(S.z(40));
    empty_->set_max_width_chars(36);
    empty_->set_no_show_all(true);
    auto* body = Gtk::manage(new Gtk::Overlay());
    body->add(*sw_);
    addPassThrough(*body, *empty_);
    pack_start(*body, true, true);
    show_all();
    reveal_->set_reveal_child(searchOpen_);
    searchMark_->set(!query_.empty());
    discMark_->set(wadaDeskDiscoveredCount());
  }

  void update(const WadaDeskGens& g, bool force) override {
    if (!force && valid_ && g.contacts == drawn_) return;
    drawn_ = g.contacts;
    valid_ = true;
    refill();
    discMark_->set(wadaDeskDiscoveredCount());
    if (pop_ && pop_->get_visible()) fillDiscovered();
  }

  void tick() override {
    const int dc = wadaDeskDiscoveredCount();
    if (dc != lastDisc_) {
      lastDisc_ = dc;
      discMark_->set(dc);
      if (pop_ && pop_->get_visible()) fillDiscovered();
    }
    if (++ages_ >= 30) refill();   // "1m" becomes "2m"
  }

  bool back() override {
    if (!searchOpen_) return false;
    closeSearch();
    return true;
  }

  bool key(GdkEventKey* e) override {
    if (cmdKey(e->state) && (e->keyval == GDK_KEY_f || e->keyval == GDK_KEY_F)) {
      openSearch();
      return true;
    }
    return false;
  }

private:
  Gtk::ScrolledWindow* sw_ = nullptr;
  Gtk::Box* list_ = nullptr;
  Gtk::Label* empty_ = nullptr;
  Gtk::Button *filterChip_ = nullptr, *discBtn_ = nullptr, *sortBtn_ = nullptr;
  CornerMark *discMark_ = nullptr, *searchMark_ = nullptr;
  Gtk::Revealer* reveal_ = nullptr;
  Gtk::SearchEntry* search_ = nullptr;
  std::vector<ContactRow*> rows_;
  std::vector<WadaDeskContact> buf_;
  // What the list shows: kept across a rebuild, not across a restart (as on the device).
  uint8_t filter_ = WADA_DESK_CT_ALL, sort_ = WADA_DESK_SORT_LAST_HEARD;
  bool desc_ = false, searchOpen_ = false, valid_ = false;
  uint8_t mark_[6] = {};
  bool marked_ = false;
  void syncMark(ContactRow& r) {
    r.on = marked_ && memcmp(r.c.key6, mark_, sizeof mark_) == 0;
    r.queue_draw();
  }
  std::string query_;
  uint32_t drawn_ = 0;
  int lastDisc_ = -1, ages_ = 0;
  // The Discovered popover
  Gtk::Popover* pop_ = nullptr;
  Gtk::Box* popList_ = nullptr;
  Gtk::Button* purge_ = nullptr;
  Gtk::Label* popEmpty_ = nullptr;
  Gtk::ScrolledWindow* popSw_ = nullptr;

  static std::string shortcut(const char* k) {
#if defined(__APPLE__)
    return std::string("\xE2\x8C\x98") + k;
#else
    return std::string("Ctrl+") + k;
#endif
  }

  static Gtk::Overlay* marked(Gtk::Widget& w, Gtk::Widget& mark) {
    auto* o = Gtk::manage(new Gtk::Overlay());
    o->add(w);
    addPassThrough(*o, mark);
    return o;
  }

  static std::string shortLabel(int f) {   // contactsFilterShortLabel
    switch (f) {
      case WADA_DESK_CT_REPEATERS:  return "RPT";
      case WADA_DESK_CT_PEERS:      return "Peer";
      case WADA_DESK_CT_FAVOURITES: return "Fav";
      case WADA_DESK_CT_GPS:        return "Loc";
      case WADA_DESK_CT_DIRECT:     return "Dir";
      case WADA_DESK_CT_ROOMS:      return "Room";
      default:                      return "All";
    }
  }

  void openSearch() {
    searchOpen_ = true;
    reveal_->set_reveal_child(true);
    search_->grab_focus();
  }
  void closeSearch() {
    searchOpen_ = false;
    reveal_->set_reveal_child(false);
    if (!search_->get_text().empty()) search_->set_text("");   // the list widens again
    query_.clear();
    searchMark_->set(0);
    refill();
  }

  void filterMenu() {
    static const struct { uint8_t f; const char* name; } opts[] = {   // openContactsFilterSheet's order
      {WADA_DESK_CT_ALL, "All"},          {WADA_DESK_CT_REPEATERS, "Repeaters"},
      {WADA_DESK_CT_ROOMS, "Rooms"},      {WADA_DESK_CT_PEERS, "Peers"},
      {WADA_DESK_CT_FAVOURITES, "Favorites"}, {WADA_DESK_CT_GPS, "Has location"},
      {WADA_DESK_CT_DIRECT, "Direct (0-hop)"},
    };
    std::vector<MenuItem> items;
    for (const auto& o : opts) {
      MenuItem it;
      it.text = tr(o.name);
      it.radio = filter_ == o.f ? 1 : 0;
      it.fn = [this, f = o.f] {
        filter_ = f;
        setChipText(filterChip_, WD_ICON_CHEVRON_DOWN, shortLabel(filter_));
        refill();
        sw_->get_vadjustment()->set_value(0);
      };
      items.push_back(it);
    }
    popupMenu(*filterChip_, items);
  }

  void sortMenu() {
    static const char* const names[WADA_DESK_SORTS] = {"Name (A-Z)", "Recently heard", "Recent message",
                                                       "Nearest first", "Fewest hops"};
    std::vector<MenuItem> items;
    for (int s = 0; s < WADA_DESK_SORTS; ++s) {
      MenuItem it;
      it.text = tr(names[s]);
      if (s == sort_ && desc_) it.text += "  \xE2\x86\x95";   // flipped
      it.radio = s == sort_ ? 1 : 0;
      it.fn = [this, s] {
        if (s == sort_) desc_ = !desc_;   // the active one again flips it, as ctSortOptCb does
        else {
          sort_ = (uint8_t)s;
          desc_ = false;
        }
        refill();
        sw_->get_vadjustment()->set_value(0);
      };
      items.push_back(it);
    }
    popupMenu(*sortBtn_, items);
  }

  void refill() {
    ages_ = 0;
    const int cap = std::max(16, wadaDeskContactCount());
    if ((int)buf_.size() < cap) buf_.resize(cap);
    int total = 0;
    const int n = std::max(0, wadaDeskContacts(filter_, sort_, desc_, query_.c_str(), buf_.data(), cap, &total));
    while ((int)rows_.size() > n) {
      list_->remove(*rows_.back());
      delete rows_.back();   // remove() leaves a managed widget to us (Page::clear)
      rows_.pop_back();
    }
    while ((int)rows_.size() < n) {
      auto* r = Gtk::manage(new ContactRow());
      r->on_click = [this, r] { if (on_pick) on_pick(r->c); };
      r->on_menu = [r](GdkEventButton* e) { contactMenu(*r, r->c, false, (const GdkEvent*)e); };
      list_->pack_start(*r, false, false);
      r->show();
      rows_.push_back(r);
    }
    for (int i = 0; i < n; ++i) {
      rows_[i]->c = buf_[i];
      syncMark(*rows_[i]);
      rows_[i]->queue_draw();
    }
    if (n) {
      empty_->hide();
    } else {
      empty_->set_text(wadaDeskContactCount() == 0 ? tr("No contacts yet")
                       : !query_.empty()           ? tr("No matches")
                                                   : tr("Nothing to show"));
      empty_->show();
    }
    if (on_refill) on_refill();
  }

  // ---- Discovered ----
  void openDiscovered() {
    if (!pop_) {
      pop_ = Gtk::manage(new Gtk::Popover(*discBtn_));
      pop_->set_position(Gtk::POS_BOTTOM);
      auto* box = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.z(6)));
      box->set_margin_start(S.z(10));
      box->set_margin_end(S.z(10));
      box->set_margin_top(S.z(8));
      box->set_margin_bottom(S.z(10));
      auto* head = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(8)));
      auto* title = label(tr("Discovered"), "semi f14");
      title->set_halign(Gtk::ALIGN_START);
      purge_ = Gtk::manage(new Gtk::Button(tr("Purge")));
      addClass(*purge_, "destructive-action");
      purge_->set_tooltip_text(tr("Purge all discovered nodes?"));
      purge_->signal_clicked().connect([this] {
        pop_->popdown();
        if (!win()) return;
        confirm(*win(), tr("Purge all discovered nodes?"), tr("Purge"), true, [this] {
          wadaDeskPurgeDiscovered();
          discMark_->set(wadaDeskDiscoveredCount());
          if (win()) win()->poke();
        });
      });
      head->pack_start(*title, true, true);
      head->pack_end(*purge_, false, false);
      box->pack_start(*head, false, false);
      popSw_ = Gtk::manage(new Gtk::ScrolledWindow());
      popSw_->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
      popSw_->set_propagate_natural_height(true);
      popList_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.z(6)));
      popSw_->add(*popList_);
      box->pack_start(*popSw_, true, true);
      popEmpty_ = label(tr("No discovered nodes yet.\n\n"
                           "Anything heard over the air that isn't in your contacts will show up "
                           "here. When auto-add is off, you can manually add nodes to your contacts."),
                        "sub", true);
      popEmpty_->set_xalign(0);
      popEmpty_->set_max_width_chars(44);
      popEmpty_->set_no_show_all(true);
      box->pack_start(*popEmpty_, false, false);
      box->show_all();
      pop_->add(*box);
    }
    const int ww = win() ? win()->get_width() : 800, wh = win() ? win()->get_height() : 600;
    popSw_->set_size_request(std::min(S.z(420), ww - S.z(40)), -1);
    popSw_->set_max_content_height(std::max(S.z(120), wh * 6 / 10));
    fillDiscovered();
    pop_->popup();
  }

  void fillDiscovered() {
    std::vector<WadaDeskFound> found(64);
    const int n = std::max(0, wadaDeskDiscovered(found.data(), (int)found.size()));
    for (Gtk::Widget* w : popList_->get_children()) {
      popList_->remove(*w);
      delete w;
    }
    for (int i = 0; i < n; ++i) {
      auto* row = new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(8));
      auto* info = Gtk::manage(new FoundRow());
      info->f = found[i];
      info->set_tooltip_text(utf8(found[i].name));
      auto* add = Gtk::manage(new Gtk::Button(tr("Add")));
      add->set_valign(Gtk::ALIGN_CENTER);
      add->signal_clicked().connect([this, slot = found[i].slot] {
        // Not from inside the button's own handler: the list it is in is made again.
        later([this, slot] {
          wadaDeskAddDiscovered(slot);
          fillDiscovered();
          discMark_->set(wadaDeskDiscoveredCount());
          if (win()) win()->poke();
        });
      });
      row->pack_start(*info, true, true);
      row->pack_end(*add, false, false);
      row->show_all();
      popList_->pack_start(*row, false, false);
    }
    popEmpty_->set_visible(n == 0);
    popSw_->set_visible(n > 0);
    purge_->set_sensitive(n > 0);
  }
};

// ---- The tab: the list and the picked contact ------------------------------------------
class ContactsTab : public Page {
public:
  ContactsTab() : page_(split_, [this] { unpick(); }), split_(list_, page_) {
    list_.on_pick = [this](const WadaDeskContact& c) { pick(c); };
    list_.on_refill = [this] { sync(false); };
    pack_start(split_, true, true);
    split_.show();
    show();
  }
  void build() override {
    list_.build();
    page_.build();
    split_.setEmpty(tr("Pick a contact"));
    split_.lay();
    sync(false);
  }
  void update(const WadaDeskGens& g, bool force) override { list_.update(g, force); }
  void tick() override { list_.tick(); }
  void left() override { split_.closeList(); }
  bool key(GdkEventKey* e) override {
    return (!Split::narrow() || !picked_) && list_.key(e);   // its search, while it is there
  }
  bool back() override {
    if (split_.closeList()) return true;
    if (Split::narrow() && picked_) {
      unpick();
      return true;
    }
    if (list_.back()) return true;
    if (!picked_) return false;
    unpick();
    return true;
  }

private:
  ContactList list_;
  ContactPage page_;
  Split split_;
  bool picked_ = false;
  uint8_t key_[6] = {};

  void pick(const WadaDeskContact& c) {
    const bool other = !picked_ || memcmp(key_, c.key6, sizeof key_) != 0;
    picked_ = true;
    memcpy(key_, c.key6, sizeof key_);
    split_.closeList();
    split_.picked(true);
    list_.mark(key_);
    sync(other);
  }
  void unpick() {
    picked_ = false;
    list_.mark(nullptr);
    split_.picked(false);
  }
  // The page as the contact is now: the list may be filtered to others, and it may be gone.
  void sync(bool other) {
    if (!picked_) return;
    std::vector<WadaDeskContact> all((size_t)std::max(16, wadaDeskContactCount()));
    int total = 0;
    const int n = wadaDeskContacts(WADA_DESK_CT_ALL, WADA_DESK_SORT_LAST_HEARD, false, "", all.data(), (int)all.size(),
                                   &total);
    for (int i = 0; i < n; ++i)
      if (memcmp(all[(size_t)i].key6, key_, sizeof key_) == 0) {
        page_.set(all[(size_t)i], other);
        return;
      }
    unpick();
  }
};

Page* makeContacts() { return Gtk::manage(new ContactsTab()); }

}  // namespace wd
