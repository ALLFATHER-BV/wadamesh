// SPDX-License-Identifier: GPL-3.0-or-later
// The GTK desktop front end's window onto the app (#980).
//
// The GTK build (web/gtk, WADA_GTK) runs the same UITask as every other build, with
// its LVGL screens kept off the display, and draws its own screens from what this
// header hands out: plain data and calls, nothing of LVGL or Arduino, so the GTK
// sources never need the compat headers. Colours are 0xRRGGBB, worked out by the
// same code the LVGL screens use (UITask.cpp), so both follow every theme and look
// setting the same way. Implemented at the end of UITask.cpp, under WADA_GTK.
//
// Everything here runs on the GTK main loop, which is also the thread that pumps
// the app (web/gtk/main_gtk.cpp), so nothing needs locking.
#pragma once

#include <stddef.h>
#include <stdint.h>

constexpr int WADA_DESK_NAME   = 33;    // thread and contact names (UITask::MAX_THREAD_NAME + 1)
constexpr int WADA_DESK_SHOWN  = 72;    // a name as shown: a nickname, or the name
constexpr int WADA_DESK_SENDER = 32;    // sender names (UITask::MAX_SENDER_NAME + 1)
constexpr int WADA_DESK_TEXT   = 176;   // message text (UITask::MAX_MSG_TEXT + 1, and a little room)
constexpr int WADA_DESK_MAX_THREADS = 48;   // UITask::MAX_UI_THREADS
constexpr int WADA_DESK_MAX_TEXT_CHARS = 160;   // what the composer takes (UITask::MAX_MSG_TEXT)
constexpr int WADA_DESK_TABS = 5;       // Chats, Contacts, Home, Map, Settings (the LVGL tab order)

enum : uint8_t {   // UITask::DELIV_*
  WADA_DESK_DELIV_NONE = 0, WADA_DESK_DELIV_SENT = 1, WADA_DESK_DELIV_DELIVERED = 2,
  WADA_DESK_DELIV_FAILED = 3,
};
enum : uint8_t {   // ADV_TYPE_*
  WADA_DESK_TYPE_CHAT = 1, WADA_DESK_TYPE_REPEATER = 2, WADA_DESK_TYPE_ROOM = 3,
  WADA_DESK_TYPE_SENSOR = 4,
};
enum : uint8_t {   // Chats: which threads (the LVGL list's filter chips)
  WADA_DESK_THREADS_ALL = 0, WADA_DESK_THREADS_CHANNELS = 1, WADA_DESK_THREADS_DIRECT = 2,
};
enum : uint8_t {   // Contacts: the category filter (as the LVGL list's chips)
  WADA_DESK_CT_ALL = 0, WADA_DESK_CT_REPEATERS = 1, WADA_DESK_CT_PEERS = 2,
  WADA_DESK_CT_FAVOURITES = 3, WADA_DESK_CT_GPS = 4, WADA_DESK_CT_DIRECT = 5,
  WADA_DESK_CT_ROOMS = 6,
};
enum : uint8_t {   // Contacts: the sort (CONTACTS_SORT_*)
  WADA_DESK_SORT_AZ = 0, WADA_DESK_SORT_LAST_HEARD = 1, WADA_DESK_SORT_LAST_MSG = 2,
  WADA_DESK_SORT_DISTANCE = 3, WADA_DESK_SORT_HOPS = 4, WADA_DESK_SORTS = 5,
};

// ---- Theme -----------------------------------------------------------------------
// Settings > Theme as it stands: the mode, the look and every colour token.
struct WadaDeskTheme {
  bool day, high_contrast;        // Day theme; a high-contrast theme
  bool more;                      // MORE COLORS! (the look's colours are on)
  uint8_t style;                  // TOUCH_LOOK_*: 0 Regular, 1 Neon, 2 Pastel, 3 Phosphor
  bool neon, pastel, phosphor;    // style, when `more` is on
  bool rainbow;                   // Taste the rainbow
  bool muted;                     // the muted look
  bool initials;                  // Chat icons: initials, not glyphs
  bool colorful_bubbles;          // bubbles in the sender's colour
  bool compact_chat;              // compact rows and chat lines
  bool clock12h;
  bool use_miles;
  bool glass;                     // cards are glass over the background
  uint8_t ui_scale;               // Display > Text size: 0 Normal, 1 Large, 2 Huge
  uint8_t bg_kind;                // TOUCH_BG_* (0 aurora, 1 moving aurora, 2 colour, 3 picture), 0xFF plain
  uint8_t tint;                   // how much of a hue a tinted tile takes (0..255)
  uint32_t bg, panel, raised, text, sub, tertiary, hair, glow, on_glow;
  uint32_t accent, accent_press, on_accent, accent_surface, accent_border;
  uint32_t chat_text, chat_meta, chat_link, chat_sent_bg, chat_recv_bg, chat_mention_bg;
  uint32_t mention, mention_bg, link;
  uint32_t ok, ok_text, warn, warn_text, danger, danger_text, info;
  uint32_t border, field, control, control_pressed, control_disabled;
  uint32_t secondary_action, track;
  uint32_t hue[6];                // HUE_MSG, PEOPLE, PLACE, RADIO, SYS, DEVICE
  // The tab bar's icons, selected (and the bar under it) and not, per tab.
  uint32_t tab_on[WADA_DESK_TABS], tab_off[WADA_DESK_TABS];
  char bg_image[160];             // the picture (bg_kind 3) as Settings names it; "" if none
};
void wadaDeskTheme(WadaDeskTheme& out);
// Re-reads the theme settings (after the Preferences window changed one).
void wadaDeskThemeReload();
// The window's background (Settings > Theme > Background) as w x h pixels, 0xRRGGBB:
// the aurora (at `phase`, seconds; the moving one changes with it) or the picture,
// dimmed as set. False when the background is one plain colour (WadaDeskTheme::bg).
bool wadaDeskBackground(float phase, int w, int h, uint32_t* out_rgb);
bool wadaDeskBackgroundMoves();                  // the moving aurora: redraw it now and then
// Blends a toward b: t 0 = all a, 255 = all b (the LVGL screens' rgbMix).
uint32_t wadaDeskMix(uint32_t a, uint32_t b, uint8_t t);
// Taste the rainbow: item i of n around the colour wheel, in the look's strength.
uint32_t wadaDeskRainbow(int i, int n);

// ---- Avatars ---------------------------------------------------------------------
// A conversation's or a contact's icon: the glyph (a few lit dots on a 3x3 grid,
// joined by lines, from a hash of the name), or two letters on a disc in the name's
// colour (Chat icons: Initials), or an emoji picked for it. The GTK side draws the
// glyph from `code` exactly as UITask.cpp's glyphDrawCb does:
//   count = code & 7, star = code & 8, cell k = (code >> (4 + 4k)) & 15 (0..8, row-major).
struct WadaDeskAvatar {
  bool initials;                  // letters, not the glyph
  bool square;                    // a rounded square (channel, repeater, room, sensor), else round
  uint32_t bg;                    // the disc or tile
  uint32_t ink;                   // the letters, or the glyph's lit dots and lines
  uint32_t off;                   // the glyph's unlit dots
  bool edge_on;                   // Neon: a thin ring in `edge`
  uint32_t edge;
  uint32_t code;                  // the glyph
  char letters[12];               // the initials
  char emoji[24];                 // drawn instead of either, when set
  bool emoji_text;                // the emoji is a text symbol (★, ♥), drawn in `emoji_ink`,
  uint32_t emoji_ink;             // not a colour emoji
};
void wadaDeskAvatar(const char* name, bool square, WadaDeskAvatar& out);
uint32_t wadaDeskNameColor(const char* name);   // a sender name's colour (lookNameColor)
uint32_t wadaDeskNameInk(const char* name);     // its ink on a tinted ground (lookNameInk)

