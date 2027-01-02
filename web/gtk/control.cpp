// SPDX-License-Identifier: GPL-3.0-or-later
// The control centre (openControlCenter): the Settings tab held or right-clicked. Its
// chips as the device has them: a click toggles (or, for Wi-Fi and Bluetooth, which
// the system owns, opens their page as wadamesh-zero does), a hold or a right click
// opens that feature's settings page (ccLongNavCb). Brightness and Power stay with
// the system.
#include "pages.h"

#include <cmath>

#include "ui_icons.h"
#if defined(WADA_GTK_ZERO)
#include "zero_hw.h"
#endif

namespace wd {
namespace {

struct Chip {
  const char* glyph;
  const char* name;
  std::function<bool()> on;
  std::function<void()> tap;   // after it the panel redraws, or it has closed
  int page;                    // the settings page a hold opens
  bool closes = false;         // the tap opens a page: the panel goes
};

class ChipTile : public Painted {
public:
  ChipTile(Chip c, std::function<void()> close) : c_(std::move(c)), close_(std::move(close)) {
    setClickable(true);
    set_can_focus(true);
    set_tooltip_text(tr(c_.name));
    on_click = [this] {
      if (c_.closes) close_();
      c_.tap();
      if (MainWindow* w = win()) {   // as Settings' put(): the bars and the screens again
        w->barsChanged();
        w->poke();
      }
      if (!c_.closes) queue_draw();
    };
    on_menu = [this](GdkEventButton*) {
      const int page = c_.page;
      close_();
      openSettings(page);
    };
  }

protected:
  int heightFor(int) override { return S.sc(64); }
  int widthWanted() override { return S.sc(68); }
  void paint(const Cr& cr, int w, int h) override {
    const bool on = c_.on();
    rrect(cr, 1, 1, w - 2, h - 2, S.z(12));
    if (on) color(cr, pressed() ? T.accent_press : T.accent);
    else    color(cr, T.text, pressed() ? 0.16 : hovered() ? 0.11 : 0.07);
    cr->fill();
    const uint32_t ink = on ? T.on_accent : T.text;
    const int fh = lineH(*this, f12());
    const double cy = std::round((h - fh) / 2.0) - S.z(2);
    icon(cr, *this, c_.glyph, w / 2.0, cy, S.icon(), ink);
    auto l = layout(*this, tr(c_.name), f12(), w - S.z(6));
    wd::draw(cr, l, std::round((w - layoutW(l)) / 2.0), cy + S.icon() / 2.0 + S.z(4), ink, on ? 1.0 : 0.8);
  }

private:
  Chip c_;
  std::function<void()> close_;
};

bool setting(uint8_t which) { return wadaDeskSetting(which) != 0; }
void flip(uint8_t which) { wadaDeskSetSetting(which, setting(which) ? 0 : 1); }

}  // namespace

void controlCentre() {
  MainWindow* mw = win();
  if (!mw) return;
  auto* d = new Gtk::Dialog(tr("Control center"), *mw, true);
  Gtk::Box* box = d->get_content_area();
  box->set_spacing(S.sc(8));
  box->set_border_width(S.sc(12));
  d->signal_response().connect([d](int) {
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  auto close = [d] { d->response(Gtk::RESPONSE_CLOSE); };

  std::vector<Chip> chips;
#if defined(WADA_GTK_ZERO)
  if (sysWifiAvailable())
    chips.push_back({UI_ICON_WIFI, "Wi-Fi", [] { return wadaZeroWifiOn(); },
                     [] { openSettings(SET_WIFI); }, SET_WIFI, true});
  if (sysBtAvailable() && wadaZeroBtPresent())
    chips.push_back({UI_ICON_BLUETOOTH, "BT", [] { return wadaZeroBtOn(); },
                     [] { openSettings(SET_BLUETOOTH); }, SET_BLUETOOTH, true});
#endif
  chips.push_back({UI_ICON_SATELLITE, "GPS", [] { return setting(WADA_DESK_SET_GPS); },
                   [] { flip(WADA_DESK_SET_GPS); }, SET_GPS});
  // ccThemeCb: Night and Day change places, high contrast kept.
  chips.push_back({UI_ICON_SUN, "Theme", [] { return wadaDeskSetting(WADA_DESK_SET_THEME_MODE) != 0; },
                   [] {
                     const uint32_t m = wadaDeskSetting(WADA_DESK_SET_THEME_MODE);
                     const bool day = m == 1 || m == 2, hc = m >= 2;
                     wadaDeskSetSetting(WADA_DESK_SET_THEME_MODE, hc ? (day ? 3 : 2) : (day ? 0 : 1));
                   },
                   SET_THEME});
  chips.push_back({UI_ICON_BELL, "Sound", [] { return setting(WADA_DESK_SET_SOUND); },
                   [] { flip(WADA_DESK_SET_SOUND); }, SET_SOUND});
  chips.push_back({UI_ICON_MOON, "DND", [] { return setting(WADA_DESK_SET_QUIET_NOW); },
                   [] { flip(WADA_DESK_SET_QUIET_NOW); }, SET_SOUND});

  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
  row->set_homogeneous(true);
  for (Chip& c : chips) row->pack_start(*Gtk::manage(new ChipTile(std::move(c), close)), true, true);
  box->pack_start(*row, false, false);
  box->pack_start(*label(tr("Hold or right-click a chip for its settings"), "sub", true), false, false);
  d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
  d->show_all();
}

}  // namespace wd
