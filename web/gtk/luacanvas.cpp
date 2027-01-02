// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): an installed Lua app, run as on the device. The app builds its
// LVGL page (LuaAppHost.cpp); while it is open LVGL draws again into the RGB565
// framebuffer, and this page shows the app's part of it, scaled to fit, and hands
// the mouse, the wheel and the keys back to LVGL's touch and CardKB input. The Web
// tile (the Reader, an LVGL page too) is shown the same way.
#include "pages.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "i18n.h"
#include "ui_icons.h"

namespace wd {
namespace {

class LuaCanvas : public Gtk::DrawingArea {
public:
  LuaCanvas() {
    add_events(Gdk::BUTTON_PRESS_MASK | Gdk::BUTTON_RELEASE_MASK | Gdk::POINTER_MOTION_MASK | Gdk::SCROLL_MASK |
               Gdk::SMOOTH_SCROLL_MASK);
    set_can_focus(true);
    set_hexpand(true);
    set_vexpand(true);
  }
  ~LuaCanvas() override { longUp_.disconnect(); }

  // A new frame, when the framebuffer moved since the last look.
  void poll() {
    const uint16_t* fb = nullptr;
    int fw = 0, x = 0, y = 0, w = 0, h = 0;
    const bool dirty = wadaDeskLuaFrame(&fb, &fw, &x, &y, &w, &h);
    const bool moved = x != rx_ || y != ry_ || w != rw_ || h != rh_;
    if (!fb || (!dirty && !moved && img_)) return;
    if (!dirty && !img_) return;   // nothing drawn yet: what is there is the hidden tabs
    rx_ = x;
    ry_ = y;
    rw_ = w;
    rh_ = h;
    if (!img_ || img_->get_width() != w || img_->get_height() != h)
      img_ = Cairo::ImageSurface::create(Cairo::FORMAT_RGB24, w, h);
    img_->flush();
    unsigned char* d = img_->get_data();
    const int stride = img_->get_stride();
    for (int j = 0; j < h; ++j) {
      const uint16_t* s = fb + (size_t)(y + j) * fw + x;
      uint32_t* o = (uint32_t*)(d + (size_t)j * stride);
      for (int i = 0; i < w; ++i) {
        const uint16_t p = s[i];
        const uint32_t r = (p >> 11) & 0x1F, g = (p >> 5) & 0x3F, b = p & 0x1F;
        o[i] = ((r << 3 | r >> 2) << 16) | ((g << 2 | g >> 4) << 8) | (b << 3 | b >> 2);
      }
    }
    img_->mark_dirty();
    queue_draw();
  }

protected:
  bool on_draw(const Cr& cr) override {
    const int w = get_allocated_width(), h = get_allocated_height();
    color(cr, T.bg);
    cr->paint();
    if (!img_) return true;
    fit(w, h);
    cr->save();
    cr->translate(ox_, oy_);
    cr->scale(scale_, scale_);
    cr->set_source(img_, 0, 0);
    // Sharp pixels when it is blown up; smooth when it is made smaller.
    auto pat = Cairo::RefPtr<Cairo::SurfacePattern>::cast_dynamic(cr->get_source());
    if (pat) pat->set_filter(scale_ >= 1.0 ? Cairo::FILTER_NEAREST : Cairo::FILTER_GOOD);
    cr->rectangle(0, 0, rw_, rh_);
    cr->fill();
    cr->restore();
    return true;
  }

  bool on_button_press_event(GdkEventButton* e) override {
    grab_focus();
    if (e->type != GDK_BUTTON_PRESS) return true;
    if (e->button == 3 && !down_) {   // a right click is a long press: held down past its time
      longUp_.disconnect();
      if (!longDown_) pointer(true, e->x, e->y);
      longDown_ = true;
      longAt_ = g_get_monotonic_time();
      return true;
    }
    if (e->button != 1) return true;
    longUp_.disconnect();
    longDown_ = false;
    down_ = true;
    pointer(true, e->x, e->y);
    return true;
  }
  bool on_button_release_event(GdkEventButton* e) override {
    if (e->button == 3 && longDown_) {
      const int left = kHoldMs + 150 - (int)((g_get_monotonic_time() - longAt_) / 1000);
      const double x = e->x, y = e->y;
      auto up = [this, x, y] {
        longDown_ = false;
        pointer(false, x, y);
        return false;
      };
      if (left > 0) longUp_ = Glib::signal_timeout().connect(up, left);
      else          up();
      return true;
    }
    if (e->button != 1) return true;
    down_ = false;
    pointer(false, e->x, e->y);
    return true;
  }
  bool on_motion_notify_event(GdkEventMotion* e) override {
    lastX_ = e->x;
    lastY_ = e->y;
    if (down_) pointer(true, e->x, e->y);
    return true;
  }
  bool on_scroll_event(GdkEventScroll* e) override {
    int dy = 0;
    if (e->direction == GDK_SCROLL_UP) dy = -48;
    else if (e->direction == GDK_SCROLL_DOWN) dy = 48;
    else if (e->direction == GDK_SCROLL_SMOOTH) dy = (int)std::lround(e->delta_y * 48.0);
    if (dy) {
      int x = 0, y = 0;
      toLv(e->x, e->y, x, y);
      wadaDeskLuaWheel(x, y, dy);
    }
    return true;
  }

private:
  Cairo::RefPtr<Cairo::ImageSurface> img_;
  int rx_ = 0, ry_ = 0, rw_ = 1, rh_ = 1;
  double scale_ = 1, ox_ = 0, oy_ = 0, lastX_ = 0, lastY_ = 0;
  bool down_ = false, longDown_ = false;
  gint64 longAt_ = 0;
  sigc::connection longUp_;