// ---- Chats -----------------------------------------------------------------------
struct WadaDeskThread {
  int idx;                        // the thread's slot (what the other calls take)
  bool channel, room;
  uint16_t unread;
  bool mention;                   // an unread @mention of me
  bool unreplied;                 // waiting for my reply
  uint32_t ts;
  char name[WADA_DESK_NAME];      // as stored (what per-thread settings are keyed on)
  char shown[WADA_DESK_SHOWN];    // as listed: the contact's nickname, or the name
  char time[24];                  // the row's time ("" for none)
  uint32_t row_hue;               // the row's colour: an unread row's tint, time and count
  bool unread_card;               // unread: a card tinted `unread_bg`...
  uint32_t unread_bg;
  bool unread_edge;               // ...or (Neon) an outline in row_hue
  uint32_t pill_bg, pill_fg;      // the unread count
  bool have_last, last_out;       // a last message; mine
  uint8_t last_deliv;             // its delivery (my direct message)
  char preview[160];              // "Sender: text" or the text, on one line
  char route[24];                 // a direct chat: how their last message came ("direct", "2 hops")
  WadaDeskAvatar avatar;
};
// The Chats list, newest first, as the LVGL list shows it: `filter` WADA_DESK_THREADS_*,
// `unread_mode` TOUCH_CHATS_* (all, unread, unread or unreplied). *empty gets the text
// to show when nothing is listed. Returns the row count.
int wadaDeskThreads(uint8_t filter, uint8_t unread_mode, WadaDeskThread* out, int max,
                    const char** empty);
uint8_t wadaDeskChatsUnreadMode();              // persisted (Chats > All / Unread / Unreplied)
void    wadaDeskSetChatsUnreadMode(uint8_t mode);
int     wadaDeskUnreadTotal();
bool    wadaDeskThreadName(int idx, bool* channel, char* name, size_t cap, char* shown, size_t shown_cap);

// What a thread's long-press sheet offers (openThreadActionSheet).
enum : uint8_t { WADA_DESK_MUTE_MSG = 1, WADA_DESK_MUTE_MEN = 2 };   // TOUCH_CHMUTE_*
struct WadaDeskThreadMenu {
  bool channel, room;
  bool dismiss;                   // waiting on my reply, not dismissed yet
  bool has_icon;                  // a chat icon was picked
  uint8_t mute;                   // WADA_DESK_MUTE_*
  char shown[WADA_DESK_SHOWN];    // the sheet's title
};
bool wadaDeskThreadMenu(int idx, WadaDeskThreadMenu& out);
// Its plain actions, done as the sheet's rows do them, with their toasts. Delete history
// and Delete chat / Remove channel go without asking: the caller has asked.
enum : uint8_t {
  WADA_DESK_TH_MARK_READ, WADA_DESK_TH_DISMISS, WADA_DESK_TH_MUTE_MSG, WADA_DESK_TH_MUTE_MEN,
  WADA_DESK_TH_RELOGIN, WADA_DESK_TH_JOIN, WADA_DESK_TH_RESET_PATH, WADA_DESK_TH_ICON_RESET,
  WADA_DESK_TH_CLEAR_HISTORY, WADA_DESK_TH_DELETE,
};
bool wadaDeskThreadAction(int idx, uint8_t action);
bool wadaDeskThreadSetIcon(int idx, const char* emoji);    // threadSheetIconPicked
int  wadaDeskEmojiChoices(const char* const** items);       // the emoji sheet's set
// A channel thread's secret in hex (Share secret), and its region scope: as set ("" for
// the default) and the default. Setting it takes what chanScopeSaveCb takes; false, with
// a toast, when it is not a region name.
bool wadaDeskChannelSecret(int idx, char hex[33]);
bool wadaDeskChannelScope(int idx, char* cur, size_t cur_cap, char* def, size_t def_cap);
bool wadaDeskChannelSetScope(int idx, const char* scope);
// Blocked users (openBlockedUsersModal): blocked keys, then blocked names. Unblock takes
// the entry and its twin, as the page's buttons do.
struct WadaDeskBlocked { bool by_name; int index; char name[40]; };
int  wadaDeskBlockedList(WadaDeskBlocked* out, int max);
void wadaDeskUnblock(const WadaDeskBlocked& b);
// A room's password prompt (openAdminLoginPrompt), wherever it was opened: its Join,
// or a re-login the server refused. Take it to show it; submit or cancel it after.
struct WadaDeskLogin {
  char title[48];
  char hint[96];                  // why it opened, or the stock hint
  char saved[16];                 // a remembered password
};
bool wadaDeskTakeLogin(WadaDeskLogin& out);
void wadaDeskLoginSubmit(const char* password, bool remember);
void wadaDeskLoginCancel();
int  wadaDeskTakeOpenThread();    // a thread to open (a room just joined), or -1

// ---- A conversation ----------------------------------------------------------------
// A contact shared in a message (ChatContactTuple), shown as a card under its text.
struct WadaDeskCard {
  uint8_t type;                   // 1 companion, 2 repeater, 3 room, 4 sensor
  char name[32];
  char key[65];                   // the public key in hex
  WadaDeskAvatar avatar;          // the card's ball: the name's hue for a companion, else slate
};
constexpr int WADA_DESK_CARDS = 2;   // all a message's text has room for

struct WadaDeskMsg {
  int ring;                       // its message-ring slot
  uint32_t seq, ts;
  bool outgoing;
  uint8_t deliv;                  // WADA_DESK_DELIV_*
  bool mention;                   // it @mentions me
  bool new_day;                   // the first message of its day: a separator above it
  char day_label[40];             // "Today", "Yesterday", "Mon 3 Mar"...
  char sender[WADA_DESK_SHOWN];   // the name above an incoming channel or room message, or ""
  uint32_t sender_col;
  char text[WADA_DESK_TEXT];
  uint8_t contacts;               // contact cards taken out of the text
  WadaDeskCard cards[WADA_DESK_CARDS];
  // The bubble
  uint32_t bubble_bg;
  bool edge_on;                   // Neon: a thin edge in `edge`
  uint32_t edge;
  bool hc_border;                 // high contrast: a 2 px border in the theme's border colour
  // Under it: how it travelled and when
  char foot[96];
  uint32_t foot_fg;
  uint8_t dots;                   // the hop chain (0 = none)
  bool own_chain;                 // mine: a lit chain that starts at me
  bool resend;                    // a failed direct message: tapping it offers a resend
  // Compact chat: "12:31 Name: text", then the delivery or route
  char hhmm[12];
  char cname[WADA_DESK_SHOWN];
  uint32_t cname_col;
  char ctail[24];
  uint32_t ctail_fg;
  // A reply's quote of the message it answers
  bool has_quote;
  char quote_sender[WADA_DESK_SHOWN];
  char quote_text[96];
  uint32_t quote_col;
};
// Opens a thread: it becomes the one the composer sends to, and its unread count at
// this moment places the "New messages" divider (wadaDeskUnreadAtOpen).
void wadaDeskOpenThread(int idx);
void wadaDeskCloseThread();                      // leaves it (it was read: viewing is reading)
// A hashtag link (openHashtagChat): the thread of its channel when that is joined; -1 when
// it is not, with the channel's name ("#tag", as the key is derived) in `name` for
// wadaDeskJoinHashtag; -2 when there is nothing to open (an alert says why).
int  wadaDeskHashtagThread(const char* tag, char* name, size_t cap);
// The Chats "Add channel" sheet (openAddChannelSheet) and its forms. A form's call returns
// nullptr once it is done (an alert says so), else the text for the form's error line, the
// form staying open (setAddChannelError; "" when there is nothing to say).
// joinHashtagChannelSubmitCb. open: the form came from a hashtag link, so *thread is the new
// channel's thread, to open in place of the alert (-1 when there is none).
const char* wadaDeskJoinHashtag(const char* tag, bool open, int* thread);
const char* wadaDeskCreatePrivate(const char* name, const char* secret_hex);   // createPrivateChannelSubmitCb
const char* wadaDeskJoinPrivate(const char* name, const char* secret_hex);     // joinPrivateChannelSubmitCb
void wadaDeskJoinPublic();                         // addChannelJoinPublicCb: alerts either way
void wadaDeskAddCard(const WadaDeskCard* card);    // addChatContactTuple: alerts either way
int  wadaDeskActiveThread();                     // -1 when none is open
bool wadaDeskActiveIsChannel();
bool wadaDeskActiveIsRoom();
int  wadaDeskUnreadAtOpen();
// The line under the open thread's name, as the LVGL header has it: "3 nodes heard
// today" for a channel, "2 hops away" or "Routed" for a direct chat.
void wadaDeskActiveSubtitle(char* out, size_t cap);
void wadaDeskMarkActiveRead();
void wadaDeskMarkRead(int idx);
void wadaDeskMarkAllRead();
// openShareMyContactPopup: the node's name ("node" until set), its key's first six bytes
// in hex, and the contact-share URI's QR as lv_qrcode fits it to `px` pixels: the modules
// a side (0 when it would not encode), `modules` holding size*size of them, 1 dark.
int  wadaDeskShareMine(int px, char* name, size_t name_cap, char* prefix, size_t prefix_cap,
                       uint8_t* modules, int cap);
