// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-gtk (#980): Chats (the list of conversations) and the open conversation,
// laid out as UITask.cpp's chat rows, bubbles and composer are.
#include "pages.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstring>
#include <map>

#include "i18n.h"
#include "ui_icons.h"

// The quick replies (TouchPrefsStore.h, which the GTK sources do not see).
int  touchPrefsGetQuickReply(int idx, char* out, int out_cap);
static constexpr int kQuickReplies = 6, kQuickReplyMax = 101;

namespace wd {

static std::string fmt1(const char* f, const std::string& a) {
  char b[256];
  snprintf(b, sizeof b, f, a.c_str());
  return utf8(b);
}

// ---- Chats ---------------------------------------------------------------------------
// A conversation as the LVGL list shows it: the icon, the name (and how a direct
// chat's last message came), the time, the last message, the unread count.
class ChatRow : public Painted {
public:
  WadaDeskThread t{};
  ChatRow() { setClickable(true); }

protected:
  int heightFor(int) override {
    if (T.compact_chat) return std::max(S.sc(36), lineH(*this, f14(SEMI)) + S.sc(8));
    return std::max(S.sc(38), lineH(*this, f14(SEMI)) + lineH(*this, f12()) + 2 * S.sc(2));
  }

  void paint(const Cr& cr, int w, int h) override {
    const bool compact = T.compact_chat, unread = t.unread > 0;
    const double r = S.sc(10);
    if (pressed() || t.idx == wadaDeskActiveThread()) {   // ... or the one that is open
      rrect(cr, 0, 0, w, h, r);
      color(cr, T.control);
      cr->fill();
    } else {
      if (unread && t.unread_card) {
        rrect(cr, 0, 0, w, h, r);
        color(cr, t.unread_bg);
        cr->fill();
      }
      if (hovered()) {
        rrect(cr, 0, 0, w, h, r);
        color(cr, T.text, 0.06);
        cr->fill();
      }
    }
    if (unread && t.unread_edge) {
      rrect(cr, 0.5, 0.5, w - 1, h - 1, r);
      color(cr, t.row_hue);
      cr->set_line_width(1);
      cr->stroke();
    }
    const int padL = S.z(6), padR = S.z(6);
    const int av = compact ? S.sc(24) : S.sc(28);
    avatar(cr, *this, t.avatar, padL, std::round((h - av) / 2.0), av);
    const int tx = padL + av + S.z(10);
    const Font nameF = f14(SEMI), smallF = f12(), timeF = unread ? f12(SEMI) : f12();
    Layout tl;
    int timeW = 0;
    if (t.time[0]) {
      tl = layout(*this, utf8(t.time), timeF);
      timeW = layoutW(tl);
    }
    std::string cnt;
    int pillW = 0;
    if (unread) {
      cnt = t.unread > 999 ? "999+" : std::to_string(t.unread);
      pillW = std::max(S.z(16), textW(*this, cnt, font(S.z(11), BOLD)) + 2 * S.z(4));
    }
    const int atW = t.mention ? S.icon() + S.z(6) : 0;
    const uint32_t timeCol = unread ? t.row_hue : T.tertiary;

    if (compact) {
      const double cy = h / 2.0;
      if (tl) wd::draw(cr, tl, w - padR - timeW, std::round(cy - layoutH(tl) / 2.0), timeCol);
      double right = padR + timeW + S.z(8);
      if (pillW) {
        pill(cr, *this, cnt, w - right, cy, t.pill_bg, t.pill_fg);
        right += pillW + S.z(6);
      }
      if (t.mention) icon(cr, *this, UI_ICON_AT_SIGN, w - right - S.icon() / 2.0, cy, S.icon(), T.mention);
      const int nameRight = padR + timeW + S.z(10) + (pillW ? pillW + S.z(8) : 0) + atW;
      Layout nl = layout(*this, utf8(t.shown), nameF, std::max(S.z(40), w - tx - nameRight));
      wd::draw(cr, nl, tx, std::round(cy - layoutH(nl) / 2.0), T.text);
      return;
    }
    const int nameY = S.sc(2);
    const int nameBase = nameY + ascent(*this, nameF);
    if (tl) wd::draw(cr, tl, w - padR - timeW, nameBase - ascent(*this, timeF), timeCol);
    const int nameMax = std::max(S.z(40), w - tx - (padR + timeW + S.z(10)));
    Layout nl = layout(*this, utf8(t.shown), nameF, nameMax);
    wd::draw(cr, nl, tx, nameY, T.text);
    if (t.route[0]) {
      const int rx = tx + layoutW(nl) + S.z(8);
      const int room = w - padR - timeW - S.z(10) - rx;
      if (room > S.z(24)) {
        Layout rl = layout(*this, utf8(t.route), smallF, room);
        wd::draw(cr, rl, rx, nameBase - ascent(*this, smallF), T.tertiary);
      }
    }
    // The second line, on the row's bottom edge.
    const int bottom = h - S.sc(2);
    const double cy2 = bottom - lineH(*this, smallF) / 2.0;
    if (pillW) pill(cr, *this, cnt, w - padR, bottom - S.z(8), t.pill_bg, t.pill_fg);
    if (t.mention)
      icon(cr, *this, UI_ICON_AT_SIGN, w - (padR + pillW + S.z(6)) - S.icon() / 2.0, cy2, S.icon(), T.mention);
    double px = tx;
    if (t.have_last && t.last_out) {
      if (t.last_deliv != WADA_DESK_DELIV_NONE) {
        const bool done = t.last_deliv == WADA_DESK_DELIV_DELIVERED;
        icon(cr, *this, done ? UI_ICON_CHECK_CHECK : UI_ICON_CHECK, px + S.icon() / 2.0, cy2, S.icon(),
             done ? T.glow : T.tertiary);
        px += S.sc(20);
      }
      Layout yl = layout(*this, tr("You:"), smallF);
      wd::draw(cr, yl, px, bottom - layoutH(yl), T.tertiary);
      px += layoutW(yl) + S.z(4);
    }
    if (t.preview[0]) {
      const int prevRight = padR + (pillW ? pillW + S.z(8) : 0) + S.z(6) + atW;
      Layout pv = layout(*this, utf8(t.preview), smallF, std::max(S.z(30), (int)(w - px - prevRight)));
      wd::draw(cr, pv, px, bottom - layoutH(pv), T.sub);
    }
  }
};

static void openChannel(int idx) {
  if (!win()) return;
  win()->openThread(idx);   // the one open now is read
}

// A channel form as the device's (createSettingsModal): its hint, one-line fields under
// their names, the error line, and the button that submits it. submit gets the fields' text
// and returns nullptr when it is done, which closes the form, else what the error line says.
namespace {
struct FormField {
  const char* name;
  const char* placeholder;
  int max;
  std::string text;
};
}  // namespace
using FormSubmit = std::function<const char*(const std::vector<std::string>&)>;
static void channelForm(const char* title, const char* hint, const std::vector<FormField>& fields,
                        const char* button, FormSubmit submit) {
  if (!win()) return;
  auto* d = new Gtk::Dialog(tr(title), *win(), true);
  d->set_default_size(S.z(380), -1);
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  if (Gtk::Widget* ok = d->add_button(tr(button), Gtk::RESPONSE_OK)) addClass(*ok, "accent");
  d->set_default_response(Gtk::RESPONSE_OK);
  Gtk::Box* box = d->get_content_area();
  box->set_spacing(S.sc(4));
  box->set_border_width(S.sc(12));
  box->pack_start(*label(tr(hint), "sub", true), false, false, S.sc(4));
  std::vector<Gtk::Entry*> entries;
  for (const FormField& f : fields) {
    box->pack_start(*label(tr(f.name), "sub"), false, false);
    auto* e = Gtk::manage(new Gtk::Entry());
    e->set_max_length(f.max);
    e->set_placeholder_text(tr(f.placeholder));
    e->set_text(f.text);
    e->set_activates_default(true);
    box->pack_start(*e, false, false);
    entries.push_back(e);
  }
  auto* err = label("", "danger", true);
  box->pack_start(*err, false, false);
  d->signal_response().connect([d, entries, err, submit](int r) {
    if (r == Gtk::RESPONSE_OK) {
      std::vector<std::string> text;
      for (Gtk::Entry* e : entries) text.push_back(e->get_text());
      if (const char* why = submit(text)) {
        err->set_text(why);
        return;
      }
      if (win()) win()->poke();
    }
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show_all();
  if (!entries.empty()) {
    entries[0]->grab_focus();
    entries[0]->set_position(-1);   // after the "#" it starts with, not selecting it
  }
}

// openJoinHashtagChannelModal: from a hashtag link (open) with its channel's name, the new
// channel then opening; from Add a channel with "#".
static void joinHashtagForm(const std::string& tag, bool open) {
  channelForm("Join hashtag channel", "Anyone can join. Key is derived from the hashtag (lowercase).",
              {{"Hashtag name", "e.g. mesh", 31, tag}}, "Join", [open](const std::vector<std::string>& v) {
                int thread = -1;
                const char* why = wadaDeskJoinHashtag(v[0].c_str(), open, &thread);
                if (!why && thread >= 0) later([thread] { openChannel(thread); });
                return why;
              });
}

// openAddChannelSheet: the ways to a new channel.
static std::vector<MenuItem> addChannelItems() {
  MenuItem create, joinPrivate, joinPublic, joinTag;
  create.text = tr("Create private channel");
  create.fn = [] {
    channelForm("Create private channel",
                "Share the 32-char secret so others can join. Leave the secret empty to generate a random one.",
                {{"Channel name", "e.g. Family", 31, ""}, {"Secret (32 hex, optional)", "leave empty to generate", 32, ""}},
                "Create", [](const std::vector<std::string>& v) { return wadaDeskCreatePrivate(v[0].c_str(), v[1].c_str()); });
  };
  joinPrivate.text = tr("Join private channel");
  joinPrivate.fn = [] {
    channelForm("Join private channel", "Enter the 32-hex secret shared by the channel creator.",
                {{"Name", "Channel name", 30, ""}, {"Secret (32 hex chars)", "32 hex characters", 32, ""}}, "Join",
                [](const std::vector<std::string>& v) { return wadaDeskJoinPrivate(v[0].c_str(), v[1].c_str()); });
  };
  joinPublic.text = tr("Join Public channel");
  joinPublic.fn = [] {
    wadaDeskJoinPublic();
    if (win()) win()->poke();
  };
  joinTag.text = tr("Join # channel");
  joinTag.fn = [] { joinHashtagForm("#", false); };
  return {create, joinPrivate, joinPublic, joinTag};
}

// openShareMyContactPopup: the QR the phone app's Add Contact scans, on white so a camera
// finds it, and the key's first bytes under it to check by eye.
void shareMine() {
  if (!win()) return;
  constexpr int frame = 4;   // lv_qrcode's white border
  const int px = S.z(160), side = px + 2 * frame;
  char name[64], prefix[16];
  std::vector<uint8_t> mods(177 * 177);
  const int n = wadaDeskShareMine(px, name, sizeof name, prefix, sizeof prefix, mods.data(), (int)mods.size());
  std::string title = tr("Share: %s");
  const size_t at = title.find("%s");
  if (at != std::string::npos) title.replace(at, 2, utf8(name));
  auto* d = new Gtk::Dialog(title, *win(), true);
  d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
  Gtk::Box* box = d->get_content_area();
  box->set_spacing(S.sc(6));
  box->set_border_width(S.sc(12));
  auto* qr = Gtk::manage(new Gtk::DrawingArea());
  qr->set_size_request(side, side);
  qr->set_halign(Gtk::ALIGN_CENTER);
  qr->signal_draw().connect([mods, n, px, side](const Cr& cr) {
    cr->set_source_rgb(1, 1, 1);
    cr->rectangle(0, 0, side, side);
    cr->fill();
    if (n <= 0) return true;
    const int scale = px / n, margin = frame + (px - n * scale) / 2;
    cr->set_source_rgb(0, 0, 0);
    for (int y = 0; y < n; ++y)
      for (int x = 0; x < n; ++x)
        if (mods[y * n + x]) cr->rectangle(margin + x * scale, margin + y * scale, scale, scale);
    cr->fill();
    return true;
  });
  box->pack_start(*qr, false, false);
  auto* key = label(prefix, "sub");
  key->set_halign(Gtk::ALIGN_CENTER);
  box->pack_start(*key, false, false);
  d->signal_response().connect([d](int) {
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show_all();
}

// ---- A thread's sheet (openThreadActionSheet), and what its rows open -----------------
static Gtk::Dialog* sheetDialog(const std::string& title) {
  auto* d = new Gtk::Dialog(title, *win(), true);
  d->set_default_size(S.z(380), -1);
  Gtk::Box* box = d->get_content_area();
  box->set_spacing(S.sc(8));
  box->set_border_width(S.sc(12));
  d->signal_response().connect([d](int) {
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  return d;
}

// openBlockedUsersModal: who is blocked, each with its Unblock.
static void blockedUsers() {
  if (!win()) return;
  auto* d = sheetDialog(tr("Blocked users"));
  d->set_default_size(S.z(380), S.z(360));
  d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
  auto* sw = Gtk::manage(new Gtk::ScrolledWindow());
  sw->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
  sw->set_vexpand(true);
  auto* list = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, S.sc(6)));
  sw->add(*list);
  d->get_content_area()->pack_start(*sw, true, true);
  auto fill = std::make_shared<std::function<void()>>();
  *fill = [list, fill] {
    for (Gtk::Widget* c : list->get_children()) {
      list->remove(*c);
      delete c;
    }
    std::vector<WadaDeskBlocked> b(64);
    b.resize((size_t)wadaDeskBlockedList(b.data(), (int)b.size()));
    if (b.empty()) {
      list->pack_start(*Gtk::manage(label(tr("No blocked users.\n\nLong-press a message and tap\nBlock to add one."),
                                          "sub", true)),
                       false, false);
    }
    for (const WadaDeskBlocked& e : b) {
      auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
      auto* nm = label(utf8(e.name), "f14");
      nm->set_ellipsize(Pango::ELLIPSIZE_END);
      nm->set_halign(Gtk::ALIGN_START);
      row->pack_start(*nm, true, true);
      auto* unb = Gtk::manage(new Gtk::Button(tr("Unblock")));
      unb->signal_clicked().connect([e, fill] {
        wadaDeskUnblock(e);
        if (win()) win()->poke();
        later([fill] { (*fill)(); });   // not under the button that asked
      });
      row->pack_end(*unb, false, false);
      list->pack_start(*row, false, false);
    }
    list->show_all();
  };
  (*fill)();
  d->signal_response().connect([fill](int) { *fill = nullptr; });
  d->show_all();
}

// openChannelScopeModal: the channel's region scope, its mute, and Blocked users.
static void channelScope(int idx, const std::string& shown) {
  char cur[64] = "", def[64] = "";
  if (!win() || !wadaDeskChannelScope(idx, cur, sizeof cur, def, sizeof def)) return;
  auto* d = sheetDialog(tr("Channel settings"));
  d->add_button(tr("Blocked users"), 1);
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  if (Gtk::Widget* ok = d->add_button(tr("Save"), Gtk::RESPONSE_OK)) addClass(*ok, "accent");
  d->set_default_response(Gtk::RESPONSE_OK);
  Gtk::Box* box = d->get_content_area();
  box->pack_start(*label(shown, "sub"), false, false);
  box->pack_start(*label(tr("Region scope (#tag), blank = default."), "sub", true), false, false);
  auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
  auto* e = Gtk::manage(new Gtk::Entry());
  e->set_max_length(sizeof cur - 1);
  e->set_text(cur);
  e->set_placeholder_text(def[0] ? std::string(def) : tr("(no default)"));
  e->set_activates_default(true);
  row->pack_start(*e, true, true);
  std::vector<WadaDeskRegion> reg(32);
  reg.resize((size_t)wadaDeskRegions(reg.data(), (int)reg.size()));
  auto* pick = Gtk::manage(new Gtk::ComboBoxText());
  pick->append(tr("Known regions"));
  for (const WadaDeskRegion& r : reg) pick->append(utf8(r.name));
  pick->set_active(0);
  pick->set_sensitive(!reg.empty());
  pick->signal_changed().connect([pick, e] {
    if (pick->get_active_row_number() <= 0) return;
    e->set_text(pick->get_active_text());
    pick->set_active(0);
  });
  row->pack_start(*pick, false, false);
  box->pack_start(*row, false, false);
  WadaDeskThreadMenu tm{};
  wadaDeskThreadMenu(idx, tm);
  auto* mrow = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(8)));
  mrow->pack_start(*label(tr("Mute notification sound"), "f14"), false, false);
  auto* mute = Gtk::manage(new Gtk::Switch());
  mute->set_active((tm.mute & WADA_DESK_MUTE_MSG) != 0);
  mute->set_valign(Gtk::ALIGN_CENTER);
  mute->property_active().signal_changed().connect([idx, mute] {   // chanScopeMuteCb: no toast
    WadaDeskThreadMenu now{};
    if (wadaDeskThreadMenu(idx, now) && ((now.mute & WADA_DESK_MUTE_MSG) != 0) != mute->get_active())
      wadaDeskThreadAction(idx, WADA_DESK_TH_MUTE_MSG);
  });
  mrow->pack_end(*mute, false, false);
  box->pack_start(*mrow, false, false);
  d->signal_response().connect([idx, e](int r) {
    if (r == Gtk::RESPONSE_OK) wadaDeskChannelSetScope(idx, e->get_text().c_str());
    if (r == 1) later(blockedUsers);
    if (win()) win()->poke();
  }, false);
  d->show_all();
}

// openChannelShareModal: the 32-hex secret, to copy.
static void shareSecret(int idx, const std::string& shown) {
  char hex[33] = "";
  if (!win() || !wadaDeskChannelSecret(idx, hex)) return;
  auto* d = sheetDialog(tr("Share channel"));
  d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
  if (Gtk::Widget* ok = d->add_button(tr("Copy secret"), 1)) addClass(*ok, "accent");
  Gtk::Box* box = d->get_content_area();
  box->pack_start(*label(shown, "f14"), false, false);
  box->pack_start(*label(tr("32-hex secret. Anyone with this can read the channel."), "sub", true), false, false);
  auto* sec = label("", "f14");
  sec->set_markup("<span foreground=\"" + wd::hex(T.accent) + "\">" + esc(hex) + "</span>");
  sec->set_selectable(true);
  sec->set_halign(Gtk::ALIGN_START);
  box->pack_start(*sec, false, false);
  d->signal_response().connect([s = std::string(hex)](int r) {
    if (r != 1) return;
    Gtk::Clipboard::get()->set_text(s);
    if (win()) win()->toast(tr("Copied"), false);
  }, false);
  d->show_all();
}

// openEmojiPickerPick: the emoji sheet's set, one tap to pick.
static void chatIcon(int idx) {
  if (!win()) return;
  const char* const* items = nullptr;
  const int n = wadaDeskEmojiChoices(&items);
  auto* d = sheetDialog(tr("Chat icon"));
  d->set_default_size(S.z(380), S.z(360));
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  auto* sw = Gtk::manage(new Gtk::ScrolledWindow());
  sw->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
  sw->set_vexpand(true);
  auto* grid = Gtk::manage(new Gtk::FlowBox());
  grid->set_selection_mode(Gtk::SELECTION_NONE);
  grid->set_homogeneous(true);
  grid->set_max_children_per_line(8);
  for (int i = 0; i < n; ++i) {
    auto* b = Gtk::manage(new Gtk::Button(items[i]));
    addClass(*b, "flat");
    addClass(*b, "f16");
    b->signal_clicked().connect([d, idx, g = std::string(items[i])] {
      wadaDeskThreadSetIcon(idx, g.c_str());
      if (win()) win()->poke();
      d->response(Gtk::RESPONSE_OK);
    });
    grid->add(*b);
  }
  sw->add(*grid);
  d->get_content_area()->pack_start(*sw, true, true);
  d->show_all();
}

void roomLogin(const WadaDeskLogin& l) {
  if (!win()) return;
  auto* d = sheetDialog(utf8(l.title));
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  if (Gtk::Widget* ok = d->add_button(tr("Join"), Gtk::RESPONSE_OK)) addClass(*ok, "accent");
  d->set_default_response(Gtk::RESPONSE_OK);
  Gtk::Box* box = d->get_content_area();
  box->pack_start(*label(tr(l.hint), "sub", true), false, false);
  auto* pw = Gtk::manage(new Gtk::Entry());
  pw->set_max_length(15);   // MeshCore's own limit
  pw->set_visibility(false);
  pw->set_input_purpose(Gtk::INPUT_PURPOSE_PASSWORD);
  pw->set_placeholder_text(tr("Up to 15 characters"));
  pw->set_text(l.saved);
  pw->set_activates_default(true);
  box->pack_start(*pw, false, false);
  auto* rem = Gtk::manage(new Gtk::CheckButton(tr("Remember password")));
  rem->set_active(true);
  box->pack_start(*rem, false, false);
  d->signal_response().connect([pw, rem](int r) {
    if (r == Gtk::RESPONSE_OK) wadaDeskLoginSubmit(pw->get_text().c_str(), rem->get_active());
    else wadaDeskLoginCancel();
    if (win()) win()->poke();
  }, false);
  d->show_all();
}

void threadMenu(Gtk::Widget& at, int idx, const GdkEvent* ev) {
  WadaDeskThreadMenu m{};
  if (!wadaDeskThreadMenu(idx, m)) return;
  auto act = [idx](uint8_t a) {
    return [idx, a] {
      wadaDeskThreadAction(idx, a);
      if (win()) win()->poke();
    };
  };
  const std::string shown = utf8(m.shown);
  std::vector<MenuItem> items;
  items.push_back({tr("Mark as read"), act(WADA_DESK_TH_MARK_READ)});
  if (m.dismiss) items.push_back({tr("Dismiss"), act(WADA_DESK_TH_DISMISS)});
  if (m.channel) {
    items.push_back({tr("Region & scope"), [idx, shown] { channelScope(idx, shown); }});
    items.push_back({tr((m.mute & WADA_DESK_MUTE_MSG) ? "Unmute messages" : "Mute messages"), act(WADA_DESK_TH_MUTE_MSG)});
    items.push_back({tr((m.mute & WADA_DESK_MUTE_MEN) ? "Unmute mentions" : "Mute mentions"), act(WADA_DESK_TH_MUTE_MEN)});
    items.push_back({tr("Share secret"), [idx, shown] { shareSecret(idx, shown); }});
  } else {
    if (m.room) {
      items.push_back({tr("Log in again"), act(WADA_DESK_TH_RELOGIN)});
      items.push_back({tr("Join w/ password"), act(WADA_DESK_TH_JOIN)});
    }
    items.push_back({tr("Reset path"), act(WADA_DESK_TH_RESET_PATH)});
  }
  items.push_back({tr("Blocked users"), [] { blockedUsers(); }});
  items.push_back({tr("Chat icon"), [idx] { chatIcon(idx); }});
  if (m.has_icon) items.push_back({tr("Reset chat icon"), act(WADA_DESK_TH_ICON_RESET)});
  MenuItem sep;
  sep.separator = true;
  items.push_back(sep);
  items.push_back({tr("Delete history"), [idx] {
                     if (win())
                       confirm(*win(), tr("Delete this chat's entire history?\nThe chat itself stays."), tr("Delete"),
                               true, [idx] {
                                 wadaDeskThreadAction(idx, WADA_DESK_TH_CLEAR_HISTORY);
                                 if (win()) win()->poke();
                               });
                   }});
  items.push_back({tr(m.channel ? "Remove channel" : "Delete chat"), [idx, shown, ch = m.channel] {
                     if (!win()) return;
                     char q[160];
                     snprintf(q, sizeof q,
                              ch ? TR("Remove channel \"%s\"?\nLeaves it on this device only.")
                                 : TR("Delete chat with \"%s\"?\nMessage history will be cleared."),
                              shown.c_str());
                     confirm(*win(), q, tr(ch ? "Remove" : "Delete"), true, [idx] {
                       if (win() && wadaDeskActiveThread() == idx) win()->closeConv();
                       wadaDeskThreadAction(idx, WADA_DESK_TH_DELETE);
                       if (win()) win()->poke();
                     });
                   }});
  popupMenu(at, items, ev);
}

// The list of chats.
class ChatList : public Page {
public:
  void build() override {
    clear();
    rows_.clear();
    valid_ = false;
    Gtk::Box* right = nullptr;
    pack_start(*headerRow(tr("Chats"), &right), false, false);
    unreadChip_ = chip(nullptr, "A", "");
    unreadChip_->set_size_request(S.sc(50), -1);
    unreadChip_->signal_clicked().connect([this] {
      wadaDeskSetChatsUnreadMode((uint8_t)((wadaDeskChatsUnreadMode() + 1) % 3));
      syncChips();
      refill();
    });
    filterChip_ = chip(WD_ICON_CHEVRON_DOWN, tr("All"), tr("Show"));
    filterChip_->signal_clicked().connect([this] { filterMenu(); });
    auto* more = iconButton(UI_ICON_ELLIPSIS, tr("More"), "hdr");
    more->signal_clicked().connect([more] {
      MenuItem add;
      add.text = tr("Add a channel");
      add.sub = addChannelItems();
      MenuItem all;
      all.text = tr("Mark all as read");
      all.sensitive = wadaDeskUnreadTotal() > 0;
      all.fn = [] {
        if (!win()) return;
        confirm(
            *win(), tr("Mark all chats and channels as read?"), tr("Mark read"), false,
            [] {
              wadaDeskMarkAllRead();
              if (win()) win()->poke();
            },
            true);
      };
      MenuItem share;
      share.text = tr("Share my contact");
      share.fn = [] { shareMine(); };
      popupMenu(*more, {add, all, share});
    });
    right->pack_start(*unreadChip_, false, false);
    right->pack_start(*filterChip_, false, false);
    right->pack_start(*more, false, false);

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
    empty_->set_max_width_chars(36);   // centred: wrap at a reading width, not at every word
    auto* body = Gtk::manage(new Gtk::Overlay());
    body->add(*sw_);
    addPassThrough(*body, *empty_);
    pack_start(*body, true, true);
    show_all();
    syncChips();
  }

  void update(const WadaDeskGens& g, bool force) override {
    if (!force && valid_ && g.threads == drawn_) return;
    drawn_ = g.threads;
    valid_ = true;
    refill();
  }

private:
  Gtk::ScrolledWindow* sw_ = nullptr;
  Gtk::Box* list_ = nullptr;
  Gtk::Label* empty_ = nullptr;
  Gtk::Button *unreadChip_ = nullptr, *filterChip_ = nullptr;
  std::vector<ChatRow*> rows_;
  WadaDeskThread buf_[WADA_DESK_MAX_THREADS];
  uint8_t filter_ = WADA_DESK_THREADS_ALL;
  uint32_t drawn_ = 0;
  bool valid_ = false;

  static const char* filterName(int f) {
    return f == WADA_DESK_THREADS_CHANNELS ? "Channels" : f == WADA_DESK_THREADS_DIRECT ? "Direct" : "All";
  }

  void syncChips() {
    static const char* const text[3] = {"A", "U", "U | UR"};
    static const char* const tip[3] = {"All chats", "Unread only", "Unread + unreplied"};
    const int m = std::min<int>(2, wadaDeskChatsUnreadMode());
    setChipText(unreadChip_, nullptr, text[m]);
    unreadChip_->set_tooltip_text(tr(tip[m]));
    setClass(*unreadChip_, "on", m != 0);
    setChipText(filterChip_, WD_ICON_CHEVRON_DOWN, tr(filterName(filter_)));
  }

  void filterMenu() {
    std::vector<MenuItem> items;
    for (int f : {WADA_DESK_THREADS_ALL, WADA_DESK_THREADS_CHANNELS, WADA_DESK_THREADS_DIRECT}) {
      MenuItem it;
      it.text = tr(filterName(f));
      it.radio = filter_ == f ? 1 : 0;
      it.fn = [this, f] {
        filter_ = (uint8_t)f;
        syncChips();
        refill();
      };
      items.push_back(it);
    }
    popupMenu(*filterChip_, items);
  }

  void refill() {
    const char* empty = nullptr;
    const int n = std::max(0, wadaDeskThreads(filter_, wadaDeskChatsUnreadMode(), buf_, WADA_DESK_MAX_THREADS, &empty));
    while ((int)rows_.size() > n) {
      list_->remove(*rows_.back());
      delete rows_.back();   // remove() leaves a managed widget to us (Page::clear)
      rows_.pop_back();
    }
    while ((int)rows_.size() < n) {
      auto* r = Gtk::manage(new ChatRow());
      r->on_click = [r] {
        if (win()) win()->openThread(r->t.idx);
      };
      r->on_menu = [r](GdkEventButton* e) { threadMenu(*r, r->t.idx, (const GdkEvent*)e); };
      list_->pack_start(*r, false, false);
      r->show();
      rows_.push_back(r);
    }
    for (int i = 0; i < n; ++i) {
      rows_[i]->t = buf_[i];
      rows_[i]->set_tooltip_text(utf8(buf_[i].shown));
      rows_[i]->queue_resize();
      rows_[i]->queue_draw();
    }
    empty_->set_text(n ? "" : utf8(empty && *empty ? empty : TR("No chats yet")));
    empty_->set_visible(n == 0);
  }
};

// ---- The conversation ------------------------------------------------------------------
// The links in a message, as the device finds them (byte ranges of its text): web
// addresses; coordinates, which open the map on them; and hashtags, their channels.
static void findLinks(const std::string& s, std::vector<WadaDeskLink>& out) {
  out.clear();
  std::vector<WadaDeskLink> all(s.size() / 2 + 1);   // a link takes two bytes at least
  const int n = wadaDeskChatLinks(s.c_str(), all.data(), (int)all.size());
  for (int i = 0; i < n; ++i)
    if (all[i].kind != WADA_DESK_LINK_CONTACT) out.push_back(all[i]);
}

static void openLink(const std::string& url) {
  std::string u = url.compare(0, 4, "www.") == 0 ? "https://" + url : url;
  GError* err = nullptr;
  GtkWindow* parent = win() ? GTK_WINDOW(win()->gobj()) : nullptr;
  if (!gtk_show_uri_on_window(parent, u.c_str(), GDK_CURRENT_TIME, &err)) {
    if (win()) win()->toast(err && err->message ? err->message : tr("Could not open the link"), true);
    if (err) g_error_free(err);
  }
}

// openMapAtCoords: the Map tab, on the coordinates and their pin. Later, as the
// conversation it leaves may take down the row that asked.
static void showOnMap(double lat, double lon) {
  wadaDeskMapOpenAt(lat, lon);
  later([] {
    if (win()) win()->showTab(TAB_MAP);
  });
}

// openHashtagChat: a joined channel's conversation; one not joined yet asks first, as the
// device's join form, and opens after joining.
static void openHashtag(const std::string& tag) {
  char name[48];
  const int idx = wadaDeskHashtagThread(tag.c_str(), name, sizeof name);
  if (idx >= 0) {
    later([idx] { openChannel(idx); });
    return;
  }
  if (idx == -1) joinHashtagForm(name, true);
}

// The open conversation's composer, for what a message's menu puts in it (Ack, @mention).
static std::function<void(const std::string&)> s_composerInsert;

// LVGL recolor markup ("#RRGGBB word#", "##" a '#') as Pango markup.
static std::string recolorToMarkup(const char* s) {
  auto hex = [](char c) { return isxdigit((unsigned char)c) != 0; };
  std::string out, run;
  bool open = false;
  auto flush = [&] {
    if (run.empty()) return;
    char* e = g_markup_escape_text(run.c_str(), (gssize)run.size());
    out += e;
    g_free(e);
    run.clear();
  };
  for (const char* p = s; *p;) {
    if (*p != '#') {
      run += *p++;
      continue;
    }
    if (p[1] == '#') {
      run += '#';
      p += 2;
    } else if (!open && hex(p[1]) && hex(p[2]) && hex(p[3]) && hex(p[4]) && hex(p[5]) && hex(p[6]) && p[7] == ' ') {
      flush();
      out += "<span foreground=\"#" + std::string(p + 1, 6) + "\">";
      open = true;
      p += 8;
    } else if (open) {
      flush();
      out += "</span>";
      open = false;
      ++p;
    } else {
      run += *p++;
    }
  }
  flush();
  if (open) out += "</span>";
  return out;
}

// openTraceResultPopup: the per-hop SNR of Info's Trace route.
void traceRouteResult(const char* body) {
  if (!win()) return;
  auto* d = new Gtk::Dialog(tr("Trace route"), *win(), false);
  d->set_default_size(S.z(280), -1);
  d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
  Gtk::Box* box = d->get_content_area();
  box->set_border_width(S.sc(12));
  auto* l = label(utf8(body), "f14", true);
  l->set_xalign(0);
  l->set_selectable(true);
  box->pack_start(*l, false, false);
  d->signal_response().connect([d](int) {
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show_all();
}

// openMessageInfoPopup: what is known of how a message travelled, with its Replay
// (the repeaters on the map) and Trace route (a direct chat's) above it.
static void messageInfo(int ring) {
  static char body[6144];   // the whole route: up to 64 hops (openMessageInfoPopup's kBodyCap)
  body[0] = 0;
  if (!win() || !wadaDeskMsgInfo(ring, body, sizeof body)) return;
  WadaDeskMsgMenu mm{};
  wadaDeskMsgMenu(ring, mm);
  auto* d = new Gtk::Dialog(tr("Message info"), *win(), true);
  d->set_default_size(S.z(340), S.z(360));
  d->add_button(tr("Close"), Gtk::RESPONSE_CLOSE);
  Gtk::Box* box = d->get_content_area();
  box->set_border_width(S.sc(12));
  box->set_spacing(S.sc(8));
  if (mm.replay || mm.trace) {
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.sc(6)));
    row->set_homogeneous(true);
    auto button = [&](const std::string& text, std::function<void()> fn) {
      auto* b = Gtk::manage(new Gtk::Button(text));
      b->signal_clicked().connect([d, fn] {
        d->response(Gtk::RESPONSE_CLOSE);
        fn();
      });
      row->pack_start(*b, true, true);
    };
    const bool both = mm.replay && mm.trace;
    if (mm.replay)
      button(both ? tr("Replay") : tr("Replay route on map"), [ring] {
        if (wadaDeskMsgReplay(ring) && win()) win()->showTab(TAB_MAP);
      });
    if (mm.trace)
      button(both ? tr("Trace") : tr("Trace route"), [ring] { wadaDeskMsgTrace(ring); });
    box->pack_start(*row, false, false);
  }
  auto* sw = Gtk::manage(new Gtk::ScrolledWindow());
  sw->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
  sw->set_vexpand(true);
  auto* l = label("", "f14", true);
  l->set_markup(recolorToMarkup(body));
  l->set_selectable(true);   // the device copies it on a hold
  l->set_valign(Gtk::ALIGN_START);
  sw->add(*l);
  box->pack_start(*sw, true, true);
  d->signal_response().connect([d](int) {
    d->hide();
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show_all();
}

// openChatContactTuple: a contact shared in a message, to add.
static void openCard(const WadaDeskCard& card) {
  if (!win()) return;
  auto* d = new Gtk::Dialog(tr("Add contact"), *win(), true);
  d->set_default_size(S.z(300), -1);
  d->add_button(tr("Cancel"), Gtk::RESPONSE_CANCEL);
  if (Gtk::Widget* ok = d->add_button(tr("Add"), Gtk::RESPONSE_OK)) addClass(*ok, "accent");
  d->set_default_response(Gtk::RESPONSE_OK);
  Gtk::Box* box = d->get_content_area();
  box->set_spacing(S.sc(4));
  box->set_border_width(S.sc(12));
  auto* name = label(utf8(card.name), "f16");
  name->set_ellipsize(Pango::ELLIPSIZE_END);
  box->pack_start(*name, false, false);
  static const char* const kinds[] = {"Companion", "Repeater", "Room", "Sensor"};
  box->pack_start(*label(tr(kinds[card.type >= 1 && card.type <= 3 ? card.type - 1 : 3]), "sub f14"), false, false);
  auto* key = label(card.key, "sub", true);
  key->set_line_wrap_mode(Pango::WRAP_CHAR);
  box->pack_start(*key, false, false, S.sc(4));
  d->signal_response().connect([d, card](int r) {
    d->hide();
    if (r == Gtk::RESPONSE_OK) {
      wadaDeskAddCard(&card);
      if (win()) win()->poke();
    }
    Glib::signal_idle().connect_once([d] { delete d; });
  });
  d->show_all();
}

// One message: the day's separator and the "New" divider when they come before it,
// then its bubble and the line under it (or, Compact messages on, one line of text).
class MsgRow : public Painted {
public:
  WadaDeskMsg m{};
  bool divider = false;

  MsgRow() {
    setClickable(true);
    on_click = [this] { clicked(); };
    on_menu = [this](GdkEventButton* e) { menu((const GdkEvent*)e); };
  }

  // True when it changed.
  bool set(const WadaDeskMsg& n, bool div) {
    const bool same = div == divider && n.seq == m.seq && n.ring == m.ring && n.deliv == m.deliv &&
                      n.dots == m.dots && n.own_chain == m.own_chain && n.resend == m.resend &&
                      n.new_day == m.new_day && n.mention == m.mention && n.has_quote == m.has_quote &&
                      n.bubble_bg == m.bubble_bg && n.foot_fg == m.foot_fg && !strcmp(n.foot, m.foot) &&
                      !strcmp(n.text, m.text) && !strcmp(n.sender, m.sender) && !strcmp(n.ctail, m.ctail) &&
                      !strcmp(n.day_label, m.day_label) && n.contacts == m.contacts &&
                      !memcmp(n.cards, m.cards, sizeof m.cards);
    m = n;
    divider = div;
    if (same) return false;
    geo_.width = -1;
    findLinks(utf8(m.text), links_);
    queue_resize();
    queue_draw();
    return true;
  }

protected:
  int heightFor(int width) override {
    compute(width);
    return geo_.height;
  }

  void paint(const Cr& cr, int w, int h) override {
    (void)h;
    compute(w);
    const Geo& g = geo_;
    const int pad = S.z(6);
    if (g.day) {
      wd::draw(cr, g.day, std::round((w - layoutW(g.day)) / 2.0), S.z(2), T.tertiary);
    }
    if (g.newH) {
      const double y = g.dayH + S.z(8) + 0.5;
      const uint32_t col = T.high_contrast ? T.danger : T.glow;
      const double alpha = T.high_contrast ? 1.0 : 0.5;
      const double lw = layoutW(g.newLabel), lx = std::round((w - lw) / 2.0);
      color(cr, col, alpha);
      cr->set_line_width(1);
      cr->move_to(pad, y);
      cr->line_to(lx - S.z(8), y);
      cr->move_to(lx + lw + S.z(8), y);
      cr->line_to(w - pad, y);
      cr->stroke();
      wd::draw(cr, g.newLabel, lx, std::round(y - layoutH(g.newLabel) / 2.0), col);
    }
    if (T.compact_chat) {
      if (hovered()) {
        rrect(cr, pad, g.ty - S.z(1), w - 2 * pad, layoutH(g.text) + S.z(2), S.z(4));
        color(cr, T.text, 0.05);
        cr->fill();
      }
      wd::draw(cr, g.text, g.tx, g.ty, T.chat_text);
      return;
    }
    // The bubble
    const double rad = S.z(9);
    rrect(cr, g.bx, g.by, g.bw, g.bh, rad);
    color(cr, m.bubble_bg);
    cr->fill();
    if (hovered() || pressed()) {
      rrect(cr, g.bx, g.by, g.bw, g.bh, rad);
      color(cr, T.text, pressed() ? 0.12 : 0.06);
      cr->fill();
    }
    if (m.hc_border) {
      rrect(cr, g.bx + 1, g.by + 1, g.bw - 2, g.bh - 2, rad - 1);
      color(cr, T.border);
      cr->set_line_width(2);
      cr->stroke();
    } else if (m.edge_on) {
      rrect(cr, g.bx - 0.5, g.by - 0.5, g.bw + 1, g.bh + 1, rad + 0.5);
      color(cr, m.edge, 60 / 255.0);
      cr->set_line_width(1);
      cr->stroke();
      rrect(cr, g.bx + 0.5, g.by + 0.5, g.bw - 1, g.bh - 1, rad - 0.5);
      color(cr, m.edge, 200 / 255.0);
      cr->stroke();
    }
    const int padH = S.z(8), padV = S.z(5);
    double y = g.by + padV;
    if (g.sender) {
      wd::draw(cr, g.sender, g.bx + padH, y, m.sender_col);
      y += lineH(*this, f12(SEMI)) + S.z(1);
    }
    if (g.qname) {
      const double qx = g.bx + padH, qw = g.bw - 2 * padH, qh = g.quoteH;
      rrect(cr, qx, y, qw, qh, 2);
      color(cr, mix(m.bubble_bg, 0x000000u, 72));
      cr->fill();
      rrect(cr, qx, y, S.z(3), qh, 1.5);
      color(cr, m.quote_col);
      cr->fill();
      const double ix = qx + S.z(3) + S.z(6);
      wd::draw(cr, g.qname, ix, y + S.z(2), m.quote_col);
      wd::draw(cr, g.qtext, ix, y + S.z(2) + lineH(*this, f12(SEMI)), T.chat_text, T.high_contrast ? 1.0 : 200 / 255.0);
      y += qh + S.z(4);
    }
    wd::draw(cr, g.text, g.tx, g.ty, T.chat_text);
    for (int c = 0; c < g.cards; ++c) paintCard(cr, c);
    // Under it: the hop chain and how it went
    if (g.foot) {
      const double fy = g.footY, fh = layoutH(g.foot), cy = std::round(fy + fh / 2.0) + 0.5;
      double x = g.footX;
      if (g.chainW > 0) {
        const int n = m.dots + (m.own_chain ? 1 : 0);
        const int step = S.sc(6);
        const double r = std::max(1, S.sc(5) / 2);
        const uint32_t col = m.own_chain ? T.glow : T.tertiary;
        const double x0 = x + r + (m.own_chain ? 1 : 0);
        if (n > 1) {
          color(cr, col, (m.own_chain ? 140 : 170) / 255.0);
          cr->set_line_width(1);
          if (m.own_chain) cr->set_dash(std::vector<double>{2.0, 2.0}, 0);
          cr->move_to(x0, cy);
          cr->line_to(x0 + (n - 1) * step, cy);
          cr->stroke();
          cr->unset_dash();
        }
        color(cr, col);
        for (int i = 0; i < n; ++i) {
          cr->begin_new_sub_path();
          cr->arc(x0 + i * step, cy, (m.own_chain && i == 0) ? r + 1 : r, 0, 2 * M_PI);
        }
        cr->fill();
        x += g.chainW;
      }
      wd::draw(cr, g.foot, x, fy, m.foot_fg);
    }
  }

  bool on_button_press_event(GdkEventButton* e) override {
    px_ = e->x;
    py_ = e->y;
    return Painted::on_button_press_event(e);
  }

private:
  struct Geo {
    int width = -1, height = 0, dayH = 0, newH = 0, quoteH = 0, cards = 0;
    Layout day, newLabel, text, sender, qname, qtext, foot;
    Layout cname[WADA_DESK_CARDS], ckey[WADA_DESK_CARDS], cini[WADA_DESK_CARDS];
    double bx = 0, by = 0, bw = 0, bh = 0, tx = 0, ty = 0, footX = 0, footY = 0, chainW = 0;
    double cardW = 0, cardY = 0;
  };
  Geo geo_;
  std::vector<WadaDeskLink> links_;
  double px_ = 0, py_ = 0;

  // chatContactCardHeight, chatContactCardGap
  static int cardH() { return 2 * S.z(8) + S.z(38); }
  static int cardGap() { return S.z(8); }
  double cardTop(int c) const { return geo_.cardY + c * (cardH() + cardGap()); }

  int cardAt(double x, double y) const {
    for (int c = 0; c < geo_.cards; ++c)
      if (x >= geo_.tx && x < geo_.tx + geo_.cardW && y >= cardTop(c) && y < cardTop(c) + cardH()) return c;
    return -1;
  }

  // chatCreateContactCard: a panel with the accent's stripe down its left, the ball, the
  // name and the key's ends.
  void paintCard(const Cr& cr, int c) {
    const WadaDeskCard& k = m.cards[c];
    const double x = geo_.tx, y = cardTop(c), w = geo_.cardW, h = cardH();
    const double lw = T.high_contrast ? 2 : 1, r = S.z(8);
    rrect(cr, x, y, w, h, r);
    color(cr, T.panel);
    cr->fill();
    rrect(cr, x + lw / 2, y + lw / 2, w - lw, h - lw, r - lw / 2);
    color(cr, T.border);
    cr->set_line_width(lw);
    cr->stroke();
    rrect(cr, x + lw, y + lw, S.z(4), h - 2 * lw, S.z(2));
    color(cr, T.accent);
    cr->fill();
    const double as = S.z(38), ax = x + lw + S.z(8) + S.z(4), ay = y + lw + S.z(8);
    const char* glyph = k.type == 2 ? UI_ICON_RADIO_TOWER
                      : k.type == 3 ? UI_ICON_USERS
                      : k.type == 4 ? UI_ICON_THERMOMETER
                      : nullptr;
    if (k.avatar.emoji[0]) {
      avatar(cr, *this, k.avatar, ax, ay, as);
    } else {
      cr->begin_new_sub_path();
      cr->arc(ax + as / 2, ay + as / 2, as / 2, 0, 2 * M_PI);
      color(cr, k.avatar.bg);
      cr->fill();
      if (glyph) {
        icon(cr, *this, glyph, ax + as / 2, ay + as / 2, S.z(20), k.avatar.ink);
      } else {
        const Layout& l = geo_.cini[c];
        wd::draw(cr, l, std::round(ax + (as - layoutW(l)) / 2), std::round(ay + (as - layoutH(l)) / 2),
                 k.avatar.ink);
      }
    }
    const double tx = x + lw + S.z(58);
    wd::draw(cr, geo_.cname[c], tx, y + lw + S.z(6), T.text);
    wd::draw(cr, geo_.ckey[c], tx, y + lw + S.z(23), T.sub);
  }

  std::string markup() const {
    const std::string s = utf8(m.text);
    if (links_.empty()) return esc(s);
    std::string o;
    int at = 0;
    for (const auto& l : links_) {
      o += esc(s.substr(at, l.start - at));
      o += "<span foreground=\"" + hex(T.chat_link) + "\" underline=\"single\">" +
           esc(s.substr(l.start, l.end - l.start)) + "</span>";
      at = l.end;
    }
    o += esc(s.substr(at));
    return o;
  }

  void compute(int width) {
    if (geo_.width == width) return;
    Geo g;
    g.width = width;
    const int pad = S.z(6), gut = S.z(2);
    const int cw = std::max(S.z(60), width - 2 * pad);
    int y = 0;
    if (m.new_day && m.day_label[0]) {
      g.day = layout(*this, "<span letter_spacing=\"1024\">" + esc(upper(utf8(m.day_label))) + "</span>", f12(SEMI),
                     -1, 1, true);
      g.dayH = layoutH(g.day) + S.z(6);
      y += g.dayH;
    }
    if (divider) {
      g.newLabel = layout(*this, "<span letter_spacing=\"1024\">" + esc(upper(tr("New"))) + "</span>", f12(SEMI), -1,
                          1, true);
      g.newH = std::max(S.z(16), layoutH(g.newLabel)) + S.z(4);
      y += g.newH;
    }
    if (T.compact_chat) {
      std::string mk = "<span foreground=\"" + hex(T.chat_meta) + "\">" + esc(utf8(m.hhmm)) + "</span> ";
      if (m.cname[0])
        mk += "<span foreground=\"" + hex(m.cname_col) + "\" weight=\"600\">" + esc(utf8(m.cname)) + ":</span> ";
      mk += markup();
      if (m.ctail[0]) mk += " <span foreground=\"" + hex(m.ctail_fg) + "\">" + esc(utf8(m.ctail)) + "</span>";
      g.text = layout(*this, mk, f12(), cw - 2 * gut, 0, true);
      g.tx = pad + gut;
      g.ty = y + S.z(1);
      g.height = (int)g.ty + layoutH(g.text) + S.z(1) + S.z(4);
      geo_ = g;
      return;
    }
    const int padH = S.z(8), padV = S.z(5);
    const int maxB = cw * 80 / 100;
    const int innerMax = std::max(S.z(20), maxB - 2 * padH);
    g.text = layout(*this, markup(), f12(), innerMax, 0, true);
    int inner = layoutW(g.text);
    // chatContactContentHeight: the cards under the text (all of it, when there is none).
    const int textH = (m.text[0] || !m.contacts) ? layoutH(g.text) : 0;
    int cardsH = 0;
    g.cards = std::min<int>(m.contacts, WADA_DESK_CARDS);
    if (g.cards) {
      g.cardW = std::min(innerMax, S.z(320));
      inner = std::max(inner, (int)g.cardW);
      const int tw = std::max(1, (int)g.cardW - S.z(58) - S.z(8));
      for (int c = 0; c < g.cards; ++c) {
        const WadaDeskCard& k = m.cards[c];
        const size_t kl = strlen(k.key);
        const std::string ends =
            kl >= 12 ? "<" + std::string(k.key, 6) + "..." + std::string(k.key + kl - 6) + ">" : "";
        g.cname[c] = layout(*this, utf8(k.name), f14(SEMI), tw);
        g.ckey[c] = layout(*this, ends, f12(), tw);
        g.cini[c] = layout(*this, utf8(k.avatar.letters), f14(SEMI));
      }
      cardsH = (textH > 0 ? cardGap() : 0) + g.cards * cardH() + (g.cards - 1) * cardGap();
    }
    int top = padV;
    if (m.sender[0] && !m.outgoing) {
      g.sender = layout(*this, utf8(m.sender), f12(SEMI), innerMax);
      inner = std::max(inner, std::min(layoutW(g.sender), innerMax));
      top += lineH(*this, f12(SEMI)) + S.z(1);
    }
    if (m.has_quote) {
      const int qin = S.z(9);
      g.qname = layout(*this, utf8(m.quote_sender), f12(SEMI), std::max(S.z(10), innerMax - qin - S.z(4)));
      g.qtext = layout(*this, utf8(m.quote_text), f12(), std::max(S.z(10), innerMax - qin - S.z(4)));
      const int qw = std::max(layoutW(g.qname), layoutW(g.qtext)) + qin + S.z(4);
      inner = std::max(inner, std::min(qw, innerMax));
      g.quoteH = S.z(4) + lineH(*this, f12(SEMI)) + lineH(*this, f12());
      top += g.quoteH + S.z(4);
    }
    inner = std::max(inner, S.z(8));
    g.bw = inner + 2 * padH;
    g.bh = top + textH + cardsH + padV;
    g.bx = m.outgoing ? width - pad - gut - g.bw : pad + gut;
    g.by = y;
    g.tx = g.bx + padH;
    g.ty = g.by + top;
    g.cardY = g.ty + textH + (textH > 0 ? cardGap() : 0);
    y += (int)g.bh;
    if (m.foot[0]) {
      g.foot = layout(*this, utf8(m.foot), f12(), cw);
      if (m.dots) {
        const int n = m.dots + (m.own_chain ? 1 : 0);
        g.chainW = (n - 1) * S.sc(6) + S.sc(5) + 6;
      }
      const double total = g.chainW + layoutW(g.foot);
      g.footX = m.outgoing ? std::round(g.bx + g.bw - total) : g.bx;
      g.footY = y + S.z(2);
      y = (int)g.footY + layoutH(g.foot);
    }
    g.height = y + S.z(4);
    geo_ = g;
  }

  // The link under the pointer, if it is on one.
  bool linkAt(double x, double y, WadaDeskLink& link) {
    if (links_.empty() || !geo_.text) return false;
    int index = 0, trailing = 0;
    const int lx = (int)((x - geo_.tx) * PANGO_SCALE), ly = (int)((y - geo_.ty) * PANGO_SCALE);
    if (lx < 0 || ly < 0 || !geo_.text->xy_to_index(lx, ly, index, trailing)) return false;
    // In compact mode the line starts with the time and the name: the text's own offset.
    const std::string s = utf8(m.text);
    const std::string all = geo_.text->get_text();
    const size_t off = T.compact_chat ? all.find(s) : 0;
    if (off == std::string::npos) return false;
    const int at = index - (int)off;
    for (const auto& l : links_)
      if (at >= l.start && at < l.end) {
        link = l;
        return true;
      }
    return false;
  }

  std::string linkText(const WadaDeskLink& l) const { return utf8(m.text).substr(l.start, l.end - l.start); }

  // bubbleChatLinkTapCb: a web address opens in the browser, coordinates on the map, a
  // hashtag its channel.
  void follow(const WadaDeskLink& l) {
    if (l.kind == WADA_DESK_LINK_COORD) showOnMap(l.lat, l.lon);
    else if (l.kind == WADA_DESK_LINK_HASHTAG) openHashtag(linkText(l));
    else openLink(linkText(l));
  }

  void clicked() {
    WadaDeskLink l{};
    if (linkAt(px_, py_, l)) {
      follow(l);
      return;
    }
    const int card = cardAt(px_, py_);
    if (card >= 0) {
      openCard(m.cards[card]);
      return;
    }
    // bubbleContactTupleTapCb: a compact line has no card to tap, so the line opens it.
    if (T.compact_chat && m.contacts && !m.resend) {
      openCard(m.cards[0]);
      return;
    }
    if (m.resend) menu(nullptr);
  }

  void menu(const GdkEvent* ev) {
    std::vector<MenuItem> items;
    WadaDeskMsgMenu mm{};
    wadaDeskMsgMenu(m.ring, mm);
    auto insert = [](const char* t) {
      return [s = std::string(t)] {
        if (s_composerInsert) s_composerInsert(s);
      };
    };
    if (mm.ack) items.push_back({tr("Ack"), insert(mm.ack_text)});
    if (mm.mention) {
      std::string who = utf8(mm.mention_text);
      if (who.size() > 4) who = "@" + who.substr(2, who.size() - 4);   // "@[name] " -> "@name"
      items.push_back({who, insert(mm.mention_text)});
    }
    MenuItem copy;
    copy.text = tr("Copy");
    copy.fn = [text = utf8(m.text)] { Gtk::Clipboard::get()->set_text(text); };
    items.push_back(copy);
    WadaDeskLink l{};
    if (ev && linkAt(px_, py_, l)) {
      if (l.kind == WADA_DESK_LINK_COORD) {
        MenuItem map;
        map.text = tr("Show on map");
        map.fn = [lat = l.lat, lon = l.lon] { showOnMap(lat, lon); };
        items.push_back(map);
      } else if (l.kind == WADA_DESK_LINK_HASHTAG) {
        MenuItem channel;
        channel.text = std::string("#  ") + tr("Channel");
        channel.fn = [tag = linkText(l)] { openHashtag(tag); };
        items.push_back(channel);
      } else {
        const std::string url = linkText(l);
        MenuItem open, copyLink;
        open.text = tr("Open link");
        open.fn = [url] { openLink(url); };
        copyLink.text = tr("Copy link");
        copyLink.fn = [url] { Gtk::Clipboard::get()->set_text(url); };
        items.push_back(open);
        items.push_back(copyLink);
      }
    }
    for (int c = 0; c < std::min<int>(m.contacts, WADA_DESK_CARDS); ++c) {
      MenuItem add;
      add.text = "+  " + (m.contacts > 1 ? utf8(m.cards[c].name) : tr("Contact"));
      add.fn = [card = m.cards[c]] { openCard(card); };
      items.push_back(add);
    }
    items.push_back({tr("Info"), [ring = m.ring] { messageInfo(ring); }});
    if (mm.block) {
      items.push_back({tr("Block"), [ring = m.ring] {
                         wadaDeskMsgBlockSender(ring);
                         if (win()) win()->poke();
                       }});
    }
    if (mm.resend) {
      MenuItem again;
      again.text = tr("Resend");
      again.fn = [ring = m.ring] {
        wadaDeskResend(ring);
        if (win()) win()->poke();
      };
      items.push_back(again);
    }
    MenuItem sep;
    sep.separator = true;
    items.push_back(sep);
    MenuItem del;
    del.text = tr("Delete");
    del.fn = [ring = m.ring] {
      if (!win()) return;
      confirm(*win(), tr("Delete this message?"), tr("Delete"), true, [ring] {
        wadaDeskDeleteMessage(ring);
        if (win()) win()->poke();
      });
    };
    items.push_back(del);
    popupMenu(*this, items, ev);
  }
};

// The conversation's header: its icon, name and the line under it, the clock at the right.
class ConvHeader : public Painted {
public:
  std::string name, sub;
  WadaDeskAvatar av{};
  bool have = false;

protected:
  int heightFor(int) override {
    return std::max(S.sc(44), lineH(*this, f14(SEMI)) + lineH(*this, f12()) + S.z(10));
  }
  void paint(const Cr& cr, int w, int h) override {
    const int avs = S.sc(24);
    const double cy = h / 2.0;
    int x = 0;
    if (have) {
      avatar(cr, *this, av, x, std::round(cy - avs / 2.0), avs);
      x += avs + S.z(10);
    }
    char clk[32] = "";
    const bool set = wadaDeskClock(clk, sizeof clk);
    Layout cl = layout(*this, utf8(clk), f12(SEMI));
    const bool clock = Split::narrow();   // beside the list the status bar shows it
    const int cx = clock ? w - S.z(14) - layoutW(cl) : w;
    if (clock) wd::draw(cr, cl, cx, S.z(6), set ? T.text : T.warn);
    const int tw = std::max(S.z(40), cx - S.z(12) - x);
    Layout nl = layout(*this, name, f14(SEMI), tw);
    Layout sl = layout(*this, sub, f12(), tw);
    const int th = layoutH(nl) + (sub.empty() ? 0 : layoutH(sl));
    const double ty = std::round(cy - th / 2.0);
    wd::draw(cr, nl, x, ty, T.text);
    if (!sub.empty()) wd::draw(cr, sl, x, ty + layoutH(nl), T.sub);
  }
};

class ConvPageImpl : public ConvPage {
public:
  ConvPageImpl(std::function<Gtk::Button*()> list, std::function<void(Gtk::Widget&)> narrowOnly)
      : listButton_(std::move(list)), narrowOnly_(std::move(narrowOnly)) {}
  ~ConvPageImpl() override {
    unpin();
    s_composerInsert = nullptr;
  }

  void build() override {
    unpin();
    if (tv_) draft_ = text();
    clear();
    rows_.clear();
    valid_ = false;
    tv_ = nullptr;

    auto* hdr = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(4)));
    hdr->set_margin_start(S.z(6));
    auto* back = iconButton(UI_ICON_CHEVRON_LEFT, tr("Back") + "  (Esc)", "flat");
    back->set_valign(Gtk::ALIGN_CENTER);
    back->set_size_request(S.z(34), S.z(34));
    back->signal_clicked().connect([] {
      if (win()) win()->closeConv();
    });
    header_ = Gtk::manage(new ConvHeader());
    header_->on_menu = [h = header_](GdkEventButton* e) {   // the in-chat cog: the same sheet
      const int idx = wadaDeskActiveThread();
      if (idx >= 0) threadMenu(*h, idx, (const GdkEvent*)e);
    };
    hdr->pack_start(*back, false, false);
    hdr->pack_start(*listButton_(), false, false);
    narrowOnly_(*back);   // beside the list there is nothing to go back to
    hdr->pack_start(*header_, true, true);
    pack_start(*hdr, false, false);

    sw_ = scroller();
    list_ = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_VERTICAL, 0));
    list_->set_valign(Gtk::ALIGN_START);
    list_->set_margin_top(S.z(2));
    sw_->add(*list_);
    list_->set_focus_vadjustment(sw_->get_vadjustment());
    sw_->signal_scroll_event().connect([this](GdkEventScroll*) {
      unpin();
      return false;
    }, false);
    // ... and a drag of the content (nativeScrolling's, as every list's).
    dragScroll(*sw_, [this] { unpin(); });
    pack_start(*sw_, true, true);

    // The composer: quick replies, the field, emoji, send
    auto* row = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, S.z(8)));
    row->set_margin_start(S.z(10));
    row->set_margin_end(S.z(10));
    row->set_margin_top(S.z(4));
    row->set_margin_bottom(S.z(8));
    auto* qr = iconButton(UI_ICON_MESSAGE_SQUARE_TEXT, tr("Quick replies"), "flat");
    qr->set_valign(Gtk::ALIGN_CENTER);
    qr->set_size_request(S.z(34), S.z(34));
    qr->signal_clicked().connect([this, qr] { quickReplies(*qr); });
    auto* field = Gtk::manage(new Gtk::Box(Gtk::ORIENTATION_HORIZONTAL, 0));
    addClass(*field, "composer");
    field->set_valign(Gtk::ALIGN_CENTER);
    auto* ov = Gtk::manage(new Gtk::Overlay());
    auto* tsw = Gtk::manage(new Gtk::ScrolledWindow());
    tsw->set_policy(Gtk::POLICY_NEVER, Gtk::POLICY_AUTOMATIC);
    tsw->set_propagate_natural_height(true);
    tsw->set_max_content_height(4 * lineH(*this, f14()) + S.z(4));
    tsw->set_shadow_type(Gtk::SHADOW_NONE);
    tv_ = Gtk::manage(new Gtk::TextView());
    s_composerInsert = [this](const std::string& t) {
      if (!tv_) return;
      auto buf = tv_->get_buffer();
      const auto at = buf->get_insert()->get_iter();
      buf->select_range(at, at);   // never replace a stray selection (taClearSelection)
      buf->insert_at_cursor(t);
      tv_->grab_focus();
    };
    tv_->set_wrap_mode(Gtk::WRAP_WORD_CHAR);
    tv_->set_accepts_tab(false);
    tv_->set_hexpand(true);
    tv_->set_top_margin(S.z(3));
    tv_->set_bottom_margin(S.z(3));
    addClass(*tv_, "f14");
    tsw->add(*tv_);
    hint_ = label("", "composer-hint f14");
    hint_->set_valign(Gtk::ALIGN_CENTER);
    hint_->set_halign(Gtk::ALIGN_START);
    hint_->set_ellipsize(Pango::ELLIPSIZE_END);
    ov->add(*tsw);
    addPassThrough(*ov, *hint_);
    ov->set_hexpand(true);
    field->pack_start(*ov, true, true);
    auto* emoji = iconButton(UI_ICON_SMILE, tr("Emoji"), "flat");
    emoji->set_valign(Gtk::ALIGN_CENTER);
    emoji->set_size_request(S.z(34), S.z(34));
    emoji->signal_clicked().connect([this] {
      tv_->grab_focus();
      g_signal_emit_by_name(G_OBJECT(tv_->gobj()), "insert-emoji");
    });
    auto* send = iconButton(UI_ICON_ARROW_UP, tr("Send"), "accent");
    send->set_valign(Gtk::ALIGN_CENTER);
    send->set_size_request(S.z(30), S.z(30));
    send->signal_clicked().connect([this] { this->send(); });
    row->pack_start(*qr, false, false);
    row->pack_start(*field, true, true);
    row->pack_start(*emoji, false, false);
    row->pack_start(*send, false, false);
    pack_start(*row, false, false);