  void fit(int w, int h) {
    scale_ = std::max(0.01, std::min(w / (double)rw_, h / (double)rh_));
    ox_ = std::round((w - rw_ * scale_) / 2);
    oy_ = std::round((h - rh_ * scale_) / 2);
  }
  void toLv(double wx, double wy, int& x, int& y) {
    fit(get_allocated_width(), get_allocated_height());
    x = rx_ + std::clamp((int)((wx - ox_) / scale_), 0, rw_ - 1);
    y = ry_ + std::clamp((int)((wy - oy_) / scale_), 0, rh_ - 1);
  }
  void pointer(bool down, double wx, double wy) {
    int x = 0, y = 0;
    toLv(wx, wy, x, y);
    wadaDeskLuaPointer(down, x, y);
  }
};

class LuaApp : public Page {
public:
  explicit LuaApp(std::string name) : name_(std::move(name)) {
    timer_ = Glib::signal_timeout().connect(
        [this] {
          if (!wadaDeskLuaIsOpen()) {   // it closed itself (or its back was taken)
            timer_.disconnect();
            later([] { homeCloseTool(); });
            return false;
          }
          if (canvas_) canvas_->poll();
          return true;
        },
        30);
  }
  ~LuaApp() override {
    timer_.disconnect();
    if (wadaDeskLuaIsOpen()) wadaDeskLuaClose();
  }

  void build() override {
    clear();
    pack_start(*toolHeader(name_, [] {
                 wadaDeskLuaClose();
                 if (!wadaDeskLuaIsOpen()) homeCloseTool();
               }),
               false, false);
    canvas_ = Gtk::manage(new LuaCanvas());
    canvas_->set_margin_start(S.z(6));
    canvas_->set_margin_end(S.z(6));
    canvas_->set_margin_bottom(S.z(6));
    pack_start(*canvas_, true, true);
    show_all();
  }
  void shown() override {
    if (canvas_) canvas_->grab_focus();
  }
  // Esc closes the app (its back, as the device's back key); the timer sees it gone.
  bool back() override {
    wadaDeskLuaClose();
    return wadaDeskLuaIsOpen();
  }
  // The keys go to the app as the CardKB's, ahead of the window's own.
  bool key(GdkEventKey* e) override {
    if (cmdKey(e->state) || (e->state & GDK_MOD1_MASK)) return false;
    int code = 0;
    switch (e->keyval) {
      case GDK_KEY_Escape: return false;   // the window's back()
      case GDK_KEY_Return:
      case GDK_KEY_KP_Enter: code = 0x0D; break;
      case GDK_KEY_BackSpace: code = 0x08; break;
      case GDK_KEY_Tab: code = 0x09; break;
      case GDK_KEY_Left: code = 0xB4; break;
      case GDK_KEY_Up: code = 0xB5; break;
      case GDK_KEY_Down: code = 0xB6; break;
      case GDK_KEY_Right: code = 0xB7; break;
      default: break;
    }
    if (code) {
      wadaDeskLuaKey(code);
      return true;
    }
    const gunichar u = gdk_keyval_to_unicode(e->keyval);
    if (!u || g_unichar_iscntrl(u)) return false;
    char buf[8] = {};
    g_unichar_to_utf8(u, buf);
    wadaDeskLuaText(buf);
    return true;
  }

private:
  std::string name_;
  LuaCanvas* canvas_ = nullptr;
  sigc::connection timer_;
};

}  // namespace

Page* makeLuaApp(int act, const std::string& name) {
  if (!wadaDeskLuaOpen(act)) return nullptr;
  return Gtk::manage(new LuaApp(name));
}

}  // namespace wd