// The open thread's messages, oldest first: the newest `max` of them.
int  wadaDeskMessages(WadaDeskMsg* out, int max);
int  wadaDeskMsgCap();
bool wadaDeskSend(const char* text);             // to the open thread; false if it could not go
bool wadaDeskResend(int ring);                   // one of mine, again (msgMenuResendCb)
bool wadaDeskDeleteMessage(int ring);
// What a message's long-press menu offers (openMessageActionMenu), and the text its Ack
// and @mention put in the composer.
struct WadaDeskMsgMenu {
  bool ack, mention, block, resend;
  bool trace;                     // Info's "Trace route": a direct chat's
  bool replay;                    // Info's "Replay": its repeaters are on the map
  char ack_text[WADA_DESK_TEXT];
  char mention_text[WADA_DESK_SHOWN + 8];
};
bool wadaDeskMsgMenu(int ring, WadaDeskMsgMenu& out);
// Info's text, in LVGL recolor markup ("#RRGGBB word#", "##" a '#').
bool wadaDeskMsgInfo(int ring, char* out, size_t cap);
bool wadaDeskMsgBlockSender(int ring);           // msgMenuBlockCb, with its toast
// Info's buttons. Trace route: a full multi-hop trace to the chat's contact; its per-hop
// SNR comes back once (wadaDeskTakeTraceRoute). Replay: the message's repeaters, revealed
// one by one on the map (the map view is fitted to them; show the map).
bool wadaDeskMsgTrace(int ring);
bool wadaDeskTakeTraceRoute(char* out, size_t cap);
bool wadaDeskMsgReplay(int ring);
enum { WADA_DESK_ROUTE_MAX = 10 };
struct WadaDeskRouteNode { double lat, lon; bool has_pos; char tag[6]; };
struct WadaDeskRoute {
  bool active;                    // a replay is on the map
  bool star;                      // my sent flood: each echo links to me; else a chain
  int n, reveal;                  // nodes, and how many are shown so far
  WadaDeskRouteNode nodes[WADA_DESK_ROUTE_MAX];
  char banner[60];                // the HUD: the hop last revealed ("Name · AB12")
};
void wadaDeskRoute(WadaDeskRoute& out);
void wadaDeskRouteRestart();      // the HUD's replay button
void wadaDeskRouteClear();        // the map was left
// The links in a message's text, in order, as the device underlines them
// (nextChatLinkChoice): byte ranges of `text`, a coordinate's with its latitude and longitude.
enum : uint8_t { WADA_DESK_LINK_URL = 0, WADA_DESK_LINK_HASHTAG, WADA_DESK_LINK_COORD, WADA_DESK_LINK_CONTACT };
struct WadaDeskLink { uint8_t kind; int start, end; double lat, lon; };
int  wadaDeskChatLinks(const char* text, WadaDeskLink* out, int max);

// ---- Contacts --------------------------------------------------------------------
struct WadaDeskContact {
  int mesh_idx;                   // what wadaDeskOpenContactDm takes
  uint8_t key6[6];
  uint8_t type;                   // WADA_DESK_TYPE_*
  bool fav, blocked, has_gps;
  uint32_t star_fg;               // the favourite's star
  char name[WADA_DESK_SHOWN];     // the nickname, or the advertised name
  char sub[48];                   // "Repeater · 2 hops"
  uint32_t sub_fg;
  char age[12];                   // last heard ("5m", "?")
  uint32_t age_fg;
  char dist[16];                  // how far, when both share a location
  WadaDeskAvatar avatar;
};
// The Contacts list as the LVGL list builds it: favourites first, then `sort`
// (WADA_DESK_SORT_*; `desc` flips it), filtered by category and a search text.
// *total gets how many matched (the list may stop at max).
int  wadaDeskContacts(uint8_t filter, uint8_t sort, bool desc, const char* search,
                      WadaDeskContact* out, int max, int* total);
int  wadaDeskContactCount();
bool wadaDeskHasFavourites();
// Opens (making it if need be) the direct chat with a contact; its thread, or -1.
int  wadaDeskOpenContactDm(int mesh_idx);
// What a contact's sheet does, done as the LVGL sheet does it (the same toasts, the
// same saving). Favourite and Block toggle.
enum : uint8_t {
  WADA_DESK_ACT_FAVOURITE = 0, WADA_DESK_ACT_BLOCK, WADA_DESK_ACT_RESET_PATH,
  WADA_DESK_ACT_SHARE, WADA_DESK_ACT_PING, WADA_DESK_ACT_DELETE,
  WADA_DESK_ACT_SHARE_LOC,        // Share my loc / Stop sharing loc (toggles)
  WADA_DESK_ACT_JOIN,             // a room's Join: its password prompt (wadaDeskTakeLogin)
  WADA_DESK_ACT_TRACE,            // a repeater's Trace SNR: the reply toasts
  WADA_DESK_ACT_RANGE_TEST,       // Range test: a DM whose ACK toasts
};
bool wadaDeskContactAction(int mesh_idx, uint8_t action);
bool wadaDeskContactLocShared(int mesh_idx);   // my position is shared with them
// Its nickname ("" for none) and the name it advertises; setting "" puts that back.
bool wadaDeskContactNick(int mesh_idx, char* nick, size_t nick_cap, char* adv, size_t adv_cap);
void wadaDeskContactSetNick(int mesh_idx, const char* nick);   // nickEditApply, with its toast
bool wadaDeskContactKey(int mesh_idx, char* out, size_t cap);   // its public key, in hex

// A contact's Telemetry window (openTelemetryWindow): its log on the card, the reading
// a request brought back, and the per-node auto-poll. Opening sends nothing.
enum : uint8_t {
  WADA_DESK_TELEM_REQUESTING = 0, WADA_DESK_TELEM_RECEIVED, WADA_DESK_TELEM_FAILED, WADA_DESK_TELEM_HISTORY
};
struct WadaDeskTelem {
  char name[WADA_DESK_SHOWN];
  uint8_t state;                  // WADA_DESK_TELEM_*
  char reading[160];              // the decoded reply, when RECEIVED
  char temp_unit[4];              // "C" or "F": the points' temperatures are in it
  int poll_min;                   // Auto-poll every (0 off)
  int poll_left;                  // Requests left
};
struct WadaDeskTelemPoint {
  uint32_t epoch;                 // when (0 unknown)
  int mv;                         // battery, millivolts (0 none)
  float temp;                     // in temp_unit; NAN none
  int hum;                        // %RH (-1 none)
};
bool wadaDeskTelemOpen(int mesh_idx);
void wadaDeskTelem(WadaDeskTelem& out);
// The log's points from past_h to now_h hours ago, oldest first (the window's 300 most).
int  wadaDeskTelemHistory(int now_h, int past_h, WadaDeskTelemPoint* out, int max);
void wadaDeskTelemRequest();      // telemetryRequestNow
void wadaDeskTelemSetPoll(int minutes, int requests);   // telemPollApplyCb (0 minutes: off)
void wadaDeskTelemClear();        // telemClearConfirmed (GTK confirms first)

// A contact's Sightline (openLosModal): the terrain between us from the tile server's
// /elev, checked against a straight antenna-to-antenna line and its Fresnel zone.
enum : uint8_t {
  WADA_DESK_LOS_ANALYZING = 0, WADA_DESK_LOS_READY, WADA_DESK_LOS_FAILED,
  WADA_DESK_LOS_NO_SELF, WADA_DESK_LOS_NO_PEER, WADA_DESK_LOS_NO_WIFI,
  WADA_DESK_LOS_BUSY, WADA_DESK_LOS_NO_WORKER,
};
enum : uint8_t { WADA_DESK_LOS_CLEAR = 0, WADA_DESK_LOS_MARGINAL, WADA_DESK_LOS_BLOCKED };
enum { WADA_DESK_LOS_SAMPLES = 24 };
struct WadaDeskLos {
  char name[WADA_DESK_SHOWN];
  uint8_t state;                  // WADA_DESK_LOS_*
  int attempt;                    // ANALYZING: the fetch's try (2, 3: retrying)
  int ant_self, ant_peer;         // antenna heights above ground, metres
  // READY:
  float terrain[WADA_DESK_LOS_SAMPLES];   // metres, the earth's bulge added, us to them
  float h0, hN;                   // the sight line's ends (ground + antenna)
  int worst;                      // the sample that blocks or grazes; -1 when clear
  uint8_t verdict;                // WADA_DESK_LOS_CLEAR / MARGINAL / BLOCKED
  uint32_t verdict_fg, sight_fg;
  char where[80];                 // "3.2 km · brg 041° NE"
  char detail[80];                // "Clear by 12m at tightest"
  char verdict_text[80];          // "LINE OF SIGHT"
  char footer[80];                // "you 2m · peer 2m · 868 MHz"
};
bool wadaDeskLosStart(int mesh_idx);
void wadaDeskLos(WadaDeskLos& out);
void wadaDeskLosAntenna(bool self, int delta);   // ±1 m, 0..150; the result redraws
void wadaDeskLosClose();

