// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): the look every screen shares (desk.h).
#include "desk.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>

#include "i18n.h"

namespace wd {

WadaDeskTheme T{};
Sizes S;

static int scaleIdx(int fscale) { return fscale >= 170 ? 2 : fscale >= 140 ? 1 : 0; }

int Sizes::sc(int px) const { return (int)std::lround((double)((px * fscale + 50) / 100) * zoom); }
int Sizes::z(int px) const { return (int)std::lround(px * zoom); }
int Sizes::f12() const { static const int v[3] = {12, 16, 20}; return z(v[scaleIdx(fscale)]); }
int Sizes::f14() const { static const int v[3] = {14, 20, 24}; return z(v[scaleIdx(fscale)]); }
int Sizes::f16() const { static const int v[3] = {16, 24, 28}; return z(v[scaleIdx(fscale)]); }
int Sizes::icon() const { return z(scaleIdx(fscale) == 2 ? 20 : 16); }

void initZoom(GdkScreen* screen) {
  if (const char* e = getenv("WADA_GTK_ZOOM")) {
    const double z = atof(e);
    if (z >= 0.5 && z <= 4.0) { S.zoom = z; return; }
  }
  GdkDisplay* d = screen ? gdk_screen_get_display(screen) : gdk_display_get_default();
  if (!d) return;
  GdkMonitor* m = gdk_display_get_primary_monitor(d);
  if (!m && gdk_display_get_n_monitors(d) > 0) m = gdk_display_get_monitor(d, 0);
  if (!m) return;
  GdkRectangle r;
  gdk_monitor_get_geometry(m, &r);
  // A TV or a big monitor is looked at from further away: a quarter bigger.
  S.zoom = r.height >= 1000 ? 1.25 : 1.0;
}

// ---- Colours ------------------------------------------------------------------
void color(const Cr& cr, uint32_t rgb, double alpha) {
  cr->set_source_rgba(((rgb >> 16) & 0xFF) / 255.0, ((rgb >> 8) & 0xFF) / 255.0, (rgb & 0xFF) / 255.0, alpha);
}
std::string hex(uint32_t rgb) {
  char b[8];
  snprintf(b, sizeof b, "#%06x", (unsigned)(rgb & 0xFFFFFF));
  return b;
}
std::string rgba(uint32_t rgb, double alpha) {
  char b[48];
  snprintf(b, sizeof b, "rgba(%u,%u,%u,%.3f)", (unsigned)((rgb >> 16) & 0xFF), (unsigned)((rgb >> 8) & 0xFF),
           (unsigned)(rgb & 0xFF), alpha);
  return b;
}

// ---- The style sheet ---------------------------------------------------------------
// GTK's own widgets (buttons, switches, entries, menus, scroll bars) in the theme's
// colours and the LVGL screens' shapes. It sits above the GTK theme (Adwaita), so
// every state a rule here sets is set here too.
static Glib::RefPtr<Gtk::CssProvider> s_css;

static std::string px(int v) { return std::to_string(v) + "px"; }

static std::string buildCss() {
  const std::string bg = hex(T.bg), panel = hex(T.panel), raised = hex(T.raised), text = hex(T.text),
                    sub = hex(T.sub), ter = hex(T.tertiary), border = hex(T.border), control = hex(T.control),
                    ctlp = hex(T.control_pressed), ctld = hex(T.control_disabled), accent = hex(T.accent),
                    accp = hex(T.accent_press), onacc = hex(T.on_accent), accb = hex(T.accent_border),
                    field = hex(T.field), track = hex(T.track),
                    danger = hex(T.danger), warn = hex(T.warn), ok = hex(T.ok), glow = hex(T.glow);
  const std::string edge = px(T.high_contrast ? 2 : 1);
  const std::string edge_col = T.high_contrast ? text : border;
  const double gop = T.day ? 165 / 255.0 : 150 / 255.0;
  const uint32_t gtop = T.day ? 0xFFFFFFu : mix(T.panel, 0xFFFFFFu, 40);
  std::string c;
  c.reserve(9000);
  c += "window, dialog, tooltip, popover, menu { font-family: Montserrat; font-weight: 500; font-size: " +
       px(S.f12()) + "; }\n";
  c += "* { text-shadow: none; -gtk-icon-shadow: none; outline-color: " + rgba(T.accent, 0.8) + "; }\n";
  c += "label { color: inherit; }\n";
  c += "window, dialog, messagedialog, .background { background-color: " + raised + "; color: " + text + "; }\n";
  c += "window.wd-main, window.wd-main.background { background-color: " + bg + "; }\n";
  c += "dialog .dialog-action-area, messagedialog .dialog-action-box { margin: 6px; }\n";
  // Text
  c += ".semi { font-weight: 600; }\n";
  c += ".bold { font-weight: 700; }\n";
  c += ".sub { color: " + sub + "; }\n";
  c += ".ter { color: " + ter + "; }\n";
  c += ".warn { color: " + warn + "; }\n";
  c += ".danger { color: " + danger + "; }\n";
  c += ".okc { color: " + ok + "; }\n";
  c += ".glow { color: " + glow + "; }\n";
  c += ".acc { color: " + accent + "; }\n";
  c += ".f14 { font-size: " + px(S.f14()) + "; }\n";
  c += ".f16 { font-size: " + px(S.f16()) + "; }\n";
  c += ".title { font-size: " + px(S.f16()) + "; font-weight: 600; }\n";
  c += ".section { color: " + ter + "; font-weight: 600; letter-spacing: 1px; }\n";
  c += ".icon { font-family: lucide; font-weight: 400; font-size: " + px(S.icon()) + "; }\n";
  c += ".icon.big { font-size: " + px(S.z(24)) + "; }\n";
  // Buttons: the control fill, soft corners (styleButton)
  c += "button { background-image: none; background-color: " + control + "; color: " + text +
       "; border: 1px solid transparent; border-radius: " + px(S.sc(8)) +
       "; box-shadow: none; padding: " + px(S.z(4)) + " " + px(S.z(12)) +
       "; min-height: 0; min-width: 0; outline-offset: -2px; -gtk-outline-radius: " + px(S.sc(8)) + "; }\n";
  c += "button:hover { background-color: mix(" + control + ", " + text + ", 0.08); }\n";
  c += "button:active, button:checked { background-color: " + ctlp + "; }\n";
  c += "button:disabled { background-color: " + ctld + "; color: " + ter + "; }\n";
  if (T.high_contrast) c += "button { border: 2px solid " + text + "; }\n";
  c += "button.flat { background-color: transparent; border-color: transparent; }\n";
  c += "button.flat:hover { background-color: " + rgba(T.text, 0.08) + "; }\n";
  c += "button.flat:active, button.flat:checked { background-color: " + control + "; }\n";
  c += "button.circle { border-radius: 999px; padding: " + px(S.z(4)) + "; -gtk-outline-radius: 999px; }\n";
  c += "button.accent, button.suggested-action { background-color: " + accent + "; border-color: " + accent +
       "; color: " + onacc + "; }\n";
  c += "button.accent:hover, button.suggested-action:hover { background-color: mix(" + accent + ", " + onacc +
       ", 0.1); }\n";
  c += "button.accent:active, button.suggested-action:active { background-color: " + accp + "; }\n";
  c += "button.accent:disabled { background-color: " + ctld + "; border-color: " + ctld + "; color: " + ter + "; }\n";
  c += "button.destructive-action { background-color: " + control + "; color: " + danger + "; }\n";
  c += "button.destructive-action:hover { background-color: mix(" + control + ", " + danger + ", 0.15); }\n";
  // Settings' buttons (setButton): the page's one main action in the glow, its ink on it
  // (stylePrimary: with Neon or the rainbow the glow runs into the people's hue, and
  // Neon adds a halo; no edge, even in high contrast), and one in red letters (styleDanger).
  {
    const std::string onglow = hex(T.on_glow);
    const bool grad = T.neon || T.rainbow;
    auto fill = [&](const std::string& from) {
      return grad ? "background-color: " + from + "; background-image: linear-gradient(to right, " + from + ", " +
                        hex(T.hue[HUE_PEOPLE]) + ");"
                  : "background-color: " + from + ";";
    };
    c += "button.primary { " + fill(glow) + " border-color: transparent; color: " + onglow + "; }\n";
    if (T.neon) c += "button.primary { box-shadow: 0 0 0 2px " + rgba(T.glow, 70 / 255.0) + "; }\n";
    c += "button.primary:hover { " + fill("mix(" + glow + ", " + onglow + ", 0.08)") + " }\n";
    c += "button.primary:active { " + fill(accp) + " }\n";
    c += "button.dangerbtn { color: " + hex(T.danger_text) + "; }\n";
    // The Store's Update and Remove (the status colours, white ink).
    c += "button.info { background-color: " + hex(T.info) + "; border-color: transparent; color: #ffffff; }\n";
    c += "button.info:hover { background-color: mix(" + hex(T.info) + ", #ffffff, 0.1); }\n";
    c += "button.dangerfill { background-color: " + danger + "; border-color: transparent; color: #ffffff; }\n";
    c += "button.dangerfill:hover { background-color: mix(" + danger + ", #ffffff, 0.1); }\n";
  }
  // The headers' chips (chatsBuildHeader): raised pills in semibold
  c += "button.chip { border-radius: 999px; padding: 0 " + px(S.sc(8)) + "; min-height: " + px(S.sc(22)) +
       "; background-color: " + raised + "; color: " + text + "; font-weight: 600; -gtk-outline-radius: 999px; }\n";
  c += "button.chip.dim { color: " + sub + "; }\n";
  c += "button.chip:hover { background-color: mix(" + raised + ", " + text + ", 0.08); }\n";
  c += "button.chip.on, button.chip:checked { background-color: " + accent + "; color: " + onacc + "; }\n";
  c += "button.hdr { background-color: transparent; border-color: transparent; border-radius: 999px; color: " +
       sub + "; padding: 0; min-width: " + px(S.sc(24)) + "; min-height: " + px(S.sc(24)) +
       "; -gtk-outline-radius: 999px; }\n";
  c += "button.hdr:hover, button.hdr:active, button.hdr:checked { background-color: " + control + "; }\n";
  // Settings' tiles (setTileStyle): the control fill in a thin edge; the picked one
  // in the glow, its edge twice as thick
  const std::string picked = hex(mix(T.control, T.glow, 46));
  c += "button.tile { background-image: none; background-color: " + control + "; color: " + text +
       "; border: 1px solid " + border + "; border-radius: " + px(S.sc(8)) + "; box-shadow: none; padding: 0 " +
       px(S.sc(4)) + "; -gtk-outline-radius: " + px(S.sc(8)) + "; }\n";
  c += "button.tile:hover { background-color: mix(" + control + ", " + text + ", 0.06); }\n";
  c += "button.tile:active { background-color: " + ctlp + "; }\n";
  c += "button.tile.picked { background-color: " + picked + "; border: 2px solid " + glow + "; }\n";
  c += "button.tile:disabled { background-color: " + control + "; color: " + text + "; opacity: 0.4; }\n";
  c += "button.tile.picked:disabled { background-color: " + picked + "; }\n";
  c += "button.tight { padding: 0; }\n";
  c += "button.act { padding: 0 " + px(S.sc(10)) + "; }\n";
  // Switches
  c += "switch { background-image: none; background-color: " + track + "; border: 1px solid " +
       (T.high_contrast ? text : border) + "; border-radius: 999px; box-shadow: none; color: transparent; "
       "font-size: 1px; min-width: " + px(S.z(40)) + "; }\n";
  c += "switch:checked { background-color: " + accent + "; border-color: " + accent + "; }\n";
  c += "switch slider { background-image: none; background-color: " + std::string(T.day ? "#ffffff" : "#e8edf0") +
       "; border: 1px solid " + rgba(0, 0.15) + "; border-radius: 999px; box-shadow: none; min-width: " +
       px(S.z(20)) + "; min-height: " + px(S.z(20)) + "; margin: 1px; }\n";
  c += "switch:checked slider { background-color: " + onacc + "; }\n";
  c += "switch:disabled { opacity: 0.45; }\n";
  // Fields
  c += "entry { background-image: none; background-color: " + field + "; color: " + text + "; border: " + edge +
       " solid " + edge_col + "; border-radius: " + px(S.sc(8)) + "; box-shadow: none; caret-color: " + accent +
       "; padding: " + px(S.z(4)) + " " + px(S.z(8)) + "; min-height: " + px(S.sc(26)) + "; }\n";
  c += "entry:focus { border-color: " + accb + "; }\n";
  c += "entry image { color: " + sub + "; }\n";
  c += "selection, entry selection, textview text selection, label selection { background-color: " + accent +
       "; color: " + onacc + "; }\n";
  c += "textview, textview text { background-color: transparent; color: " + text + "; caret-color: " + accent +
       "; }\n";
  c += ".composer { background-color: " + field + "; border: " + edge + " solid " + accb +
       "; border-radius: " + px(S.sc(18)) + "; padding: " + px(S.z(4)) + " " + px(S.z(12)) + "; }\n";
  c += ".composer-hint { color: " + ter + "; }\n";
  // Popups: solid, raised (LVGL's sheets and menus never let the background through)
  c += "popover { background-color: " + raised + "; color: " + text + "; border: " + edge + " solid " + edge_col +
       "; border-radius: " + px(S.sc(10)) + "; box-shadow: none; padding: " + px(S.z(6)) + "; }\n";
  c += "menu, .menu, .context-menu { background-color: " + raised + "; color: " + text + "; border: " + edge +
       " solid " + edge_col + "; padding: " + px(S.z(4)) + " 0; }\n";
  c += "menuitem { padding: " + px(S.z(6)) + " " + px(S.z(14)) + "; color: " + text + "; }\n";
  c += "menuitem:hover { background-color: " + control + "; color: " + text + "; }\n";
  c += "menuitem:disabled { color: " + ter + "; }\n";
  c += "menu separator { background-color: " + border + "; margin: " + px(S.z(4)) + " 0; min-height: 1px; }\n";
  // Dropdowns (lv_dropdown as themeStylesBuild has it): the field's ground in an edge,
  // the list on the control fill with the picked option in the accent's surface. The
  // Send advert page's (styleDropdown) sit on the panel, the picked option in the accent.
  c += "button.dd { background-color: " + field + "; color: " + text + "; border: " + edge + " solid " + edge_col +
       "; border-radius: " + px(S.sc(9)) + "; padding: 0 " + px(S.sc(10)) + "; -gtk-outline-radius: " +
       px(S.sc(9)) + "; }\n";
  c += "button.dd:hover { background-color: mix(" + field + ", " + text + ", 0.06); }\n";
  c += "button.dd:active { background-color: " + ctlp + "; }\n";
  c += "button.dd.onpanel { background-color: " + panel + "; border-color: " + border + "; }\n";
  c += "button.dd.onpanel:hover { background-color: mix(" + panel + ", " + text + ", 0.06); }\n";
  c += "button.dd:focus, button.dd.onpanel:focus, button.dd.open { border-color: " + accb + "; }\n";
  c += ".ddlist { background-color: " + control + "; color: " + text + "; border: " + edge + " solid " + edge_col +
       "; border-radius: " + px(S.sc(9)) + "; padding: " + px(S.z(4)) + " 0; }\n";
  c += ".ddlist.onpanel { background-color: " + panel + "; }\n";
  c += ".ddlist row { padding: " + px(S.z(6)) + " " + px(S.z(14)) + "; background-color: transparent; color: " +
       text + "; outline-style: none; box-shadow: none; }\n";
  c += ".ddlist row:hover { background-color: " + ctlp + "; }\n";
  c += ".ddlist row:focus { outline-style: none; box-shadow: inset 0 0 0 2px " + accb + "; }\n";
  c += ".ddlist row.picked, .ddlist row.picked:hover { background-color: " +
       (T.high_contrast ? accent : hex(T.accent_surface)) + "; color: " + (T.high_contrast ? onacc : glow) + "; }\n";
  c += ".ddlist.onpanel row.picked, .ddlist.onpanel row.picked:hover { background-color: " + accent +
       "; color: " + onacc + "; }\n";
  c += "check, radio { background-image: none; background-color: " + field + "; border: 1px solid " + border +
       "; color: " + onacc + "; box-shadow: none; }\n";
  c += "check:checked, radio:checked { background-color: " + accent + "; border-color: " + accent + "; }\n";
  c += "tooltip, tooltip.background { background-color: " + raised + "; border: 1px solid " + border +
       "; border-radius: " + px(S.z(6)) + "; box-shadow: none; }\n";
  c += "tooltip * { color: " + text + "; }\n";
  // A screen's list and the divider beside it (Split): a hairline in a handle wide enough
  // to take hold of; and the list as it slides over a narrow window.
  c += "paned.horizontal > separator.wide { min-width: " + px(S.z(9)) + "; margin: 0; padding: 0; border: none; "
       "background-color: transparent; background-image: linear-gradient(" + border + ", " + border +
       "); background-size: 1px 100%; background-position: center; background-repeat: no-repeat; }\n";
  c += ".scrim { background-color: rgba(0, 0, 0, 0.45); }\n";
  c += ".drawer { background-color: " + bg + "; border-right: 1px solid " + border + "; }\n";
  c += "separator { background-color: " + border + "; min-width: 1px; min-height: 1px; }\n";
  // Scroll bars: a thin rail (settingsLandingTrackCb)
  c += "scrollbar, scrollbar.overlay-indicator, scrollbar trough { background-color: transparent; "
       "background-image: none; border: none; box-shadow: none; }\n";
  c += "scrollbar slider { background-color: " + rgba(T.high_contrast ? T.text : T.sub, 0.55) +
       "; border: none; border-radius: 999px; min-width: " + px(S.z(4)) + "; min-height: " + px(S.z(4)) +
       "; margin: 2px; }\n";
  c += "scrollbar slider:hover, scrollbar slider:active { background-color: " + sub + "; }\n";
  c += "scrolledwindow undershoot, scrolledwindow overshoot { background-image: none; background-color: "
       "transparent; box-shadow: none; }\n";
  c += "scrolledwindow, viewport, stack, list { background-color: transparent; }\n";
  // Lists: rows are transparent, the Painted rows draw themselves
  c += "list, list row, row { background-color: transparent; background-image: none; border: none; "
       "box-shadow: none; padding: 0; margin: 0; }\n";
  c += "list row:hover, list row:active, list row:selected, row:hover, row:selected { background-color: "
       "transparent; }\n";
  c += "row:focus { outline-style: solid; outline-width: 2px; outline-offset: -2px; outline-color: " +
       rgba(T.accent, 0.8) + "; -gtk-outline-radius: " + px(S.sc(10)) + "; }\n";
  // Cards (styleCard, styleGlass)
  c += ".card { background-color: " + panel + "; border: " + edge + " solid " + edge_col + "; border-radius: " +
       px(S.sc(12)) + "; }\n";
  if (T.glass && !T.high_contrast)
    c += ".card { background-color: transparent; border-color: transparent; border-width: 0; background-image: "
         "linear-gradient(to bottom, " + rgba(gtop, gop) + ", " + rgba(T.panel, gop) + " 59%, " +
         rgba(T.panel, gop) + "); }\n";
  // The map's button column (styleButton over the map: the control, see-through) and
  // its zoom slider (the track, the accent's bar and knob)
  c += "button.mapbtn { background-color: " + rgba(T.control, 0.7) + "; color: " + text + "; font-size: " +
       px(S.f16()) + "; border-radius: " + px(S.sc(9)) + "; padding: 0; min-width: " + px(S.sc(32)) +
       "; min-height: " + px(S.sc(28)) + "; -gtk-outline-radius: " + px(S.sc(9)) + "; }\n";
  c += "button.mapbtn:hover { background-color: " + rgba(mix(T.control, T.text, 20), 0.8) + "; }\n";
  c += "button.mapbtn .icon { font-size: " + px(S.f16()) + "; }\n";
  c += "button.mapbtn:active { background-color: " + rgba(T.control_pressed, 0.9) + "; }\n";
  c += "button.mapbtn.on { background-color: " + accent + "; color: " + onacc + "; }\n";
  c += "button.mapbtn.on:hover { background-color: mix(" + accent + ", " + onacc + ", 0.1); }\n";
  // The route replay's banner over the map (showRouteHud)
  c += "box.routehud { background-color: " + rgba(T.panel, 0.9) + "; border: 1px solid " + rgba(T.accent, 0.5) +
       "; border-radius: " + px(S.sc(12)) + "; padding: " + px(S.sc(4)) + " " + px(S.sc(4)) + " " + px(S.sc(4)) +
       " " + px(S.sc(8)) + "; }\n";
  c += "scale.mapzoom { padding: " + px(S.z(6)) + " 0; }\n";
  c += "scale.mapzoom trough { background-image: none; background-color: " + rgba(T.track, 0.8) +
       "; border: none; border-radius: 999px; box-shadow: none; min-height: " + px(S.z(8)) + "; }\n";
  c += "scale.mapzoom highlight { background-image: none; background-color: " + accent +
       "; border: none; border-radius: 999px; }\n";
  c += "scale.mapzoom slider { background-image: none; background-color: " + accent +
       "; border: none; border-radius: 999px; box-shadow: none; min-width: " + px(S.z(20)) + "; min-height: " +
       px(S.z(20)) + "; margin: -" + px(S.z(6)) + "; }\n";
  c += "scale.mapzoom slider:hover { background-color: mix(" + accent + ", " + onacc + ", 0.1); }\n";
  // Toasts
  c += ".toast { background-color: " + raised + "; border: " + edge + " solid " + edge_col +
       "; border-radius: 999px; padding: " + px(S.z(8)) + " " + px(S.z(18)) + "; margin-bottom: " +
       px(S.z(60)) + "; }\n";
  c += ".toast label { color: " + text + "; font-weight: 600; }\n";
  c += ".toast.alert { border-color: " + warn + "; }\n";
  return c;
}

void refresh() {
  wadaDeskTheme(T);
  S.fscale = T.ui_scale >= 2 ? 170 : T.ui_scale == 1 ? 140 : 100;
  auto screen = Gdk::Screen::get_default();
  if (!screen) return;
  if (!s_css) {
    s_css = Gtk::CssProvider::create();
    Gtk::StyleContext::add_provider_for_screen(screen, s_css, GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    s_css->signal_parsing_error().connect([](const Glib::RefPtr<const Gtk::CssSection>& sec, const Glib::Error& e) {
      fprintf(stderr, "[gtk] css line %u: %s\n", sec ? sec->get_start_line() + 1 : 0, e.what().c_str());
    });
  }
  auto settings = Gtk::Settings::get_default();
  if (settings) settings->property_gtk_application_prefer_dark_theme() = !T.day;
  try {
    s_css->load_from_data(buildCss());
  } catch (const Glib::Error& e) {
    fprintf(stderr, "[gtk] css: %s\n", e.what().c_str());
  }
}

// ---- Fonts --------------------------------------------------------------------
Font font(int px_, int weight) {
  Font fd;
  fd.set_family("Montserrat");
  fd.set_weight((Pango::Weight)weight);
  fd.set_absolute_size(std::max(1, px_) * PANGO_SCALE);
  return fd;
}
Font iconFont(int px_) {
  Font fd;
  fd.set_family("lucide");
  fd.set_absolute_size(std::max(1, px_) * PANGO_SCALE);
  return fd;
}

// ---- Text ---------------------------------------------------------------------
std::string utf8(const char* s) {
  if (!s) return std::string();
  if (g_utf8_validate(s, -1, nullptr)) return s;
  gchar* v = g_utf8_make_valid(s, -1);
  std::string out = v ? v : "";
  g_free(v);
  return out;
}
std::string esc(const std::string& s) { return Glib::Markup::escape_text(s); }
std::string upper(const std::string& s) { return Glib::ustring(s).uppercase(); }
std::string tr(const char* en) { return utf8(TR(en)); }

static std::string oneLine(const std::string& s) {
  std::string o = s;
  for (char& ch : o)
    if (ch == '\n' || ch == '\r' || ch == '\t') ch = ' ';
  return o;
}

Layout layout(Gtk::Widget& w, const std::string& text, const Font& fd, int width, int lines, bool markup) {
  Layout l = w.create_pango_layout("");
  l->set_font_description(fd);
  const std::string t = lines == 1 ? oneLine(text) : text;
  if (markup) l->set_markup(t);
  else        l->set_text(t);
  if (width >= 0) {
    l->set_width(std::max(1, width) * PANGO_SCALE);
    if (lines == 1) {
      l->set_ellipsize(Pango::ELLIPSIZE_END);
    } else {
      l->set_wrap(Pango::WRAP_WORD_CHAR);
      if (lines > 1) {
        l->set_ellipsize(Pango::ELLIPSIZE_END);
        l->set_height(-lines);
      }
    }
  }
  return l;
}

static std::map<std::string, std::pair<int, int>> s_metrics;   // font -> line height, ascent

static const std::pair<int, int>& metrics(Gtk::Widget& w, const Font& fd) {
  const std::string key = fd.to_string();
  auto it = s_metrics.find(key);
  if (it != s_metrics.end()) return it->second;
  Layout l = w.create_pango_layout("Ag");
  l->set_font_description(fd);
  Pango::Rectangle ink, logical;
  l->get_pixel_extents(ink, logical);
  const int base = l->get_baseline() / PANGO_SCALE;
  return s_metrics[key] = {logical.get_height(), base};
}
int lineH(Gtk::Widget& w, const Font& fd) { return metrics(w, fd).first; }
int ascent(Gtk::Widget& w, const Font& fd) { return metrics(w, fd).second; }
int textW(Gtk::Widget& w, const std::string& text, const Font& fd) {
  Layout l = w.create_pango_layout(oneLine(text));
  l->set_font_description(fd);
  int tw = 0, th = 0;
  l->get_pixel_size(tw, th);
  return tw;
}
int layoutW(const Layout& l) {
  int tw = 0, th = 0;
  l->get_pixel_size(tw, th);
  return tw;
}
int layoutH(const Layout& l) {
  int tw = 0, th = 0;
  l->get_pixel_size(tw, th);
  return th;
}
void draw(const Cr& cr, const Layout& l, double x, double y, uint32_t rgb, double alpha) {
  color(cr, rgb, alpha);
  cr->move_to(x, y);
  l->show_in_cairo_context(cr);
}
void icon(const Cr& cr, Gtk::Widget& w, const char* glyph, double cx, double cy, int px_, uint32_t rgb,
          double alpha) {
  if (!glyph || !*glyph) return;
  Layout l = w.create_pango_layout(glyph);
  l->set_font_description(iconFont(px_));
  Pango::Rectangle ink, logical;
  l->get_pixel_extents(ink, logical);
  // Centred on the glyph's own box: the icon font's line box sits low.
  const double x = cx - ink.get_x() - ink.get_width() / 2.0;
  const double y = cy - ink.get_y() - ink.get_height() / 2.0;
  draw(cr, l, std::round(x), std::round(y), rgb, alpha);
}

// ---- Shapes -------------------------------------------------------------------
void rrect(const Cr& cr, double x, double y, double w, double h, double r) {
  r = std::max(0.0, std::min(r, std::min(w, h) / 2));
  cr->begin_new_sub_path();
  cr->arc(x + w - r, y + r, r, -M_PI / 2, 0);
  cr->arc(x + w - r, y + h - r, r, 0, M_PI / 2);
  cr->arc(x + r, y + h - r, r, M_PI / 2, M_PI);
  cr->arc(x + r, y + r, r, M_PI, 3 * M_PI / 2);
  cr->close_path();
}

void card(const Cr& cr, double x, double y, double w, double h, double r, bool pressed) {
  if (pressed) {
    rrect(cr, x, y, w, h, r);
    color(cr, T.control);
    cr->fill();
    return;
  }
  if (T.glass && !T.high_contrast) {
    const double op = T.day ? 165 / 255.0 : 150 / 255.0;
    const uint32_t top = T.day ? 0xFFFFFFu : mix(T.panel, 0xFFFFFFu, 40);
    auto g = Cairo::LinearGradient::create(0, y, 0, y + h);
    auto stop = [&](double at, uint32_t c) {
      g->add_color_stop_rgba(at, ((c >> 16) & 0xFF) / 255.0, ((c >> 8) & 0xFF) / 255.0, (c & 0xFF) / 255.0, op);
    };
    stop(0, top);
    stop(150 / 255.0, T.panel);
    stop(1, T.panel);
    rrect(cr, x, y, w, h, r);
    cr->set_source(g);
    cr->fill();
    return;
  }
  const double e = T.high_contrast ? 2 : 1;
  rrect(cr, x, y, w, h, r);
  color(cr, T.panel);
  cr->fill();
  rrect(cr, x + e / 2, y + e / 2, w - e, h - e, std::max(0.0, r - e / 2));
  color(cr, T.high_contrast ? T.text : T.border);
  cr->set_line_width(e);
  cr->stroke();
}

void tile(const Cr& cr, double x, double y, double size, double r, uint32_t hue) {
  if (!T.high_contrast) {
    rrect(cr, x, y, size, size, r);
    color(cr, hue, std::max(36, (int)T.tint) / 255.0);
    cr->fill();
  }
  if (T.neon) {
    rrect(cr, x + 0.5, y + 0.5, size - 1, size - 1, r);
    color(cr, hue, 190 / 255.0);
    cr->set_line_width(1);
    cr->stroke();
  }
}

void avatar(const Cr& cr, Gtk::Widget& w, const WadaDeskAvatar& a, double x, double y, double size) {
  const int sz = (int)std::lround(size);
  const double r = (a.initials || !a.square) ? size / 2 : std::round((sz * 7 + 13) / 26);
  rrect(cr, x, y, size, size, r);
  color(cr, a.bg);
  cr->fill();
  if (a.edge_on && !a.initials) {
    rrect(cr, x + 0.5, y + 0.5, size - 1, size - 1, std::max(0.0, r - 0.5));
    color(cr, a.edge, 115 / 255.0);
    cr->set_line_width(1);
    cr->stroke();
  }
  const double cx = x + size / 2, cy = y + size / 2;
  if (a.emoji[0]) {
    Font fd = a.emoji_text ? font((int)std::lround(size * 0.55), SEMI) : font((int)std::lround(size * 0.56));
    Layout l = layout(w, utf8(a.emoji), fd);
    Pango::Rectangle ink, logical;
    l->get_pixel_extents(ink, logical);
    draw(cr, l, std::round(cx - logical.get_x() - logical.get_width() / 2.0),
         std::round(cy - logical.get_y() - logical.get_height() / 2.0), a.emoji_text ? a.emoji_ink : a.ink);
    return;
  }
  if (a.initials) {
    // avatarApplyLook: the biggest of three fonts the letters fit in at three quarters.
    const std::string ini = utf8(a.letters);
    const Font steps[3] = {f16(MED), f14(SEMI), f12(SEMI)};
    int from = sz >= S.z(36) ? 0 : sz >= S.z(26) ? 1 : 2;
    Font fd = steps[from];
    for (int i = from; i < 3; ++i) {
      fd = steps[i];
      if (textW(w, ini, fd) <= sz * 3 / 4) break;
    }
    Layout l = layout(w, ini, fd);
    Pango::Rectangle ink, logical;
    l->get_pixel_extents(ink, logical);
    draw(cr, l, std::round(cx - logical.get_width() / 2.0), std::round(cy - logical.get_height() / 2.0), a.ink);
    return;
  }
  // glyphDrawCb: up to five lit cells of a 3x3 grid joined by lines, the rest as dots.
  const uint32_t code = a.code;
  if (!code) return;
  const int step = (sz * 5 + 13) / 26;
  auto px_ = [&](int c) { return cx + (c % 3 - 1) * step; };
  auto py_ = [&](int c) { return cy + (c / 3 - 1) * step; };
  const int count = (int)(code & 7u);
  const bool star = (code & 8u) != 0;
  int cells[5] = {0, 0, 0, 0, 0};
  unsigned lit = 0;
  for (int k = 0; k < count && k < 5; ++k) {
    cells[k] = (int)((code >> (4 + 4 * k)) & 0xFu) % 9;
    lit |= 1u << cells[k];
  }
  const double r_on = std::max(1, (sz * 17 + 130) / 260), r_off = std::max(1, sz / 26);
  color(cr, a.off);
  for (int c = 0; c < 9; ++c) {
    if (lit & (1u << c)) continue;
    cr->begin_new_sub_path();
    cr->arc(px_(c), py_(c), r_off, 0, 2 * M_PI);
  }
  cr->fill();
  color(cr, a.ink, 190 / 255.0);
  cr->set_line_width(std::max(1, (sz + 13) / 26));
  cr->set_line_cap(Cairo::LINE_CAP_ROUND);
  auto line = [&](int c1, int c2) {
    cr->move_to(px_(c1), py_(c1));
    cr->line_to(px_(c2), py_(c2));
    cr->stroke();
  };
  const int n = std::min(count, 5);
  for (int k = 1; k < n; ++k) {
    if (star && cells[k] == 4) continue;
    line(star ? 4 : cells[k - 1], cells[k]);
  }
  if (star && n > 0 && cells[0] != 4) line(4, cells[0]);
  color(cr, a.ink);
  for (int k = 0; k < n; ++k) {
    cr->begin_new_sub_path();
    cr->arc(px_(cells[k]), py_(cells[k]), r_on, 0, 2 * M_PI);
  }
  cr->fill();
}

double pill(const Cr& cr, Gtk::Widget& w, const std::string& text, double right, double cy, uint32_t bg,
            uint32_t fg) {
  // makeCountPill: 16 px high, at least as wide, 4 px either side of the 11 px figures.
  const int h = S.z(16);
  Layout l = layout(w, text, font(S.z(11), BOLD));
  Pango::Rectangle ink, logical;
  l->get_pixel_extents(ink, logical);
  const double pw = std::max<double>(h, logical.get_width() + 2 * S.z(4));
  const double x = right - pw, y = std::round(cy - h / 2.0);
  rrect(cr, x, y, pw, h, h / 2.0);
  color(cr, bg);
  cr->fill();
  draw(cr, l, std::round(x + (pw - logical.get_width()) / 2.0), std::round(y + (h - logical.get_height()) / 2.0), fg);
  return pw;
}

// ---- Painted ------------------------------------------------------------------
Painted::Painted() {
  add_events(Gdk::ENTER_NOTIFY_MASK | Gdk::LEAVE_NOTIFY_MASK | Gdk::BUTTON_PRESS_MASK | Gdk::BUTTON_RELEASE_MASK |
             Gdk::BUTTON1_MOTION_MASK | Gdk::KEY_PRESS_MASK);
  set_hexpand(true);
}

static bool s_dragScrolled = false;   // the press now down scrolled: its release is no click
static Painted* s_pressed = nullptr;  // the Painted the press now down began on

Painted::~Painted() {
  holdCancel();
  if (s_pressed == this) s_pressed = nullptr;
}

// ---- dragScroll ---------------------------------------------------------------

namespace {
struct DragScroll {
  Glib::RefPtr<Gtk::GestureDrag> drag;
  Glib::RefPtr<Gtk::Adjustment> h, v;
  Gtk::ScrolledWindow* sw = nullptr;
  std::function<void()> onDrag;
  bool active = false;
  double fromX = 0, fromY = 0, lastX = 0, lastY = 0, velX = 0, velY = 0;   // px per µs, the content's way
  gint64 lastT = 0;
  guint tick = 0;

  void stopFling() {
    if (tick) sw->remove_tick_callback(tick);
    tick = 0;
  }
  static double room(const Glib::RefPtr<Gtk::Adjustment>& a) {
    return a->get_upper() - a->get_page_size() - a->get_lower();
  }
  static bool set(const Glib::RefPtr<Gtk::Adjustment>& a, double to) {   // false: at an end
    const double lo = a->get_lower(), hi = a->get_upper() - a->get_page_size();
    a->set_value(std::clamp(to, lo, std::max(lo, hi)));
    return to > lo && to < hi;
  }
};
}

void dragScroll(Gtk::ScrolledWindow& sw, std::function<void()> onDrag) {
  if (auto* old = static_cast<DragScroll*>(g_object_get_data(G_OBJECT(sw.gobj()), "wada-drag-scroll"))) {
    old->onDrag = std::move(onDrag);
    return;
  }
  auto* d = new DragScroll();
  d->sw = &sw;
  d->h = sw.get_hadjustment();
  d->v = sw.get_vadjustment();
  d->onDrag = std::move(onDrag);
  if (Gtk::Widget* c = sw.get_child()) c->add_events(Gdk::BUTTON_PRESS_MASK | Gdk::BUTTON1_MOTION_MASK);
  d->drag = Gtk::GestureDrag::create(sw);
  d->drag->set_button(GDK_BUTTON_PRIMARY);
  // Ahead of what is in it, which takes the press for its click and hold; claimed
  // only once it scrolls, so until then they get every event.
  d->drag->set_propagation_phase(Gtk::PHASE_CAPTURE);
  d->drag->signal_drag_begin().connect([d](double x, double y) {
    d->stopFling();
    d->active = false;
    d->velX = d->velY = 0;
    d->lastX = x;
    d->lastY = y;
    d->lastT = g_get_monotonic_time();
    s_dragScrolled = false;
  });
  d->drag->signal_drag_update().connect([d](double dx, double dy) {
    const bool canH = DragScroll::room(d->h) > 0, canV = DragScroll::room(d->v) > 0;
    if (!d->active) {
      // Painted's hold slop, along a way it can scroll: a slider's or a list's
      // sideways drag stays theirs.
      const double slop = S.sc(10);
      const bool goV = canV && std::abs(dy) > slop && std::abs(dy) >= std::abs(dx);
      const bool goH = canH && std::abs(dx) > slop && std::abs(dx) > std::abs(dy);
      if (!goV && !goH) return;
      d->active = true;
      s_dragScrolled = true;
      if (s_pressed) s_pressed->cancelPress();
      // Theirs no longer: a button, a list row, does not click on the lift.
      d->drag->set_state(Gtk::EVENT_SEQUENCE_CLAIMED);
      d->fromX = d->h->get_value() + dx;   // no jump of the slop
      d->fromY = d->v->get_value() + dy;
      if (d->onDrag) d->onDrag();
    }
    double x0 = 0, y0 = 0;
    d->drag->get_start_point(x0, y0);
    const double x = x0 + dx, y = y0 + dy;
    const gint64 t = g_get_monotonic_time();
    if (t > d->lastT) {
      d->velX = 0.7 * ((d->lastX - x) / (t - d->lastT)) + 0.3 * d->velX;
      d->velY = 0.7 * ((d->lastY - y) / (t - d->lastT)) + 0.3 * d->velY;
    }
    d->lastX = x;
    d->lastY = y;
    d->lastT = t;
    if (canH) DragScroll::set(d->h, d->fromX - dx);
    if (canV) DragScroll::set(d->v, d->fromY - dy);
  });
  d->drag->signal_drag_end().connect([d](double, double) {
    if (!d->active) return;
    d->active = false;
    if (g_get_monotonic_time() - d->lastT > 80000) return;   // held still before the lift
    if (DragScroll::room(d->h) <= 0) d->velX = 0;
    if (DragScroll::room(d->v) <= 0) d->velY = 0;
    d->lastT = 0;
    d->tick = d->sw->add_tick_callback([d](const Glib::RefPtr<Gdk::FrameClock>& clock) {
      const gint64 t = clock->get_frame_time();
      if (d->lastT) {
        const double dt = (double)(t - d->lastT);
        if (d->velX && !DragScroll::set(d->h, d->h->get_value() + d->velX * dt)) d->velX = 0;
        if (d->velY && !DragScroll::set(d->v, d->v->get_value() + d->velY * dt)) d->velY = 0;
        const double k = std::exp(-dt / 325000.0);   // a phone's fling: 325 ms to lose 63%
        d->velX *= k;
        d->velY *= k;
      }
      d->lastT = t;
      if (std::hypot(d->velX, d->velY) * 1e6 < 20) {
        d->tick = 0;
        return false;
      }
      return true;
    });
  });
  g_object_set_data_full(G_OBJECT(sw.gobj()), "wada-drag-scroll", d, [](gpointer p) {
    auto* d = static_cast<DragScroll*>(p);
    d->tick = 0;   // the widget, and its tick callbacks, are going
    delete d;
  });
}

static bool hasTextView(GtkWidget* w) {
  if (GTK_IS_TEXT_VIEW(w)) return true;
  if (GTK_IS_BIN(w)) {
    GtkWidget* c = gtk_bin_get_child(GTK_BIN(w));
    return c && hasTextView(c);
  }
  return false;
}

void nativeScrolling() {
  static bool on = false;
  if (on) return;
  on = true;
  g_signal_add_emission_hook(
      g_signal_lookup("realize", GTK_TYPE_WIDGET), 0,
      +[](GSignalInvocationHint*, guint, const GValue* args, gpointer) -> gboolean {
        auto* o = static_cast<GObject*>(g_value_get_object(&args[0]));
        if (!GTK_IS_SCROLLED_WINDOW(o) || g_object_get_data(o, "wada-native-scroll")) return TRUE;
        g_object_set_data(o, "wada-native-scroll", GINT_TO_POINTER(1));
        auto* c = GTK_SCROLLED_WINDOW(o);
        GtkPolicyType hp, vp;
        gtk_scrolled_window_get_policy(c, &hp, &vp);
        auto bar = [](GtkPolicyType p) { return p == GTK_POLICY_NEVER ? p : GTK_POLICY_EXTERNAL; };
        gtk_scrolled_window_set_policy(c, bar(hp), bar(vp));
        GtkWidget* child = gtk_bin_get_child(GTK_BIN(c));
        if ((!child || !hasTextView(child)) && !g_object_get_data(o, "wada-drag-scroll")) dragScroll(*Glib::wrap(c));
        return TRUE;
      },
      nullptr, nullptr);
}

void Painted::cancelPress() {
  holdCancel();
  if (s_pressed == this) s_pressed = nullptr;
  press_ = held_ = false;
  queue_draw();
}

void Painted::holdCancel() {
  hold_.disconnect();
  if (holdEv_) gdk_event_free(holdEv_);
  holdEv_ = nullptr;
}

void Painted::setClickable(bool on) {
  clickable_ = on;
  set_can_focus(on);
}

bool Painted::on_draw(const Cr& cr) {
  const int w = get_allocated_width(), h = get_allocated_height();
  cr->save();
  paint(cr, w, h);
  cr->restore();
  if (clickable_ && has_focus()) {
    auto* top = dynamic_cast<Gtk::Window*>(get_toplevel());
    if (top && top->get_focus_visible()) {
      rrect(cr, 1, 1, w - 2, h - 2, S.sc(10));
      color(cr, T.accent, 0.8);
      cr->set_line_width(2);
      cr->stroke();
    }
  }
  return true;
}

Gtk::SizeRequestMode Painted::get_request_mode_vfunc() const { return Gtk::SIZE_REQUEST_HEIGHT_FOR_WIDTH; }

void Painted::get_preferred_width_vfunc(int& min, int& nat) const {
  const int w = const_cast<Painted*>(this)->widthWanted();
  min = nat = std::max(1, w);
}
void Painted::get_preferred_height_for_width_vfunc(int width, int& min, int& nat) const {
  min = nat = std::max(1, const_cast<Painted*>(this)->heightFor(width));
}
void Painted::get_preferred_height_vfunc(int& min, int& nat) const {
  auto* self = const_cast<Painted*>(this);
  int w = get_allocated_width();
  if (w <= 1) w = self->widthWanted();
  if (w <= 0) w = 400;
  min = nat = std::max(1, self->heightFor(w));
}
void Painted::get_preferred_width_for_height_vfunc(int, int& min, int& nat) const {
  get_preferred_width_vfunc(min, nat);
}

bool Painted::on_enter_notify_event(GdkEventCrossing* e) {
  if (e->detail != GDK_NOTIFY_INFERIOR) {
    hover_ = true;
    queue_draw();
  }
  return false;
}
bool Painted::on_leave_notify_event(GdkEventCrossing* e) {
  if (e->detail != GDK_NOTIFY_INFERIOR) {
    hover_ = false;
    press_ = false;
    holdCancel();
    queue_draw();
  }
  return false;
}
bool Painted::on_button_press_event(GdkEventButton* e) {
  if (e->type != GDK_BUTTON_PRESS) return clickable_;   // the 2nd and 3rd of a double click
  const bool menu = e->button == 3 || (e->button == 1 && (e->state & GDK_CONTROL_MASK));
  if (menu) {
    if (!on_menu) return false;
    auto fn = on_menu;
    fn(e);
    return true;
  }
  if (e->button != 1) return false;
  s_dragScrolled = false;
  s_pressed = this;
  press_ = true;
  held_ = false;
  queue_draw();
  if (clickable_ && get_can_focus()) grab_focus();
  holdCancel();
  // Held still as long as LVGL's long press: the menu, and no click. It opens on
  // the lift: a GTK menu popped mid-press takes that release and, coming over
  // half a second after its trigger, closes again (or activates an item).
  if (on_menu) {
    holdEv_ = gdk_event_copy((const GdkEvent*)e);
    hold_ = Glib::signal_timeout().connect(
        [this] {
          gdk_event_free(holdEv_);
          holdEv_ = nullptr;
          press_ = false;
          held_ = true;
          queue_draw();
          return false;
        },
        kHoldMs);
  }
  return clickable_ || on_menu;
}
bool Painted::on_motion_notify_event(GdkEventMotion* e) {
  if (holdEv_) {
    const double dx = e->x - holdEv_->button.x, dy = e->y - holdEv_->button.y;
    const double slop = S.sc(10);   // a finger's wobble; more is a drag or a scroll
    if (dx * dx + dy * dy > slop * slop) holdCancel();
  }
  return false;
}
bool Painted::on_button_release_event(GdkEventButton* e) {
  if (e->button != 1) return false;
  if (s_pressed == this) s_pressed = nullptr;
  holdCancel();
  if (held_) {
    held_ = false;
    if (on_menu) {
      auto fn = on_menu;
      fn(e);
    }
    return true;
  }
  const bool was = press_;
  press_ = false;
  queue_draw();
  if (s_dragScrolled) return true;   // the press scrolled its list: no click
  if (clickable_ && was && hover_ && on_click) {
    auto fn = on_click;
    fn();
    return true;
  }
  return clickable_;
}
bool Painted::on_key_press_event(GdkEventKey* e) {
  if (clickable_ && on_click &&
      (e->keyval == GDK_KEY_Return || e->keyval == GDK_KEY_KP_Enter || e->keyval == GDK_KEY_space)) {
    auto fn = on_click;
    fn();
    return true;
  }
  if (on_menu && (e->keyval == GDK_KEY_Menu || (e->keyval == GDK_KEY_F10 && (e->state & GDK_SHIFT_MASK)))) {
    auto fn = on_menu;
    fn(nullptr);
    return true;
  }
  return false;
}

// ---- Widgets ------------------------------------------------------------------
void addClass(Gtk::Widget& w, const char* cls) {
  if (!cls || !*cls) return;
  auto sc = w.get_style_context();
  std::string s(cls);
  size_t p = 0;
  while (p < s.size()) {
    size_t q = s.find(' ', p);
    if (q == std::string::npos) q = s.size();
    if (q > p) sc->add_class(s.substr(p, q - p));
    p = q + 1;
  }
}
void setClass(Gtk::Widget& w, const char* cls, bool on) {
  if (on) w.get_style_context()->add_class(cls);
  else    w.get_style_context()->remove_class(cls);
}

// GDK lets the pointer through a pass-through window only where no window inside it is, so
// a child with windows of its own (a drawing area; a revealer, which keeps its size hidden
// when it crossfades) would still take the clicks and the hover from what's under it: its
// windows let them through too.
static void passWindows(const Glib::RefPtr<Gdk::Window>& win) {
  win->set_pass_through(true);
  for (const auto& c : win->get_children()) passWindows(c);
}
void addPassThrough(Gtk::Overlay& ov, Gtk::Widget& child) {
  child.signal_realize().connect([&child] {
    if (child.get_has_window()) passWindows(child.get_window());
  });
  ov.add_overlay(child);
  ov.set_overlay_pass_through(child, true);
}

Gtk::Label* label(const std::string& text, const char* cls, bool wrap) {
  auto* l = Gtk::manage(new Gtk::Label(text));
  l->set_xalign(0);
  if (wrap) {
    l->set_line_wrap(true);
    l->set_line_wrap_mode(Pango::WRAP_WORD_CHAR);
    l->set_max_width_chars(1);   // wrap to the space given, not to a guess of its own
  }
  addClass(*l, cls);
  return l;
}
Gtk::Label* iconLabel(const char* glyph, const char* cls) {
  auto* l = Gtk::manage(new Gtk::Label(glyph ? glyph : ""));
  addClass(*l, "icon");
  addClass(*l, cls);
  return l;
}
Gtk::Button* iconButton(const char* glyph, const std::string& tip, const char* cls) {
  auto* b = Gtk::manage(new Gtk::Button());
  b->add(*iconLabel(glyph));
  addClass(*b, "circle");
  addClass(*b, cls);
  if (!tip.empty()) b->set_tooltip_text(tip);
  b->set_focus_on_click(false);
  return b;
}
static std::string chipMarkup(const char* glyph, const std::string& text) {
  std::string m;
  if (glyph && *glyph) m += std::string("<span font_family=\"lucide\" font_weight=\"normal\">") + glyph + "</span>";
  if (glyph && *glyph && !text.empty()) m += " ";
  m += esc(text);
  return m;
}
Gtk::Button* chip(const char* glyph, const std::string& text, const std::string& tip) {
  auto* b = Gtk::manage(new Gtk::Button());
  auto* l = Gtk::manage(new Gtk::Label());
  l->set_markup(chipMarkup(glyph, text));
  b->add(*l);
  addClass(*b, "chip");
  if (!tip.empty()) b->set_tooltip_text(tip);
  b->set_focus_on_click(false);
  b->set_valign(Gtk::ALIGN_CENTER);
  return b;
}
void setChipText(Gtk::Button* chip, const char* glyph, const std::string& text) {
  if (!chip) return;
  if (auto* l = dynamic_cast<Gtk::Label*>(chip->get_child())) l->set_markup(chipMarkup(glyph, text));
}

static void fillMenu(Gtk::Menu& menu, const std::vector<MenuItem>& items) {
  for (const MenuItem& it : items) {
    Gtk::MenuItem* mi = nullptr;
    if (it.separator) {
      mi = Gtk::manage(new Gtk::SeparatorMenuItem());
    } else if (it.radio >= 0 || it.check) {
      auto* cm = Gtk::manage(new Gtk::CheckMenuItem(it.text));
      cm->set_draw_as_radio(it.radio >= 0);
      cm->set_active(it.radio >= 0 ? it.radio == 1 : it.checked);
      mi = cm;
    } else if (it.markup) {
      mi = Gtk::manage(new Gtk::MenuItem());
      auto* l = Gtk::manage(new Gtk::Label());
      l->set_markup(it.text);
      l->set_xalign(0);
      mi->add(*l);
    } else {
      mi = Gtk::manage(new Gtk::MenuItem(it.text));
    }
    mi->set_sensitive(it.sensitive);
    if (!it.sub.empty()) {
      auto* sub = Gtk::manage(new Gtk::Menu());   // the item owns it from here
      fillMenu(*sub, it.sub);
      mi->set_submenu(*sub);
    } else if (it.fn) {
      auto fn = it.fn;
      mi->signal_activate().connect([fn] { later(fn); });
    }
    menu.append(*mi);
  }
}

void popupMenu(Gtk::Widget& at, const std::vector<MenuItem>& items, const GdkEvent* ev) {
  auto* menu = new Gtk::Menu();
  fillMenu(*menu, items);
  menu->show_all();
  menu->attach_to_widget(at);
  menu->signal_deactivate().connect([menu] { Glib::signal_idle().connect_once([menu] { delete menu; }); });
  if (ev) menu->popup_at_pointer(ev);
  else    menu->popup_at_widget(&at, Gdk::GRAVITY_SOUTH_EAST, Gdk::GRAVITY_NORTH_EAST, nullptr);
}

void confirm(Gtk::Window& parent, const std::string& text, const std::string& yes, bool destructive,
             std::function<void()> fn, bool focusYes) {
  auto* d = new Gtk::MessageDialog(parent, text, false, Gtk::MESSAGE_QUESTION, Gtk::BUTTONS_NONE, true);
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  Gtk::Widget* ok = d->add_button(yes, Gtk::RESPONSE_OK);
  if (ok) addClass(*ok, destructive ? "destructive-action" : "accent");
  d->set_default_response(focusYes ? Gtk::RESPONSE_OK : Gtk::RESPONSE_CANCEL);
  d->signal_response().connect([d, fn](int r) {
    d->hide();
    if (r == Gtk::RESPONSE_OK && fn) later(fn);
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show();
}

void later(std::function<void()> fn) {
  if (fn) Glib::signal_idle().connect_once(std::move(fn));
}

bool cmdKey(guint state) {
  const guint m = state & gtk_accelerator_get_default_mod_mask();
#if defined(__APPLE__)
  return m == GDK_CONTROL_MASK || m == GDK_META_MASK || m == GDK_MOD2_MASK || m == (GDK_META_MASK | GDK_MOD2_MASK);
#else
  return m == GDK_CONTROL_MASK;
#endif
}

}  // namespace wd