    auto buf = tv_->get_buffer();
    buf->set_text(draft_);
    buf->signal_changed().connect([this] { changed(); });
    tv_->signal_key_press_event().connect([this](GdkEventKey* e) { return composerKey(e); }, false);
    show_all();
    syncHint();
  }

  void opened() override {
    const int idx = wadaDeskActiveThread();
    if (idx != cur_) {
      if (cur_ >= 0) drafts_[cur_] = text();
      cur_ = idx;
      setText(drafts_.count(idx) ? drafts_[idx] : std::string());
    }
    refreshHeader();
    // The "New" divider stays above the first message that was unread on opening.
    const int n = load();
    divSeq_ = 0;
    const int ua = wadaDeskUnreadAtOpen();
    if (ua > 0 && n > 0) {
      const int di = std::max(0, n - ua);
      if (di < n) divSeq_ = msgs_[di].seq;
    }
    fill(n);
    valid_ = false;
    if (divSeq_) scrollToDivider();
    else         scrollEnd();
  }

  void focusComposer() override {
    if (tv_) tv_->grab_focus();
  }

  void update(const WadaDeskGens& g, bool force) override {
    if (wadaDeskActiveThread() < 0) {
      if (win() && win()->convOpen()) win()->closeConv();
      return;
    }
    const bool head = force || !valid_ || g.threads != drawn_.threads || g.contacts != drawn_.contacts;
    const bool body = force || !valid_ || g.timeline != drawn_.timeline;
    drawn_ = g;
    valid_ = true;
    if (head) refreshHeader();
    if (body) {
      // Opening holds the view on the "New" divider: the first update comes before the page
      // has its size, when the view only seems to be at the end.
      const bool end = !pinDiv_ && atEnd();
      fill(load());
      if (end || force) scrollEnd();
    }
  }

  void tick() override {
    if (header_) header_->queue_draw();
  }