// A repeater's or room server's admin app (RepeaterAdminApp.h), run without its LVGL
// pages: its request queue, login and values, for the desktop to draw. One at a time.
enum : uint8_t {   // its pages (RaView)
  WADA_DESK_RA_LOGIN = 0, WADA_DESK_RA_OVERVIEW, WADA_DESK_RA_NEIGHBOURS, WADA_DESK_RA_CLIENTS,
  WADA_DESK_RA_IDENTITY, WADA_DESK_RA_RADIO, WADA_DESK_RA_FORWARD, WADA_DESK_RA_ADVERTS,
  WADA_DESK_RA_ACCESS, WADA_DESK_RA_REGIONS, WADA_DESK_RA_ACTIONS
};
enum : uint8_t {   // its fields (RaField)
  WADA_DESK_RA_F_NAME = 0, WADA_DESK_RA_F_LAT, WADA_DESK_RA_F_LON, WADA_DESK_RA_F_OWNER,
  WADA_DESK_RA_F_RADIO, WADA_DESK_RA_F_TX,
  WADA_DESK_RA_F_REPEAT, WADA_DESK_RA_F_FLOODMAX, WADA_DESK_RA_F_FLOODMAXADV, WADA_DESK_RA_F_LOOP,
  WADA_DESK_RA_F_AF, WADA_DESK_RA_F_TXDELAY, WADA_DESK_RA_F_DTXDELAY, WADA_DESK_RA_F_RXDELAY,
  WADA_DESK_RA_F_ADV, WADA_DESK_RA_F_FADV,
  WADA_DESK_RA_F_GUESTPW, WADA_DESK_RA_F_ALLOWRO,
  WADA_DESK_RA_F_CLOCK, WADA_DESK_RA_F_REGIONS, WADA_DESK_RA_F_VER,
  WADA_DESK_RA_F_COUNT
};
enum : uint8_t {   // a field's kind
  WADA_DESK_RA_K_TEXT = 0, WADA_DESK_RA_K_INT, WADA_DESK_RA_K_FLOAT, WADA_DESK_RA_K_BOOL,
  WADA_DESK_RA_K_CHOICE, WADA_DESK_RA_K_INFO
};
enum : uint8_t { WADA_DESK_RA_LIST_READING = 0, WADA_DESK_RA_LIST_LOADED, WADA_DESK_RA_LIST_NO_REPLY };
constexpr int WADA_DESK_RA_STATS = 14;   // Battery .. Posts, then Firmware
struct WadaDeskAdmin {
  char name[WADA_DESK_SHOWN];
  int mesh_idx;
  bool is_room;
  int8_t role;                    // -1 not logged in; 0 guest, 1 read-only, 2 read-write, 3 admin
  bool logging_in;
  char note[160];                 // the login page's note
  bool has_saved_pw;
  bool nb_strongest;              // neighbours ordered by signal, not by time
  bool has_status;
  char stat[WADA_DESK_RA_STATS][64];
  char updated[48];               // "Updated 5 s ago"
  char owner[128];
  char act_result[200];           // the last action's reply
};
struct WadaDeskAdminField {
  char title[48];
  char text[180];                 // the value as its row shows it ("Reading...", "Off", ...)
  char raw[168];                  // what the node said, for the editor
  char help[96];
  uint8_t kind;                   // WADA_DESK_RA_K_*
  bool error;                     // no reply, or the node refused
  bool shown, editable, secret;
  int maxlen;
  int n_choices, pick;            // bool / choice: the options and the current one (-1 unknown)
  char choices[4][24];
};
struct WadaDeskAdminRow {         // a neighbour, or a client on the access list
  char name[40];
  char meta[64];                  // neighbour: "6.5 dB · 3 m"; client: its role
  int mesh_idx;                   // its contact (-1 none)
  uint8_t role;
  bool me;
};
bool wadaDeskAdminOpen(int mesh_idx);   // openRepeaterAdmin, minus the pages
void wadaDeskAdminClose();
void wadaDeskAdmin(WadaDeskAdmin& out);
// Log in: pw nullptr uses the remembered password, "" is a guest login.
void wadaDeskAdminLogin(const char* pw, bool remember);
bool wadaDeskAdminTakeRebootOffer();         // a radio change saved: offer a reboot (once)
void wadaDeskAdminRelogin();                 // "Log in again": back to the login page
void wadaDeskAdminView(uint8_t view);        // a page opens: read what it shows
bool wadaDeskAdminField(int field, WadaDeskAdminField& out);
void wadaDeskAdminRead(int field);
bool wadaDeskAdminSetText(int field, const char* value);   // false (toasted) when invalid
void wadaDeskAdminSetPick(int field, int pick);
void wadaDeskAdminRefreshStatus();
void wadaDeskAdminAct(const char* cmd);      // GTK confirms the dangerous ones first
int  wadaDeskAdminNeighbours(WadaDeskAdminRow* out, int max, int* total, uint8_t* state);
void wadaDeskAdminNeighboursMore();
void wadaDeskAdminNeighboursReload(bool strongest);
int  wadaDeskAdminClients(WadaDeskAdminRow* out, int max, uint8_t* state);
void wadaDeskAdminClientsReload();
void wadaDeskAdminSetRole(int client, uint8_t role);   // 0 removes
bool wadaDeskAdminClientKnown(int client);   // a contact, so its full key is known
// The node's radio (false while unknown) and this device's; the bandwidths offered.
bool wadaDeskAdminRadioNow(float& freq, float& bw, int& sf, int& cr);
void wadaDeskAdminRadioMine(float& freq, float& bw, int& sf, int& cr);
int  wadaDeskAdminBandwidths(const float** out);
void wadaDeskAdminRadio(float freq, float bw, int sf, int cr, int try_minutes);   // 0: save
void wadaDeskAdminPassword(const char* pw);
bool wadaDeskAdminUseMyPosition();           // false: this device has no position
void wadaDeskAdminDeviceClock(char* out, size_t cap);
// The console (CLI passthrough): its log (the help first), and a typed command.
void wadaDeskAdminConsoleOpen();
void wadaDeskAdminConsoleClose();
int  wadaDeskAdminConsoleLog(char* out, size_t cap);   // its length
void wadaDeskAdminConsoleSend(const char* cmd);
int  wadaDeskAdminCommands();                // the picker's templates
const char* wadaDeskAdminCommand(int i, const char** label);   // nullptr: a header

// Discovered: nodes heard that are not contacts yet, in the LVGL list's order.
struct WadaDeskFound {
  int slot;                       // what wadaDeskAddDiscovered takes
  uint8_t type;                   // WADA_DESK_TYPE_*
  char name[WADA_DESK_SHOWN];
  char meta[64];                  // "repeater · 2 hops · ab12cd34…"
  WadaDeskAvatar avatar;
};
int  wadaDeskDiscoveredCount();
int  wadaDeskDiscovered(WadaDeskFound* out, int max);
bool wadaDeskAddDiscovered(int slot);   // to the contacts; its toast says how it went
void wadaDeskPurgeDiscovered();

