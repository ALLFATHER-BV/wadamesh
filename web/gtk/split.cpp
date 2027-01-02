// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk: a list and what was picked from it (Chats, Contacts, Settings). Side by
// side while the window has the width; in a narrower one what was picked has it all, and
// the list slides over it from a button. With nothing picked the list has it all.
#include "pages.h"

#include <cmath>
#include <initializer_list>

#include "i18n.h"

namespace wd {

namespace {
// In design pixels. Narrow under kNarrow, wide again from kWide, so that a drag of the
// window's edge across either does not flicker.
constexpr int kNarrow = 720, kWide = 760;
constexpr int kListDef = 290, kListMin = 200, kDetailMin = 400;

std::vector<Split*> s_all;
bool s_narrow = false;
int s_avail = 0;        // the width the screens have
int s_listW = 0;        // the list's, in design pixels: one for every screen; 0: not read yet
sigc::connection s_turn, s_save;

// Bigger type needs more room, but not as much more as it is bigger.
int grown(int px) { return S.z(px) * (100 + (S.fscale - 100) / 2) / 100; }

int listW() {
  if (!s_listW) {
    s_listW = wadaDeskListWidth();
    if (s_listW < kListMin || s_listW > 2000) s_listW = kListDef;
  }
  return std::clamp(grown(s_listW), grown(kListMin), std::max(grown(kListMin), s_avail - grown(kDetailMin)));
}

// Three lines: the icon font's names (ui_icons.h) have no menu among them.
class MenuGlyph : public Painted {
public:
  MenuGlyph() {
    set_halign(Gtk::ALIGN_CENTER);
    set_valign(Gtk::ALIGN_CENTER);
    set_can_focus(false);
    set_hexpand(false);
  }

protected:
  int widthWanted() override { return S.icon(); }
  int heightFor(int) override { return S.icon(); }
  void paint(const Cr& cr, int w, int h) override {
    color(cr, T.text);
    cr->set_line_width(std::max(1.5, S.icon() / 10.0));
    cr->set_line_cap(Cairo::LINE_CAP_ROUND);
    for (int i = -1; i <= 1; ++i) {
      const double y = h / 2.0 + i * S.icon() * 0.27;
      cr->move_to(w * 0.15, y);
      cr->line_to(w * 0.85, y);
    }
    cr->stroke();
  }
};
}  // namespace

bool Split::narrow() { return s_narrow; }

void Split::available(int w) {
  if (w <= 1 || w == s_avail) return;
  s_avail = w;
  // Not from inside the allocation that brought the width.
  if (!s_turn.connected()) s_turn = Glib::signal_idle().connect([] {
    s_narrow = s_narrow ? s_avail < grown(kWide) : s_avail < grown(kNarrow);
    for (Split* s : s_all) s->lay();
    if (win()) win()->barsChanged();
    return false;
  });
}

Split::Split(Gtk::Widget& list, Gtk::Widget& detail) : list_(list) {
  s_all.push_back(this);
  for (Gtk::Widget* w : std::initializer_list<Gtk::Widget*>{&listSlot_, &detailSlot_, &drawer_, &detailBox_, &empty_,
                                                            &scrim_, &slide_})
    w->set_no_show_all(true);   // lay() says what shows
  listSlot_.pack_start(list_, true, true);
  detailBox_.pack_start(detail, true, true);
  empty_.set_justify(Gtk::JUSTIFY_CENTER);
  empty_.set_line_wrap(true);
  addClass(empty_, "ter");
  addClass(empty_, "f14");
  detailSlot_.pack_start(detailBox_, true, true);
  detailSlot_.pack_start(empty_, true, true);
  paned_.set_wide_handle(true);
  paned_.pack1(listSlot_, false, true);
  paned_.pack2(detailSlot_, true, true);
  add(paned_);
  paned_.property_position().signal_changed().connect([this] { dragged(); });

  addClass(scrim_, "scrim");
  scrim_.signal_button_press_event().connect([this](GdkEventButton*) {
    closeList();
    return true;
  });
  add_overlay(scrim_);
  addClass(drawer_, "drawer");
  slide_.set_transition_type(Gtk::REVEALER_TRANSITION_TYPE_SLIDE_RIGHT);
  slide_.set_halign(Gtk::ALIGN_START);
  slide_.add(drawer_);
  add_overlay(slide_);
  drawer_.show();
  paned_.show();
  lay();
}

Split::~Split() { s_all.erase(std::remove(s_all.begin(), s_all.end(), this), s_all.end()); }

void Split::setEmpty(const std::string& text) { empty_.set_text(text); }

void Split::picked(bool on) {
  picked_ = on;
  lay();
}

void Split::lay() {
  const bool over = s_narrow && picked_;
  if (!over) {
    scrim_.hide();
    slide_.set_reveal_child(false);
  }
  Gtk::Box& home = over ? drawer_ : listSlot_;
  if (list_.get_parent() != &home) {
    // Out of one box and into the other, where it was in its list.
    g_object_ref(list_.gobj());
    if (Gtk::Container* p = list_.get_parent()) p->remove(list_);
    home.pack_start(list_, true, true);
    g_object_unref(list_.gobj());
  }
  slide_.set_visible(over);
  listSlot_.set_visible(!over);
  detailSlot_.set_visible(!s_narrow || picked_);
  detailBox_.set_visible(picked_);
  empty_.set_visible(!picked_);
  slide_.set_transition_duration(T.muted ? 0 : 150);
  drawer_.set_size_request(std::min(grown(kListDef + 30), std::max(S.z(kListMin), s_avail - S.z(56))), -1);
  placing_ = true;
  if (!s_narrow) paned_.set_position(listW());
  placing_ = false;
  turned_.emit(s_narrow);
}

// The divider was moved: every screen's goes with it, and the place is kept.
void Split::dragged() {
  if (placing_ || s_narrow || !get_mapped() || !listSlot_.get_visible() || !detailSlot_.get_visible()) return;
  const int pos = paned_.get_position();
  if (pos == listW()) return;
  const double unit = grown(1000) / 1000.0;
  s_listW = std::clamp((int)std::lround(pos / unit), kListMin, 2000);
  const int at = listW();   // no further than leaves the other side its room
  s_listW = std::max(kListMin, (int)std::lround(at / unit));
  for (Split* s : s_all) {
    s->placing_ = true;
    s->paned_.set_position(at);
    s->placing_ = false;
  }
  s_save.disconnect();
  s_save = Glib::signal_timeout().connect(
      [] {
        wadaDeskSetListWidth((uint16_t)s_listW);
        return false;
      },
      600);
}

bool Split::listOpen() const { return slide_.get_visible() && slide_.get_reveal_child(); }

void Split::openList() {
  if (!s_narrow || !picked_) return;
  scrim_.show();
  slide_.set_reveal_child(true);
  drawer_.child_focus(Gtk::DIR_TAB_FORWARD);
}

bool Split::closeList() {
  if (!listOpen()) return false;
  scrim_.hide();
  slide_.set_reveal_child(false);
  detailBox_.child_focus(Gtk::DIR_TAB_FORWARD);
  return true;
}

Gtk::Button* Split::listButton() {
  auto* b = Gtk::manage(new Gtk::Button());
  addClass(*b, "flat");
  addClass(*b, "circle");
  b->set_tooltip_text(tr("Show the list"));
  b->set_valign(Gtk::ALIGN_CENTER);
  b->set_size_request(S.z(34), S.z(34));
  auto* g = Gtk::manage(new MenuGlyph());
  b->add(*g);
  b->signal_clicked().connect(sigc::mem_fun(*this, &Split::openList));
  narrowOnly(*b);
  return b;
}

void Split::narrowOnly(Gtk::Widget& w) {
  w.show_all();
  w.set_no_show_all(true);
  w.set_visible(s_narrow);
  turned_.connect(sigc::mem_fun(w, &Gtk::Widget::set_visible));   // goes with the widget
}

}  // namespace wd