protected:
  // A new width wraps the messages anew: the view stays on the message it was on, or at
  // the end.
  void on_size_allocate(Gtk::Allocation& a) override {
    if (sw_ && width_ > 1 && a.get_width() != width_ && !rows_.empty() && !pin_.connected()) {
      const double at = sw_->get_vadjustment()->get_value();
      MsgRow* top = nullptr;
      double into = 0;
      for (MsgRow* r : rows_) {
        int x = 0, y = 0;
        if (!r->translate_coordinates(*list_, 0, 0, x, y)) break;
        const int h = std::max(1, r->get_allocated_height());
        if (y + h <= at) continue;
        top = r;
        into = (at - y) / h;
        break;
      }
      if (atEnd() || !top) {
        scrollEnd();
      } else {
        pin([this, top, into, at] {
          int x = 0, y = 0;
          if (std::find(rows_.begin(), rows_.end(), top) == rows_.end() ||
              !top->translate_coordinates(*list_, 0, 0, x, y))
            return at;
          return y + into * top->get_allocated_height();
        });
      }
    }
    width_ = a.get_width();
    ConvPage::on_size_allocate(a);
  }

private:
  std::function<Gtk::Button*()> listButton_;
  std::function<void(Gtk::Widget&)> narrowOnly_;
  int width_ = 0;
  ConvHeader* header_ = nullptr;
  Gtk::ScrolledWindow* sw_ = nullptr;
  Gtk::Box* list_ = nullptr;
  Gtk::TextView* tv_ = nullptr;
  Gtk::Label* hint_ = nullptr;
  std::vector<MsgRow*> rows_;
  std::vector<WadaDeskMsg> msgs_;
  std::map<int, std::string> drafts_;
  std::string draft_;
  int cur_ = -1;
  uint32_t divSeq_ = 0;
  sigc::connection pin_, unpin_;   // pin(): the view held while new rows find their size
  bool pinDiv_ = false;            // ... on the "New" divider
  gint64 pinEnd_ = 0;
  WadaDeskGens drawn_{};
  bool valid_ = false, capping_ = false;

  int load() {
    const int cap = std::max(16, wadaDeskMsgCap());
    if ((int)msgs_.size() < cap) msgs_.resize(cap);
    return std::max(0, wadaDeskMessages(msgs_.data(), cap));
  }

  void fill(int n) {
    while ((int)rows_.size() > n) {
      list_->remove(*rows_.back());
      delete rows_.back();   // remove() leaves a managed widget to us (Page::clear)
      rows_.pop_back();
    }
    while ((int)rows_.size() < n) {
      auto* r = Gtk::manage(new MsgRow());
      list_->pack_start(*r, false, false);
      r->show();
      rows_.push_back(r);
    }
    for (int i = 0; i < n; ++i) rows_[i]->set(msgs_[i], divSeq_ && msgs_[i].seq == divSeq_);
  }

  void refreshHeader() {
    const int idx = wadaDeskActiveThread();
    bool channel = false;
    char name[WADA_DESK_NAME] = "", shown[WADA_DESK_SHOWN] = "";
    if (idx >= 0 && wadaDeskThreadName(idx, &channel, name, sizeof name, shown, sizeof shown)) {
      header_->name = utf8(shown[0] ? shown : name);
      wadaDeskAvatar(name, channel || wadaDeskActiveIsRoom(), header_->av);
      header_->have = true;
    } else {
      header_->name.clear();
      header_->have = false;
    }
    char sub[96] = "";
    wadaDeskActiveSubtitle(sub, sizeof sub);
    header_->sub = utf8(sub);
    header_->queue_resize();
    header_->queue_draw();
    syncHint();
  }

  bool atEnd() {
    auto a = sw_->get_vadjustment();
    return a->get_value() + a->get_page_size() >= a->get_upper() - S.z(12);
  }

  // Holds the view where `where` says while the new rows find their size: until the sizes
  // settle (no change for 400 ms), two seconds at most. Scrolling by hand lets go.
  void pin(std::function<double()> where, bool divider = false) {
    unpin();
    auto a = sw_->get_vadjustment();
    auto go = [a, where] {
      const double top = std::max(0.0, a->get_upper() - a->get_page_size());
      a->set_value(std::clamp(where(), 0.0, top));
    };
    go();
    pinDiv_ = divider;
    pinEnd_ = g_get_monotonic_time() + 2000000;
    pin_ = a->signal_changed().connect([this, go] {
      go();
      settle();
    });
    settle();
  }
  void settle() {
    unpin_.disconnect();
    const gint64 left = std::clamp<gint64>((pinEnd_ - g_get_monotonic_time()) / 1000, 0, 400);
    unpin_ = Glib::signal_timeout().connect([this] {
      pin_.disconnect();
      pinDiv_ = false;
      return false;
    }, (unsigned)left);
  }
  void unpin() {
    pin_.disconnect();
    unpin_.disconnect();
    pinDiv_ = false;
  }

  void scrollEnd() {
    auto a = sw_->get_vadjustment();
    pin([a] { return a->get_upper(); });
  }

  // The row under the "New" divider: rows_ holds only the rows in the list now.
  MsgRow* dividerRow() const {
    MsgRow* row = nullptr;
    for (MsgRow* r : rows_)
      if (r->divider) row = r;
    return row;
  }

  void scrollToDivider() {
    if (!dividerRow()) {
      scrollEnd();
      return;
    }
    pin([this] {
      MsgRow* row = dividerRow();   // each time: fill() may have taken the row away since
      int x = 0, y = 0;
      if (!row || !row->translate_coordinates(*list_, 0, 0, x, y)) return 1e9;
      return (double)y - S.z(24);
    }, true);
  }

  std::string text() const { return tv_ ? std::string(tv_->get_buffer()->get_text(false)) : draft_; }
  void setText(const std::string& s) {
    if (tv_) tv_->get_buffer()->set_text(s);
    else     draft_ = s;
  }

  void syncHint() {
    if (!hint_) return;
    hint_->set_text(fmt1(TR("Message %s"), header_ ? header_->name : std::string()));
    hint_->set_visible(text().empty());
  }

  void changed() {
    if (capping_) return;
    auto buf = tv_->get_buffer();
    const std::string s = buf->get_text(false);
    if ((int)s.size() > WADA_DESK_MAX_TEXT_CHARS) {   // what one message carries, in bytes
      size_t cut = WADA_DESK_MAX_TEXT_CHARS;
      while (cut > 0 && ((unsigned char)s[cut] & 0xC0) == 0x80) --cut;
      capping_ = true;
      buf->erase(buf->get_iter_at_offset((int)g_utf8_strlen(s.c_str(), (gssize)cut)), buf->end());
      capping_ = false;
      if (auto d = get_display()) d->beep();
    }
    hint_->set_visible(buf->size() == 0);
  }

  bool composerKey(GdkEventKey* e) {
    if (e->keyval != GDK_KEY_Return && e->keyval != GDK_KEY_KP_Enter && e->keyval != GDK_KEY_ISO_Enter) return false;
    const guint m = e->state & gtk_accelerator_get_default_mod_mask();
    if (cmdKey(e->state)) {
      send();
      return true;
    }
    if (m == 0 && wadaDeskSetting(WADA_DESK_SET_ENTER_SENDS)) {
      send();
      return true;
    }
    return false;   // Shift+Enter, or Enter while it adds a line
  }

  void send() {
    std::string s = text();
    while (!s.empty() && isspace((unsigned char)s.back())) s.pop_back();
    size_t a = 0;
    while (a < s.size() && (s[a] == '\n' || s[a] == '\r')) ++a;
    s.erase(0, a);
    if (s.empty()) return;
    if (!wadaDeskSend(s.c_str())) return;   // the app's toast says why
    setText("");
    drafts_.erase(cur_);
    divSeq_ = 0;
    valid_ = false;
    if (win()) win()->poke();
    scrollEnd();
  }

  void quickReplies(Gtk::Widget& at) {
    std::vector<MenuItem> items;
    for (int i = 0; i < kQuickReplies; ++i) {
      char b[kQuickReplyMax] = "";
      if (touchPrefsGetQuickReply(i, b, sizeof b) <= 0 || !b[0]) continue;
      MenuItem it;
      it.text = utf8(b);
      it.fn = [this, t = it.text] {
        if (!tv_) return;
        tv_->get_buffer()->insert_at_cursor(t);
        tv_->grab_focus();
      };
      items.push_back(it);
    }
    if (items.empty()) {
      MenuItem none;
      none.text = tr("No quick replies yet");
      none.sensitive = false;
      items.push_back(none);
    }
    popupMenu(at, items);
  }
};