// ---- Home ------------------------------------------------------------------------
// The companion link (what it is connected to, or why not) is not here: the GTK
// side hears it from g_wada_link_hook (web/mesh/BackendSelect.h).
struct WadaDeskHome {
  char node_name[32];
  float freq, bw;                 // MHz, kHz
  uint8_t sf, cr;
  int8_t tx_power;                // dBm
  char preset[32];                // the radio preset it matches, or "Custom"
  bool has_pos;
  double lat, lon;
  int contacts, threads, unread;
  int mentions;                   // unread @mentions of me
  int mqtt;                       // the MQTT bridge as the Links widget has it (hwLinksRead):
                                  // 0 off or no bridge, 1 waiting for its broker, 2 connected
  char city[64];                  // Settings > GPS > City on Home: the city you are in, or ""
};
void wadaDeskHome(WadaDeskHome& out);
// The battery, where the build has one (the Cardputer Zero's HDMI app: its fuel gauge).
// present is false elsewhere, and while the gauge has not answered. minutes_left: on
// battery, the gauge's time to empty; -1 when it has none.
struct WadaDeskBattery { bool present; int pct; bool charging; uint16_t mv; int minutes_left; };
void wadaDeskBattery(WadaDeskBattery& out);
const char* wadaDeskNodeName();
// The status bar's clock (12 or 24 hours, as set), or the uptime ("UP 5m") while the
// clock is not set: then false, and it shows in the warning colour.
bool wadaDeskClock(char* out, size_t cap);
// Home's clock card: "Mon 7 Dec · 08:36 - 16:29" (sunrise and sunset where known);
// false, with "Clock not set", while the clock is not set.
bool wadaDeskDateLine(char* out, size_t cap);
// The status bar's signal bars: how many of four are lit (by the SNR of the last
// packet heard; none once nothing was heard for five minutes), and their colours.
int  wadaDeskSignal(uint32_t* lit, uint32_t* unlit);
// Home > Advert: to the nodes in range, or (flood) across the mesh. Its toast says how it went.
bool wadaDeskAdvert(bool flood);

// ---- Map -------------------------------------------------------------------------
// The map's options, read and saved as the LVGL map's options card saves them
// (Direct only lasts the session there too).
enum : uint8_t {
  WADA_DESK_MAP_LINKS = 0,        // Show link lines
  WADA_DESK_MAP_COORDS,           // Show coordinates
  WADA_DESK_MAP_TILEXYZ,          // Show tile z/x/y
  WADA_DESK_MAP_CONTACTS,         // Show contacts
  WADA_DESK_MAP_NAMES,            // Names at zoom 15+
  WADA_DESK_MAP_DIRECT_ONLY,      // Direct (0-hop) only
  WADA_DESK_MAP_FAV_ONLY,         // Favorites only
  WADA_DESK_MAP_NIGHT,            // Night mode (invert): the tiles, inverted
  WADA_DESK_MAP_TOPO,             // Topographic map
  WADA_DESK_MAP_ZOOM_BUTTONS,     // Zoom: +/- buttons (else the slider)
  WADA_DESK_MAP_MARKER_CAP,       // Max dots: 0 all, else at most that many
  WADA_DESK_MAP_TILES_SD,         // Tiles from SD card: its maps and tiles, the download cache on it
  WADA_DESK_MAP_OPTIONS
};
constexpr int WADA_DESK_MAP_ZOOM_MIN = 3, WADA_DESK_MAP_ZOOM_MAX = 19;
constexpr int WADA_DESK_MAP_NAMES_ZOOM = 15;   // names beside the dots from this zoom in
constexpr int WADA_DESK_MAP_LINKS_MAX = 32;    // link lines, at most
uint32_t wadaDeskMapOption(uint8_t which);
void     wadaDeskSetMapOption(uint8_t which, uint32_t value);
// The card's map files (/maps/<name>/<name>.pmtiles), looked for anew: up to `max` names
// into `names`, and in *selected the one drawn (-1: the folder tiles only). How many there
// are; -1 when there is no card. Used with Tiles from SD card on, in the OSM style.
constexpr int WADA_DESK_MAP_FILES_MAX = 16, WADA_DESK_MAP_FILE_NAME = 32;
int  wadaDeskMapFiles(char (*names)[WADA_DESK_MAP_FILE_NAME], int max, int* selected);
// Draw that one (-1: the folder tiles only), the view moved into its zoom range.
void wadaDeskMapSelectFile(int index);
// Where the map looks: the LVGL map's own view, so a "Show on map" lands on either. The
// first time it is asked for it centres on this node, as the LVGL map does when first
// opened; 0,0 while there is nowhere to look.
struct WadaDeskMapView { double lat, lon; int zoom; };
void wadaDeskMapView(WadaDeskMapView& out);
void wadaDeskSetMapView(const WadaDeskMapView& v);   // saves the zoom when it changed
// The map on a contact, a step closer in (a contact's "Show on map"); false, with a toast,
// when it has no position.
bool wadaDeskMapShowContact(int mesh_idx);
bool wadaDeskSelfPosition(double* lat, double* lon);   // false while this node has none
// A message's coordinates (openMapAtCoords, without the tab switch): the map on them at
// zoom 15, with the red pin there until its Delete.
void wadaDeskMapOpenAt(double lat, double lon);
bool wadaDeskMapPin(double* lat, double* lon);   // false while there is no pin
void wadaDeskMapRemovePin();                     // the pin's Delete (removeMapLocation)
// Profile > Pick on the map (mapPickStart, the map's own overlay left to the caller): the
// view on this node, or on the first contact with a position, and its toast; false, with
// a toast, while GPS sets the position or there is nowhere to start from.
bool wadaDeskMapPickBegin();
bool wadaDeskMapPickGpsOwns();   // mapPickGpsOwnsPosition: GPS on with a fix, so no pick
// mapPickUseCb: the picked centre saved as this node's position, with its toasts.
bool wadaDeskMapPickSave(double lat, double lon);
// The contacts with a position, in the contacts' order: with `filtered`, only those the
// map's options let on it (Show contacts, Direct only, Favorites only). *positioned gets
// how many have a position at all (the map's corner count).
struct WadaDeskMapNode {
  int mesh_idx;
  uint8_t type;                   // WADA_DESK_TYPE_*
  bool fav, blocked;
  double lat, lon;
  double km;                      // from this node; -1 while it has no position
  uint32_t age;                   // seconds since it was heard; 0 unknown
  char name[WADA_DESK_SHOWN];
  char dist[16];                  // how far, as the lists show it ("1.2 km"); "" unknown
  char age_text[12];              // "5m", "?"
};
int  wadaDeskMapNodes(bool filtered, WadaDeskMapNode* out, int max, int* positioned);
// The map's tiles: the LVGL map's own cache and downloads (renderMapTiles), in the style
// the options pick. A tile's file (JPEG; PNG from a card's packs) into `out`: its length,
// or 0 when storage does not have it, and then, with `fetch`, it is queued for download
// (while online; wadaDeskMapTilesLanded() says when to look again). *repairable: it is
// the download cache's own copy, which wadaDeskMapTileBad() may drop and fetch anew.
constexpr size_t WADA_DESK_MAP_TILE_MAX = 256 * 1024;   // the largest file a tile can be
size_t wadaDeskMapTile(int z, int x, int y, bool fetch, uint8_t* out, size_t cap, bool* repairable);
void   wadaDeskMapTileBad(int z, int x, int y);   // a repairable tile that would not decode
bool   wadaDeskMapTilesLanded();   // a download at the map's zoom landed since last asked
struct WadaDeskMapTiles {
  unsigned pending;   // downloads queued or under way
  bool online;        // a missing tile can still be downloaded
  bool storage;       // there is a tile cache at all
};
void wadaDeskMapTileState(WadaDeskMapTiles& out);
void wadaDeskMapPrefetch();   // queueZoomPackForCenter: a few zooms around the view, for offline
// Options > Reload tiles in view (mapReloadVisibleTiles): drops the cached files of the
// tiles x0..x1, y0..y1 at zoom z, and of the zooms either side of it, so they download
// again. Toasts how it went; returns how many files went.
int  wadaDeskMapReloadTiles(int z, int x0, int y0, int x1, int y1);
void wadaDeskMapCredits(char* out, size_t cap);   // Options > About / credits: the text

// ---- Settings ----------------------------------------------------------------------
// The settings the Preferences window shows, read and saved as Settings saves them.
// Setting one takes effect at once (the device restarts to apply a theme; this app
// only redraws): the theme ones bump the theme generation.
enum : uint8_t {
  WADA_DESK_SET_THEME_MODE = 0,   // 0 Night, 1 Day, 2 Day high contrast, 3 Night high contrast
  WADA_DESK_SET_ACCENT,           // 0xRRGGBB
  WADA_DESK_SET_MORE_COLORS,
  WADA_DESK_SET_COLOR_STYLE,      // 0 Regular, 1 Neon, 2 Pastel, 3 Phosphor
  WADA_DESK_SET_RAINBOW,
  WADA_DESK_SET_MUTED,            // Mute colours and animations
  WADA_DESK_SET_MUTE_TONE,        // its tone (wadaDeskMuteTones)
  WADA_DESK_SET_MUTE_WHOLE,       // the tone on the whole screen, not just the accent
  WADA_DESK_SET_BACKGROUND,       // 0 still aurora, 1 moving aurora, 2 colour, 3 picture, 4 none
  WADA_DESK_SET_BG_COLOR,         // 0xRRGGBB; 0xFFFFFFFF = the theme's glow
  WADA_DESK_SET_BG_DIM,           // the picture's dimming, 0 off .. 3 strong
  WADA_DESK_SET_GLASS,            // Glass tiles
  WADA_DESK_SET_CHAT_ICONS,       // 0 glyphs, 1 initials
  WADA_DESK_SET_COLORFUL_BUBBLES,
  WADA_DESK_SET_COMPACT_CHAT,
  WADA_DESK_SET_TEXT_SIZE,        // 0 Normal, 1 Large, 2 Huge
  WADA_DESK_SET_CLOCK_12H,
  WADA_DESK_SET_MILES,
  WADA_DESK_SET_ENTER_SENDS,
  WADA_DESK_SET_SOUND,            // the Sound switch (the chimes at all)
  WADA_DESK_SET_SOUND_MESSAGES,   // the chimes, by kind
  WADA_DESK_SET_SOUND_DIRECT,
  WADA_DESK_SET_SOUND_MENTIONS,
  WADA_DESK_SET_DND,              // Do Not Disturb, daily from DND_START to DND_END
  WADA_DESK_SET_DND_START,        // half-hour slots, 0..47
  WADA_DESK_SET_DND_END,
  WADA_DESK_SET_LANGUAGE,         // UiLang (i18n.h)
  WADA_DESK_SET_HIDE_NAME,        // Hide device name (off the status bar)
  WADA_DESK_SET_TIMEZONE,         // a zone id; "Custom (UTC offset)" uses TIME_OFFSET
  WADA_DESK_SET_TIME_OFFSET,      // whole hours, -23..23, as (uint32_t)(int32_t)
  WADA_DESK_SET_NAV_POS,          // where the navigation bar sits: WADA_DESK_NAV_*
  // Settings > Radio & Mesh (buildRadioSettings, buildExperimentalSettings), saved
  // with the LVGL page's toasts.
  WADA_DESK_SET_TELEMETRY,        // Answer telemetry requests
  WADA_DESK_SET_IGNORE_TINY,      // Ignore 1-character messages
  WADA_DESK_SET_HIDE_TAK,         // Hide MediaMesh and TAK texts
  WADA_DESK_SET_LOC_SHARE,        // Share my location when asked: 0 never, 1 chosen, 2 anyone
  WADA_DESK_SET_TELEM_LOC_EXACT,  // Exact position to those contacts
  WADA_DESK_SET_PATH_HASH,        // Multi-byte routing: 0..2, one byte less than it says
  WADA_DESK_SET_SCOPE_DIRECT,     // Scope direct msgs to region
  WADA_DESK_SET_RX_QUEUE,         // Buffered receive
  WADA_DESK_SET_RETRY_ECHO,       // Retry sends until heard
  WADA_DESK_SET_SIG_PROBE,        // Signal probe: Auto-discover
  WADA_DESK_SET_SIG_MOVING,       // Signal probe: Only when moving
  WADA_DESK_SET_MULTI_ACKS,       // Experimental
  WADA_DESK_SET_CLIENT_REPEAT,
  WADA_DESK_SET_RX_BOOST,
  WADA_DESK_SET_BOOT_ADVERT,      // Send advert: On boot
  WADA_DESK_SET_FLOOD_ADVERT,     // Send advert: Flood every, its list's index (Off, 1, 2, 3, 7 days)
  WADA_DESK_SET_LOCAL_ADVERT,     // Send advert: Local every, its list's index (Off, 60, 90 min, 2, 3, 4 h)
  WADA_DESK_SET_GPS,              // Settings > GPS: the GPS switch
  WADA_DESK_SET_GPS_FUZZ,         // Location privacy: 0 Exact, 1 100 m, 2 250 m, 3 1 km
  WADA_DESK_SET_HIST_CAP,         // Settings > General > Keep per chat: its list's index (100 .. 2000, No limit)
  WADA_DESK_SET_HIST_SYNC,        // Save in the foreground after: its list's index (Off, 1, 2, 3, 5, 8)
  WADA_DESK_SET_BACKUP_STAMP,     // Settings > Backups > Append timestamp (this run only; on at each start)
  WADA_DESK_SET_CITY_ON_HOME,     // Settings > GPS > City on Home (where wadaDeskHasCityLocator())
  // The Home tab's hold (openAppGridSheet) and the control centre's DND chip.
  WADA_DESK_SET_HOME_DRAWER,      // Home button opens: 0 Widgets, 1 App drawer
  WADA_DESK_SET_APP_GRID_LARGE,   // App icons: 0 Compact, 1 Large
  WADA_DESK_SET_QUIET_NOW,        // Do Not Disturb now, until turned off (ccDndCb)
  WADA_DESK_SETTINGS
};
// Settings > Display > Navigation bar, as saved (TOUCH_NAV_*): along the bottom or the
// top, or down the left or right side as a rail.
enum : uint8_t { WADA_DESK_NAV_BOTTOM = 0, WADA_DESK_NAV_RIGHT, WADA_DESK_NAV_TOP, WADA_DESK_NAV_LEFT };
uint32_t wadaDeskSetting(uint8_t which);
void     wadaDeskSetSetting(uint8_t which, uint32_t value);
// True when the language in use is a file the Store added, not a built-in one (so no
// Language button is it); `name` gets its own name ("Polski"), "" while it is not loaded.
bool     wadaDeskLanguageFile(char* name, size_t cap);
// Settings > Theme > Background > Image: a picture file ("" for none). Only where
// wadaDeskCanPicture() (the build has the picture decoder; the LVGL page hides it too).
bool     wadaDeskCanPicture();
void     wadaDeskBackgroundImage(char* out, size_t cap);
bool     wadaDeskSetBackgroundImage(const char* path);
// While muted or in high contrast the accent, the look and the background are fixed
// (Settings keeps the other choices for when that is off): those rows are dimmed.
bool     wadaDeskLooksLocked();
// The accent swatches Settings > Theme offers, and the muted tones.
int      wadaDeskAccentSwatches(const uint32_t** out);
struct WadaDeskTone { const char* name; uint32_t accent, bg, glow, border; };
int      wadaDeskMuteTones(WadaDeskTone* out, int max);
// Settings > Theme's little pictures (the Night and Day screens, the style dots, the
// background tiles): the colours `mode` (WADA_DESK_SET_THEME_MODE) would have with MORE
// COLORS! (`more`) in `style`, in the accent as set; `as_set`: muted too, when it is.
// bg_color: Background > Colour as it would show (kept dark by night, light by day).
struct WadaDeskLook { uint32_t bg, panel, sub, text, border, glow, hue_people, hue_radio, bg_color; };
void     wadaDeskLookFor(uint8_t mode, bool more, uint8_t style, bool as_set, WadaDeskLook& out);
// Settings > Theme > Chats' sample icons: a name's avatar as glyphs or as initials,
// whichever Chat icons is set to.
void     wadaDeskAvatarAs(const char* name, bool square, bool initials, WadaDeskAvatar& out);
// Settings > Device: the landing row's state (the model), the Hardware block
// ("Model:  ...") and the Firmware line, worded as the LVGL page words them.
void     wadaDeskDeviceSummary(char* out, size_t cap);
void     wadaDeskHardware(char* out, size_t cap);
void     wadaDeskFirmware(char* out, size_t cap);
// The update check found a newer release (the Zero: in the CardputerZero store).
bool     wadaDeskUpdateAvailable();
// Settings > Profile (buildProfileSettings): the node's name, its advert position as
// the fields show it ("%.6f"), whether adverts carry it, and the public key in hex.
struct WadaDeskProfile { char name[32]; char lat[24]; char lon[24]; bool share_loc; char key[65]; };
void     wadaDeskProfile(WadaDeskProfile& out);
// saveProfileNameCb, saveProfilePosCb and savePolicyCb, with their toasts. Unchanged
// text saves nothing; `quiet` (a field left, not Enter) keeps "Invalid lat/lon" back.
void     wadaDeskSaveName(const char* name);
void     wadaDeskSavePosition(const char* lat, const char* lon, bool quiet);
void     wadaDeskSetShareLocation(bool on);
// Settings > Contact Management (buildAutoAddSettings): the add switches as the page
// shows them (the old "add everything" mode reads as every type on), the hop limit, and
// Remove old contacts where the build has it (has_purge).
struct WadaDeskAutoAdd {
  bool chat, repeater, room, sensor, overwrite;
  int  max_hops;
  bool has_purge, purge;
  int  purge_days;
};
void     wadaDeskAutoAdd(WadaDeskAutoAdd& out);
// The switches and the hop limit save as one. From a switch (autoAddSwitchCb) a limit
// that doesn't parse reads as 3; from the field (saveAutoAddCb) it saves nothing, and
// Enter (!quiet) says so, or "Auto-add saved". Leaving the field unedited saves nothing.
void     wadaDeskSetAutoAdd(const WadaDeskAutoAdd& sw, const char* hops);
void     wadaDeskSaveMaxHops(const WadaDeskAutoAdd& sw, const char* hops, bool quiet);
// ctPurgeToggleCb and ctPurgeDaysSaveCb; the days come back clamped (1..999) for the field.
void     wadaDeskSetContactPurge(bool on);
int      wadaDeskSaveContactPurgeDays(const char* text);
// Settings > Radio & Mesh: the radio fields as the page fills them, the community preset
// it shows (0 "Custom (manual)", else 1 + the preset), the airtime readout, whether the
// board has GPS (the "Only when moving" row), and the signal probe's poll interval.
constexpr int WADA_DESK_REGION_MAX = 32;   // a region name and its NUL (RegionEntry::name)
struct WadaDeskRadio {
  char freq[24], bw[24], sf[12], cr[12], tx[12], af[24];
  char region[WADA_DESK_REGION_MAX];
  int  preset;
  char duty[32], toa[32];
  bool has_gps;
  int  sig_poll_mins;
};
void        wadaDeskRadio(WadaDeskRadio& out);
int         wadaDeskRadioPresets();
const char* wadaDeskRadioPresetName(int i);
// saveRadioParams: the fields apply as one. `quiet` (a field left, not Enter) saves only
// what changed and says nothing. True when TX power was over the board's maximum: `tx`
// then holds the maximum for the field.
struct WadaDeskRadioForm { const char *freq, *bw, *sf, *cr, *tx, *af, *region; };
bool        wadaDeskRadioSave(const WadaDeskRadioForm& form, bool quiet, char* tx, size_t cap);
// radioPresetChangedCb: 0 forgets the preset; any other fills `form` with its values,
// remembers it and applies it with `region`, as the page does.
void        wadaDeskRadioPickPreset(int pick, const char* region, WadaDeskRadio& form);
// radioSigPollSaveCb; the minutes come back clamped (1..1440) for the field.
int         wadaDeskSaveSigPollMins(const char* text);
// Settings > Radio & Mesh > Known regions: the live regions (id: the slot) and what the
// last scan found that isn't one of them (id: its index), with the LVGL page's toasts.
struct WadaDeskRegion { int id; char name[WADA_DESK_REGION_MAX]; };
int         wadaDeskRegions(WadaDeskRegion* out, int max);
int         wadaDeskRegionFinds(WadaDeskRegion* out, int max);
bool        wadaDeskRegionAdd(const char* name);   // true: added, so the field clears
void        wadaDeskRegionRemove(int slot);
void        wadaDeskRegionAddFound(int index);
// Scan asks the repeaters in range for their regions, over a minute or two. The status
// line reads as the page's does; true while a scan runs. Stop ends one and resets it.
void        wadaDeskRegionScan();
bool        wadaDeskRegionScanStatus(char* out, size_t cap);
void        wadaDeskRegionScanStop();
uint32_t    wadaDeskRegionsGen();   // changes whenever the lists may have
// Settings > Radio & Mesh > Send advert: the buttons, with their toasts (not Home's).
bool        wadaDeskAdvertApp(bool flood);
// Settings > General > Send advert now, with its toast.
bool        wadaDeskAdvertNow();
// Settings > GPS: the line under the switch as it reads now (searching, a fix), the
// landing row's state ("Searching…"), and the two texts the line can grow to (a search
// with its hint, a fix), which its height is pinned to so the rows below stay put.
struct WadaDeskGps { char line[320]; char state[48]; char probe_search[400]; char probe_fix[96]; };
void        wadaDeskGps(WadaDeskGps& out);
// Settings > GPS > City on Home: the build looks the fix up in a cities.bin.
bool        wadaDeskHasCityLocator();
// Settings > Sound: the system's output volume in percent, where the app's chimes follow
// it (the Cardputer Zero); -1 when it cannot be read, -2 where the app has no speaker of
// its own. *muted: the system has it muted.
int         wadaDeskSystemVolume(bool* muted);
// Settings > Backups: the saved backups (24 at most), each with its list label (its
// date, "Default", ...) and where it is ("int:/meshcore-backup.json"), the path the
// rest take. Export, Delete and Import show their own toasts, as the page's do. A
// successful import says so and restarts the app 2.6 s later: true then, and the
// window should take no more input. A factory reset erases everything and restarts.
struct WadaDeskBackup { char label[64]; char path[160]; };
int         wadaDeskBackups(WadaDeskBackup* out, int max);
void        wadaDeskBackupExport();
void        wadaDeskBackupDelete(const char* path);
bool        wadaDeskBackupImport(const char* path);
void        wadaDeskFactoryReset();
// Settings > App permissions, where this build has it (an app here can ask): every
// installed app and every decision that outlived its app, with its name (the id once
// it is gone, never translated), what it may do (LUA_PERM_* bits), whether it was
// ever asked, and its row's summary ("2 allowed"). The page's switches: the i-th's
// name (untranslated) and bit, nullptr past the last. Flipping one records the
// decision, so the app counts as asked from then on.
struct WadaDeskAppPerm { char id[24]; char name[32]; char summary[40]; int mask; bool asked; };
bool        wadaDeskAppPermsOnBoard();
int         wadaDeskAppPerms(WadaDeskAppPerm* out, int max);
const char* wadaDeskAppPermName(int i, int* bit);
void        wadaDeskAppPermSet(const char* id, int bit, bool on);
// Settings > MQTT bridge (buildMqttSettings): the saved settings as the page fills its
// switches and fields, the bridge on only with the consent given; false when this
// build has no bridge. Save (mqttSaveCb) stores the lot and the bridge reconnects
// with them, its toast saying whether it is on: enable only counts with consent, and
// an empty or zero port is 1883.
struct WadaDeskMqtt {
  bool consent, en, ch, dm;
  char host[64], port[8], user[32], pwd[32], psk[33];
};
bool        wadaDeskMqtt(WadaDeskMqtt& out);
struct WadaDeskMqttForm { const char *host, *port, *user, *pwd, *psk; bool consent, en, ch, dm; };
void        wadaDeskMqttSave(const WadaDeskMqttForm& form);
// Whether the landing lists the page: not while the Store's built-ins list hides it
// (APPHIDE_MQTT), as the LVGL landing leaves it out. A new install starts it hidden.
bool        wadaDeskMqttListed();