ConvPage* makeConv(std::function<Gtk::Button*()> list, std::function<void(Gtk::Widget&)> narrowOnly) {
  return Gtk::manage(new ConvPageImpl(std::move(list), std::move(narrowOnly)));
}

// ---- The tab: the list and the open conversation ---------------------------------------
class ChatsTab : public ChatsBase {
public:
  ChatsTab()
      : conv_(makeConv([this] { return split_.listButton(); }, [this](Gtk::Widget& w) { split_.narrowOnly(w); })),
        split_(list_, *conv_) {
    pack_start(split_, true, true);
    split_.show();
    show();
  }
  void build() override {
    list_.build();
    conv_->build();
    split_.setEmpty(tr("Pick a chat"));
    split_.lay();
  }
  void update(const WadaDeskGens& g, bool force) override {
    list_.update(g, force);
    if (win() && win()->convOpen()) conv_->update(g, force);
  }
  void tick() override {
    if (win() && win()->convOpen()) conv_->tick();
  }
  bool back() override { return split_.closeList(); }
  void left() override { split_.closeList(); }

  void convOpened(bool again) override {
    split_.closeList();
    if (!again) conv_->opened();
    split_.picked(true);
    conv_->focusComposer();
    list_.queue_draw();   // the open one is marked
  }
  void convClosed() override {
    split_.picked(false);
    list_.queue_draw();
  }

private:
  ChatList list_;
  ConvPage* conv_;
  Split split_;
};

ChatsBase* makeChats() { return Gtk::manage(new ChatsTab()); }

}  // namespace wd