// ---- The app drawer --------------------------------------------------------------
// Home's other face (renderAppDrawer): a grid of the tools, then the installed Lua
// apps. `act` is the drawer's own number (AppDrawerAction): the built-ins below, or
// WADA_DESK_APP_LUA + i for installed app i. Tiles only the LVGL screens can open
// (Terminal, Files, Spectrum, Remote, ...) are left out, but Web: the Reader runs in
// the Lua apps' canvas (below), and Remote on the Cardputer Zero: its phone app link
// (web/gtk/apps.cpp).
enum : int {
  WADA_DESK_APP_CHATS = 0, WADA_DESK_APP_CONTACTS = 1, WADA_DESK_APP_MAP = 2, WADA_DESK_APP_SETTINGS = 3,
  WADA_DESK_APP_ADVERT = 4, WADA_DESK_APP_POWER = 5, WADA_DESK_APP_MENTIONS = 6, WADA_DESK_APP_HOME = 7,
  WADA_DESK_APP_SIGNAL = 8, WADA_DESK_APP_REMOTE = 15, WADA_DESK_APP_WEB = 16, WADA_DESK_APP_DISCOVER = 17, WADA_DESK_APP_STORE = 18,
  WADA_DESK_APP_LUA = 100,
  WADA_DESK_MAX_APPS = 96,        // the tools and the most Lua apps the Store keeps (64)
};
struct WadaDeskApp {
  int act;
  char label[32];                 // translated (a Lua app's own name)
  const char* glyph;              // ui_icons.h
  uint32_t color;                 // the chip's and the glyph's (rainbow, MORE COLORS, high contrast)
  int badge;                      // a count, -1 for "!" (an update waits), 0 none
  bool hideable;                  // a long press offers Hide (the Store's built-ins list)
  bool removable;                 // a downloaded Lua app: a long press offers Remove
};
int  wadaDeskApps(WadaDeskApp* out, int max);
bool wadaDeskAppGridLarge();      // Display > Large app grid
bool wadaDeskHomeIsDrawer();      // Home opens on the drawer
// The desktop Home's own layout (its cards, not the device's Home widgets): a small
// blob the window reads and writes as it likes, kept with the device's prefs
// ("home_gtk"). Get: its length, 0 when none was saved. Set with len 0 clears it.
size_t wadaDeskHomeLayoutGet(uint8_t* out, size_t cap);
void   wadaDeskHomeLayoutSet(const uint8_t* data, size_t len);
// The width of the list beside a chat, a contact or a settings page; 0: never set.
uint16_t wadaDeskListWidth();
void     wadaDeskSetListWidth(uint16_t w);
// luaTileHideConfirmed / luaTileRemoveConfirmed, with their toasts.
void wadaDeskAppHide(int act);
void wadaDeskAppRemove(int act);

// ---- Signal (openSignalInfoPopup) ---------------------------------------------------
struct WadaDeskSignal {
  bool heard, stale;
  char head[32];                  // "Signal", "Signal (stale)"
  char snr[24], rssi[24], bars[24], ago[40];   // the readout, when heard
  bool probe, moving, has_gps;    // Auto-discover, Only when moving, and whether there is GPS
  int poll_mins;
  char traffic[160];              // "Traffic (since boot)\n  Sent ..."
};
void wadaDeskSignal(WadaDeskSignal& out);
void wadaDeskSignalSetProbe(bool on);   // sigProbeToggleCb, with its toast
void wadaDeskSignalProbeNow();          // sigProbeNowCb

// ---- Discover (openDiscoverPage) ----------------------------------------------------
// Open starts a fresh look (the list cleared, sweeping fast); tick once a second while
// it is open, as the page's timer: it sweeps on the backing-off cadence and logs the
// wardrive. Close stops the sweeps.
struct WadaDeskDiscoverRow {
  uint8_t key[32];
  uint8_t type;                   // WADA_DESK_TYPE_*
  bool known;                     // already a contact
  char name[26];
  uint32_t name_fg;               // the type's colour
  char type_short[4];             // "R", "C", "Rm", ...
  char signal[24];                // "-80dBm 5.2"
  bool direct;
  uint32_t direct_fg;
  char dist[16];
  char ago[10];
};
struct WadaDeskDiscover {
  bool scanning;
  char status[96];                // "Scanning… · 3 nearby (2 rpt, 1 comp)"
  char empty[80];                 // shown when nothing answered
  char footer[128];               // the wardrive line
};
void wadaDeskDiscoverOpen();
void wadaDeskDiscoverClose();
void wadaDeskDiscoverTick();
void wadaDeskDiscoverToggle();    // Stop / Scan
int  wadaDeskDiscoverRows(WadaDeskDiscover& st, WadaDeskDiscoverRow* out, int max);
void wadaDeskDiscoverAdd(const WadaDeskDiscoverRow& row);   // discoverFeedTapCb, with its toasts

// ---- Store (openLuaStorePage) -------------------------------------------------------
// Open fetches the catalog on the network worker (as the page does) and lists what
// is installed; poll every 250 ms while open: what it returns changes whenever the
// rows may have. Install and Remove run as the page's buttons, with their toasts.
enum : uint8_t {
  WADA_DESK_STORE_SECTION = 0,    // title: the section's name
  WADA_DESK_STORE_APP,            // a catalog app: title, text, action
  WADA_DESK_STORE_OWN,            // an installed app the catalog lacks: title, Remove
  WADA_DESK_STORE_NOTE,           // the empty catalog's card: title, text (warn: the failure)
  WADA_DESK_STORE_NOMATCH,        // no app matches the search: title, Clear
};
enum : uint8_t {
  WADA_DESK_STORE_NONE = 0, WADA_DESK_STORE_NA, WADA_DESK_STORE_GET, WADA_DESK_STORE_UPDATE,
  WADA_DESK_STORE_REMOVE, WADA_DESK_STORE_CLEAR,
};
struct WadaDeskStoreRow {
  uint8_t kind, action;
  int arg;                        // what wadaDeskStoreAct takes with the action
  bool busy, warn;
  char title[72];
  char text[200];
};
void     wadaDeskStoreOpen();
void     wadaDeskStoreClose();
uint32_t wadaDeskStorePoll();
int      wadaDeskStoreRows(WadaDeskStoreRow* out, int max);
void     wadaDeskStoreAct(uint8_t action, int arg);
void     wadaDeskStoreRefresh();   // fetch the catalog again
bool     wadaDeskStoreQuery(const char* text);   // the search; true when it changed
void     wadaDeskStoreSortLabel(char* out, size_t cap);
void     wadaDeskStoreNextSort();
bool     wadaDeskStoreSearchable();   // CAP_STORE_SEARCH
// The Built-in tab: the stock apps the drawer shows or hides (untranslated names, as
// the page lists them).
struct WadaDeskStoreBuiltin { char name[24]; uint32_t bit; bool shown; };
int      wadaDeskStoreBuiltins(WadaDeskStoreBuiltin* out, int max);
void     wadaDeskStoreSetShown(uint32_t bit, bool shown);

// ---- Lua apps (and Web) -----------------------------------------------------------
// An installed app runs as on the device, in the LVGL screen: while it is open the
// LVGL screen is drawn again (into the RGB565 framebuffer), and the GTK side shows
// the app's part of it. Coordinates are the framebuffer's pixels. The Web tile (the
// Reader, an LVGL page) is shown and closed the same way.
bool wadaDeskLuaOpen(int act);    // a WADA_DESK_APP_LUA + i tile, or WADA_DESK_APP_WEB
bool wadaDeskLuaIsOpen();         // false once the app closed itself
void wadaDeskLuaClose();          // luaAppDismiss (closeReaderPage)
// The framebuffer (stride `fw` pixels) and the app's rect in it; true when it changed
// since the last call.
bool wadaDeskLuaFrame(const uint16_t** fb, int* fw, int* x, int* y, int* w, int* h);
void wadaDeskLuaPointer(bool down, int x, int y);
void wadaDeskLuaWheel(int x, int y, int dy);
void wadaDeskLuaKey(int code);    // CardKB codes: 0x0D Enter, 0x08, 0x1B, 0x09, 0xB4-0xB7 arrows
void wadaDeskLuaText(const char* utf8);

// ---- Toasts and notifications ----------------------------------------------------
// The app's toasts ("Delivered", "New DM", errors), for the GTK side to show. Takes
// the oldest waiting one; false when none. *subtle: a passing notice, not an alert.
bool wadaDeskTakeAlert(char* text, size_t cap, uint32_t* ms, bool* subtle);
// A message that just came in, for a desktop notification. `quiet` is true when the
// settings say it should make no fuss: Do Not Disturb, a muted channel, or Settings >
// Sound not alerting for its kind. `sound`: it would chime (the Sound switch is on).
struct WadaDeskIncoming {
  int thread;
  bool channel, mention, quiet, sound;
  char title[WADA_DESK_SHOWN];    // the thread
  char sender[WADA_DESK_SHOWN];   // a channel post's sender, or ""
  char text[WADA_DESK_TEXT];
};
bool wadaDeskTakeIncoming(WadaDeskIncoming& out);
// Its chime on the build's own speaker (the Cardputer Zero's): the mention, direct or
// channel one. False where the build has none, so the window beeps instead.
bool wadaDeskChime(bool mention, bool direct);

// ---- Housekeeping ----------------------------------------------------------------
// Change counters: each goes up when its part of the app changed, so a screen
// redraws only when the one it shows did.
struct WadaDeskGens { uint32_t threads, timeline, contacts, theme; };
void wadaDeskGens(WadaDeskGens& out);
// Called each pump: keeps the hidden LVGL screens awake, so the screen timeout,
// the screensaver and the at-a-glance view (all hardware matters) never start, and
// stops LVGL drawing them (nobody sees them; the first call pauses its refresh).
void wadaDeskTick();
void wadaDeskPersist();                          // saves the history now (on quit)
