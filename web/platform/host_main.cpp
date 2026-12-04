// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-host: the real touch UI in an SDL2 window (phase 1 of WEB_BUILD.md).
//
// The native front end of the web board: board.cpp owns the board globals and the
// boot/loop order (shared with web_main.cpp, the Emscripten front end); this file is
// the SDL window, the event pump and the scripted tour.
//
//   wadamesh-host [--headless] [--script FILE] [--shots DIR] [--scale N] [--size WxH]
//                 [--serial PATH | --tcp HOST:PORT] [--read-only] [--desktop | --single]
//     --headless   no window (CI / release gate); the framebuffer is still rendered
//     --script     scripted input: wait/tap/drag/key/type/shot/quit, one per line
//     --shots DIR  where `shot` and F12 write PNGs (default: current directory)
//     --scale N    initial window scale (default 1; the window is resizable)
//     --serial PATH     drive a real MeshCore companion node over USB instead of the demo
//     --tcp HOST[:PORT] the same over the node's TCP companion server (default port 5000)
//     --read-only       never change the node's settings, contacts, channels or clock
//     --desktop    the desktop app (the default of wadamesh-desktop): see "desktop app" below
//     --single     the plain window: one fixed canvas, stretched to the window
//   $WADA_DATA_DIR  the virtual flash (SPIFFS, LittleFS, NVS), default ./wadamesh-data
//
// Desktop app: the UI lays itself out once, at boot, for one canvas size (as a device
// does), so a window that resizes needs a UI that boots again. The window is one process
// (the shell, below) and the UI another (the engine: this binary with --engine), which
// draws into shared memory and takes input over a pipe. The UI is drawn 1:1, like any
// desktop app: a bigger window shows more of it, not a bigger one. While the window is
// dragged the last frame stays as it was; once it settles the engine is restarted at the
// new size, behind that frame, so the window itself never closes. Ctrl +/- zooms (canvas = window / zoom),
// F11 is full screen, right click or the mouse's Back button is Back, Ctrl+C/X/V/A edit
// the text field with the system clipboard, Ctrl+Q quits. The window's size, place and
// zoom are kept in $XDG_CONFIG_HOME/wadamesh/desktop.conf.
#include <Arduino.h>
#include "WebDisplay.h"
#include "WebInput.h"
#include "WebPlatform.h"
#include "BackendSelect.h"
#include "wada_host.h"
#if defined(WADA_SIM_PAGER)
void simPagerHoldKey(uint8_t c, uint32_t ms);   // web/sim_pager/SimPager.cpp
#endif
#include "miniz.h"
#include <SDL.h>
#include <atomic>
#include <climits>
#include <cmath>
#include <string>
#include <vector>
#include <fstream>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sstream>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#endif
#if !defined(WADA_SIM_PAGER)
#include "wada_icon_png.h"   // generated (CMakeLists.txt): kWadaIconPng
#define WADA_HAVE_ICON 1
#endif
#if defined(WADA_ZERO_DESKTOP)
#include <execinfo.h>
// Cardputer Zero HDMI build: a crash prints its backtrace (binary+offset), so a report from
// the device can be resolved with addr2line against the unstripped build.
static void wadaCrashHandler(int sig) {
  void* frames[48];
  const int n = backtrace(frames, 48);
  fprintf(stderr, "[desktop] crash: signal %d, backtrace:\n", sig);
  backtrace_symbols_fd(frames, n, 2);
  signal(sig, SIG_DFL);
  raise(sig);
}
#endif

extern WebDisplay display;   // board.cpp
extern void (*g_wada_restart_hook)();                  // compat/src/arduino_host.cpp
extern void (*g_wada_clipboard_out)(const char* utf8);  // src/ui-touch/UITask.cpp
bool wadaWebFieldEdit(char op, const char* text);       // ...

namespace {
volatile sig_atomic_t s_quit = 0;
void onTerm(int) { s_quit = 1; }
std::string s_shot_dir = ".";

bool savePng(const std::string& path, const uint16_t* fb, int w, int h) {
  std::vector<uint8_t> rgb((size_t)w * h * 3);
  for (size_t i = 0; i < (size_t)w * h; ++i) {
    const uint16_t p = fb[i];
    const uint8_t r = (p >> 11) & 0x1F, g = (p >> 5) & 0x3F, b = p & 0x1F;
    rgb[i * 3 + 0] = (uint8_t)((r << 3) | (r >> 2));
    rgb[i * 3 + 1] = (uint8_t)((g << 2) | (g >> 4));
    rgb[i * 3 + 2] = (uint8_t)((b << 3) | (b >> 2));
  }
  size_t len = 0;
  void* png = tdefl_write_image_to_png_file_in_memory(rgb.data(), w, h, 3, &len);
  if (!png) return false;
  FILE* f = fopen(path.c_str(), "wb");
  bool ok = f && fwrite(png, 1, len, f) == len;
  if (f) fclose(f);
  mz_free(png);
  fprintf(stderr, "[web] screenshot %s %s\n", path.c_str(), ok ? "written" : "FAILED");
  return ok;
}
bool savePng(const std::string& path) { return savePng(path, display.framebuffer(), WADA_WEB_W, WADA_WEB_H); }
std::string shotName() {
  char name[64]; snprintf(name, sizeof name, "/wadamesh-%lu.png", (unsigned long)millis());
  return s_shot_dir + name;
}

// Keys the UI takes beyond CardKB's (src/ui-touch/BleKeyboard.h: BLE_KEY_SPECIAL | n).
constexpr int KEY_SPECIAL = 0x20000000;
constexpr int KEY_HOME = KEY_SPECIAL | 5, KEY_END = KEY_SPECIAL | 6, KEY_PAGE_UP = KEY_SPECIAL | 7,
              KEY_PAGE_DOWN = KEY_SPECIAL | 8, KEY_DELETE = KEY_SPECIAL | 9, KEY_SHIFT_TAB = KEY_SPECIAL | 12;

// A key for the UI. Moving the caret drops a Ctrl+A selection first, as desktop editors do
// (the UI's own handlers keep it, and the next paste or keystroke would replace it all).
void pushKey(int c) {
  const bool moves = (c >= 0xB4 && c <= 0xB7) || c == KEY_HOME || c == KEY_END ||
                     c == KEY_PAGE_UP || c == KEY_PAGE_DOWN;
  if (moves) wadaWebFieldEdit('n', nullptr);
  webKeyPush(c);
}

// SDL key -> the UI's key code (CardKB's, the external-keyboard path the UI already has),
// or 0 for a key the UI doesn't take.
int uiKeyFor(const SDL_Keysym& k) {
  switch (k.sym) {
    case SDLK_RETURN: case SDLK_KP_ENTER: return 0x0D;
    case SDLK_BACKSPACE: return 0x08;
    case SDLK_ESCAPE: case SDLK_AC_BACK: return 0x1B;
    case SDLK_TAB: return (k.mod & KMOD_SHIFT) ? KEY_SHIFT_TAB : 0x09;
    case SDLK_LEFT: return 0xB4;
    case SDLK_UP: return 0xB5;
    case SDLK_DOWN: return 0xB6;
    case SDLK_RIGHT: return 0xB7;
    case SDLK_HOME: return KEY_HOME;
    case SDLK_END: return KEY_END;
    case SDLK_PAGEUP: return KEY_PAGE_UP;
    case SDLK_PAGEDOWN: return KEY_PAGE_DOWN;
    case SDLK_DELETE: return KEY_DELETE;
    default: return 0;
  }
}

// ---- the plain window (--single, the host's default; headless and scripted runs) ----
SDL_Window* s_win = nullptr;
SDL_Renderer* s_ren = nullptr;
SDL_Texture* s_tex = nullptr;

void present() {
  if (!s_ren || !display.takeDirty()) return;
  SDL_UpdateTexture(s_tex, nullptr, display.framebuffer(), WADA_WEB_W * 2);
  SDL_RenderClear(s_ren);
  SDL_RenderCopy(s_ren, s_tex, nullptr, nullptr);
  SDL_RenderPresent(s_ren);
}

void keyDown(const SDL_Keysym& k) {
  if (k.sym == SDLK_F12) { savePng(shotName()); return; }
  if (const int c = uiKeyFor(k)) pushKey(c);
}

int s_mouse_x = 0, s_mouse_y = 0;
void pumpEvents() {
  if (!s_win) return;
  SDL_Event e;
  while (SDL_PollEvent(&e)) {
    switch (e.type) {
      case SDL_QUIT: s_quit = 1; break;
      case SDL_MOUSEBUTTONDOWN: case SDL_MOUSEBUTTONUP:
        if (e.button.button == SDL_BUTTON_LEFT) webPointer(e.type == SDL_MOUSEBUTTONDOWN, e.button.x, e.button.y);
        break;
      case SDL_MOUSEMOTION:
        s_mouse_x = e.motion.x; s_mouse_y = e.motion.y;   // where a wheel turn applies
        if (e.motion.state & SDL_BUTTON_LMASK) webPointer(true, e.motion.x, e.motion.y);
        break;
      case SDL_MOUSEWHEEL: {
        // precise (trackpad) deltas when SDL has them; a wheel notch = 3 lines of 16 px
        const float dy = e.wheel.preciseY != 0 ? e.wheel.preciseY : (float)e.wheel.y;
        const int sign = e.wheel.direction == SDL_MOUSEWHEEL_FLIPPED ? -1 : 1;
        webWheel(s_mouse_x, s_mouse_y, (int)(-dy * sign * 48.0f));
        break;
      }
      case SDL_FINGERDOWN: case SDL_FINGERMOTION: case SDL_FINGERUP:
        webPointer(e.type != SDL_FINGERUP, (int)(e.tfinger.x * WADA_WEB_W), (int)(e.tfinger.y * WADA_WEB_H));
        break;
      case SDL_KEYDOWN: keyDown(e.key.keysym); break;
      case SDL_TEXTINPUT:
        webTextPush(e.text.text);   // any script: ASCII as CardKB codes, the rest as text
        break;
      case SDL_WINDOWEVENT:
        if (e.window.event == SDL_WINDOWEVENT_EXPOSED || e.window.event == SDL_WINDOWEVENT_SIZE_CHANGED) {
          SDL_UpdateTexture(s_tex, nullptr, display.framebuffer(), WADA_WEB_W * 2);
          SDL_RenderClear(s_ren); SDL_RenderCopy(s_ren, s_tex, nullptr, nullptr); SDL_RenderPresent(s_ren);
        }
        break;
      default: break;
    }
  }
}

// ---- scripted input (screenshots, smoke tests, the phase-4 release gate) ------------
struct Script {
  std::vector<std::string> lines;
  size_t pc = 0;
  uint32_t wait_until = 0;
  // an in-flight press: release at release_at
  bool pressing = false; uint32_t release_at = 0;
  int drag_x0 = 0, drag_y0 = 0, drag_x1 = 0, drag_y1 = 0; uint32_t drag_t0 = 0, drag_ms = 0; bool dragging = false;
} s_script;

void scriptStep() {
  const uint32_t now = millis();
  if (s_script.dragging) {
    const uint32_t t = now - s_script.drag_t0;
    if (t >= s_script.drag_ms) { webPointer(true, s_script.drag_x1, s_script.drag_y1); s_script.dragging = false; s_script.pressing = true; s_script.release_at = now + 40; }
    else {
      const float f = (float)t / (float)s_script.drag_ms;
      webPointer(true, s_script.drag_x0 + (int)((s_script.drag_x1 - s_script.drag_x0) * f),
                 s_script.drag_y0 + (int)((s_script.drag_y1 - s_script.drag_y0) * f));
    }
    return;
  }
  if (s_script.pressing) {
    if ((int32_t)(now - s_script.release_at) < 0) return;
    webPointer(false, 0, 0);   // (coordinates of a release are not used)
    s_script.pressing = false;
    s_script.wait_until = now + 120;   // let the UI see the release before the next step
    return;
  }
  if ((int32_t)(now - s_script.wait_until) < 0) return;
  while (s_script.pc < s_script.lines.size()) {
    std::istringstream in(s_script.lines[s_script.pc++]);
    std::string cmd; in >> cmd;
    if (cmd.empty() || cmd[0] == '#') continue;
    fprintf(stderr, "[script] %s\n", s_script.lines[s_script.pc - 1].c_str());
    if (cmd == "wait") { uint32_t ms = 0; in >> ms; s_script.wait_until = now + ms; return; }
    if (cmd == "tap" || cmd == "hold") {
      int x = 0, y = 0; uint32_t ms = (cmd == "tap") ? 60 : 1300; in >> x >> y; if (cmd == "hold") in >> ms;
      webPointer(true, x, y); s_script.pressing = true; s_script.release_at = now + ms; return;
    }
    if (cmd == "drag") {
      in >> s_script.drag_x0 >> s_script.drag_y0 >> s_script.drag_x1 >> s_script.drag_y1 >> s_script.drag_ms;
      if (!s_script.drag_ms) s_script.drag_ms = 300;
      webPointer(true, s_script.drag_x0, s_script.drag_y0);
      s_script.drag_t0 = now; s_script.dragging = true; return;
    }
    if (cmd == "type") {
      std::string rest; std::getline(in, rest);
      if (!rest.empty() && rest[0] == ' ') rest.erase(0, 1);
      for (char c : rest) webKeyPush((uint8_t)c);
      s_script.wait_until = now + 200; return;
    }
    if (cmd == "key") {
      std::string k; in >> k;
      const int code = k == "enter" ? 0x0D : k == "esc" ? 0x1B : k == "bs" ? 0x08 : k == "tab" ? 0x09
                     : k == "left" ? 0xB4 : k == "up" ? 0xB5 : k == "down" ? 0xB6 : k == "right" ? 0xB7
                     : k == "home" ? KEY_HOME : k == "end" ? KEY_END : k == "pgup" ? KEY_PAGE_UP
                     : k == "pgdn" ? KEY_PAGE_DOWN : k == "del" ? KEY_DELETE : k == "backtab" ? KEY_SHIFT_TAB
                     : k.size() > 2 && k[0] == '0' && (k[1] == 'x' || k[1] == 'X')
                         ? (uint8_t)strtoul(k.c_str() + 2, nullptr, 16)   // a raw key byte (M9 function keys)
                     : (uint8_t)(k.empty() ? 0 : k[0]);
      // An optional count pushes the key that many times at once: the device drains
      // several queued keys in one loop pass, before the UI renders (a fast d-pad).
      int count = 1; in >> count; if (count < 1) count = 1;
      for (int i = 0; code && i < count; ++i) pushKey(code);
      s_script.wait_until = now + 150; return;
    }
    if (cmd == "edit") {   // edit c|x|a|v [TEXT]: the desktop app's Ctrl+C/X/A/V on the field being typed in
      std::string op, rest; in >> op; std::getline(in, rest);
      if (!rest.empty() && rest[0] == ' ') rest.erase(0, 1);
      if (!op.empty()) wadaWebFieldEdit(op[0], rest.c_str());
      s_script.wait_until = now + 150; return;
    }
#if defined(WADA_SIM_PAGER)
    if (cmd == "holdkey") {   // holdkey C MS: type C and keep its key down for MS (Pager simulator; C = space for the space bar)
      std::string k; int ms = 1000; in >> k >> ms;
      if (k == "space") k = " ";   // the stream drops a literal blank
      if (k == "shift") k = "\x01";   // a modifier alone, held (Shift, Fn)
      if (k == "fn")    k = "\x02";
      if (!k.empty()) simPagerHoldKey((uint8_t)k[0], (uint32_t)ms);
      s_script.wait_until = now + 50; return;
    }
#endif
    if (cmd == "wheel") {   // wheel X Y DY: a wheel turn over (X, Y), DY canvas pixels (> 0 = down)
      int x = 0, y = 0, dy = 0; in >> x >> y >> dy;
      webWheel(x, y, dy);
      s_script.wait_until = now + 50; return;
    }
    if (cmd == "shot") { std::string n; in >> n; savePng(s_shot_dir + "/" + n + ".png"); continue; }
    if (cmd == "quit") { s_quit = 1; return; }
    fprintf(stderr, "[script] unknown command '%s'\n", cmd.c_str());
  }
}

// ---- the desktop app: shell <-> engine -------------------------------------------------
// One fixed-size record per message, so each write() is atomic on the pipe.
enum : int32_t { M_POINTER = 1, M_WHEEL, M_KEY, M_TEXT, M_PASTE_PART, M_PASTE_END, M_FIELD, M_QUIT, M_CLIP_PART, M_CLIP_END };
struct Msg { int32_t type, a, b, c; char text[40]; };
// The engine's frame: a header (a seqlock: odd while a frame is being written) and the pixels.
struct FrameHdr { uint32_t magic, w, h, pad; std::atomic<uint32_t> seq; };
constexpr size_t kFrameHdr = 64;
constexpr uint32_t kFrameMagic = 0x57414446;   // "WADF"
constexpr int kRestartExit = 75;   // the engine's ESP.restart(): boot it again

void sendMsg(int fd, int32_t type, int32_t a = 0, int32_t b = 0, int32_t c = 0, const char* text = nullptr, size_t n = 0) {
  if (fd < 0) return;
  Msg m{}; m.type = type; m.a = a; m.b = b; m.c = c;
  if (text) memcpy(m.text, text, n < sizeof m.text - 1 ? n : sizeof m.text - 1);
  (void)!write(fd, &m, sizeof m);
}
void sendLong(int fd, int32_t part, int32_t end, const char* s) {   // text longer than one record
  const size_t chunk = sizeof(Msg::text) - 1;
  for (size_t n = s ? strlen(s) : 0, i = 0; i < n; i += chunk) sendMsg(fd, part, 0, 0, 0, s + i, n - i);
  sendMsg(fd, end);
}

// -- engine side (this binary with --engine IN,OUT,FRAME) --
int s_eng_in = -1, s_eng_out = -1;
uint8_t* s_eng_frame = nullptr;
std::string s_eng_paste;

void engineClipboardOut(const char* utf8) { sendLong(s_eng_out, M_CLIP_PART, M_CLIP_END, utf8); }

void enginePump() {
  Msg m;
  for (;;) {
    const ssize_t n = read(s_eng_in, &m, sizeof m);
    if (n == 0) { s_quit = 1; return; }   // the window is gone
    if (n != (ssize_t)sizeof m) return;
    m.text[sizeof m.text - 1] = 0;
    switch (m.type) {
      case M_POINTER: webPointer(m.a != 0, m.b, m.c); break;
      case M_WHEEL: webWheel(m.a, m.b, m.c); break;
      case M_KEY: pushKey(m.a); break;
      case M_TEXT: webTextPush(m.text); break;
      case M_PASTE_PART: s_eng_paste += m.text; break;
      case M_PASTE_END: wadaWebFieldEdit('v', s_eng_paste.c_str()); s_eng_paste.clear(); break;
      case M_FIELD: wadaWebFieldEdit((char)m.a, nullptr); break;
      case M_QUIT: s_quit = 1; return;
      default: break;
    }
  }
}

void enginePublish() {
  int x0, y0, x1, y1;
  if (!display.takeDirtyRect(x0, y0, x1, y1)) return;
  auto* h = reinterpret_cast<FrameHdr*>(s_eng_frame);
  uint16_t* dst = reinterpret_cast<uint16_t*>(s_eng_frame + kFrameHdr);
  const uint16_t* src = display.framebuffer();
  h->seq.fetch_add(1, std::memory_order_acq_rel);   // odd: being written
  for (int y = y0; y < y1; ++y)
    memcpy(dst + (size_t)y * WADA_WEB_W + x0, src + (size_t)y * WADA_WEB_W + x0, (size_t)(x1 - x0) * 2);
  h->seq.fetch_add(1, std::memory_order_acq_rel);
}

int engineMain(const char* spec, const WadaBackendChoice& choice) {
  int fd = -1;
  if (sscanf(spec, "%d,%d,%d", &s_eng_in, &s_eng_out, &fd) != 3) { fprintf(stderr, "[engine] bad --engine %s\n", spec); return 2; }
  struct stat st{};
  if (fstat(fd, &st) != 0 || (size_t)st.st_size < kFrameHdr + (size_t)WADA_WEB_W * WADA_WEB_H * 2) {
    fprintf(stderr, "[engine] frame buffer too small for %dx%d\n", WADA_WEB_W, WADA_WEB_H); return 2;
  }
  s_eng_frame = (uint8_t*)mmap(nullptr, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  close(fd);
  if (s_eng_frame == MAP_FAILED) { perror("[engine] mmap"); return 2; }
  fcntl(s_eng_in, F_SETFL, fcntl(s_eng_in, F_GETFL) | O_NONBLOCK);
  signal(SIGPIPE, SIG_IGN);
  signal(SIGTERM, onTerm); signal(SIGINT, onTerm); signal(SIGHUP, onTerm);
#if defined(WADA_ZERO_DESKTOP)
  signal(SIGSEGV, wadaCrashHandler); signal(SIGBUS, wadaCrashHandler); signal(SIGABRT, wadaCrashHandler);
#endif
  g_wada_clipboard_out = engineClipboardOut;
  // ESP.restart() (a new language, theme or factory reset, Power > Restart): the window
  // boots the UI again.
  g_wada_restart_hook = [] { fflush(stdout); fflush(stderr); _exit(kRestartExit); };
  fprintf(stderr, "[engine] UI at %dx%d\n", WADA_WEB_W, WADA_WEB_H);
  wadaBoardBegin(choice);
  while (!s_quit) {
    enginePump();
    wadaBoardStep();
    enginePublish();
    usleep(4000);
  }
  wadaBoardFlush();   // closing the window is the web board's power-off
  fflush(stdout);
  _exit(0);
}

// -- shell side (the window) --
struct Conf { int x = INT_MIN, y = INT_MIN, w = 0, h = 0; bool max = false, fs = false; float zoom = 0; };
std::string confPath() {
  std::string d;
  if (const char* x = getenv("XDG_CONFIG_HOME"); x && *x) d = x;
  else if (const char* h = getenv("HOME"); h && *h) d = std::string(h) + "/.config";
  else return "";
  return d + "/wadamesh/desktop.conf";
}
Conf loadConf() {
  Conf c;
  std::ifstream f(confPath());
  for (std::string l; std::getline(f, l);) {
    const size_t eq = l.find('=');
    if (eq == std::string::npos) continue;
    const std::string k = l.substr(0, eq), v = l.substr(eq + 1);
    if (k == "x") c.x = atoi(v.c_str());
    else if (k == "y") c.y = atoi(v.c_str());
    else if (k == "width") c.w = atoi(v.c_str());
    else if (k == "height") c.h = atoi(v.c_str());
    else if (k == "maximized") c.max = v == "1";
    else if (k == "fullscreen") c.fs = v == "1";
    else if (k == "zoom") c.zoom = (float)atof(v.c_str());
  }
  return c;
}
void saveConf(const Conf& c) {
  const std::string p = confPath();
  if (p.empty()) return;
  wadaHostMkdirs(p.substr(0, p.rfind('/')));
  FILE* f = fopen(p.c_str(), "w");
  if (!f) return;
  fprintf(f, "# wadamesh desktop window (written on close)\nx=%d\ny=%d\nwidth=%d\nheight=%d\nmaximized=%d\nfullscreen=%d\nzoom=%g\n",
          c.x, c.y, c.w, c.h, c.max ? 1 : 0, c.fs ? 1 : 0, c.zoom);
  fclose(f);
}

// A small PNG reader for the window icon (8-bit RGBA, not interlaced: what the app's icon is).
bool decodePngRgba(const uint8_t* p, size_t n, std::vector<uint8_t>& out, int& w, int& h) {
  if (n < 8 || memcmp(p, "\x89PNG\r\n\x1a\n", 8) != 0) return false;
  std::vector<uint8_t> z;
  auto be = [](const uint8_t* b) { return (uint32_t)b[0] << 24 | (uint32_t)b[1] << 16 | (uint32_t)b[2] << 8 | b[3]; };
  for (size_t i = 8; i + 12 <= n;) {
    const uint32_t len = be(p + i);
    const uint8_t* type = p + i + 4;
    const uint8_t* d = p + i + 8;
    if (i + 12 + len > n) return false;
    if (!memcmp(type, "IHDR", 4)) {
      w = (int)be(d); h = (int)be(d + 4);
      if (d[8] != 8 || d[9] != 6 || d[12] != 0) return false;   // 8-bit RGBA, no interlace
    } else if (!memcmp(type, "IDAT", 4)) z.insert(z.end(), d, d + len);
    i += 12 + len;
  }
  if (w <= 0 || h <= 0 || w > 1024 || h > 1024 || z.empty()) return false;
  size_t rawLen = 0;
  uint8_t* raw = (uint8_t*)tinfl_decompress_mem_to_heap(z.data(), z.size(), &rawLen, TINFL_FLAG_PARSE_ZLIB_HEADER);
  const size_t stride = (size_t)w * 4;
  if (!raw || rawLen < (stride + 1) * h) { mz_free(raw); return false; }
  out.assign(stride * h, 0);
  for (int y = 0; y < h; ++y) {
    const uint8_t f = raw[y * (stride + 1)];
    const uint8_t* s = raw + y * (stride + 1) + 1;
    uint8_t* o = out.data() + y * stride;
    const uint8_t* up = y ? o - stride : nullptr;
    for (size_t x = 0; x < stride; ++x) {
      const int a = x >= 4 ? o[x - 4] : 0, b = up ? up[x] : 0, c = (up && x >= 4) ? up[x - 4] : 0;
      int v = s[x];
      switch (f) {
        case 1: v += a; break;
        case 2: v += b; break;
        case 3: v += (a + b) / 2; break;
        case 4: { const int pp = a + b - c, pa = abs(pp - a), pb = abs(pp - b), pc = abs(pp - c);
                  v += (pa <= pb && pa <= pc) ? a : pb <= pc ? b : c; break; }
        default: break;
      }
      o[x] = (uint8_t)v;
    }
  }
  mz_free(raw);
  return true;
}

struct Shell {
  std::string self;                  // this binary, for the engine
  std::vector<std::string> engineArgs;
  Conf conf;
  bool zero = false;                 // the Cardputer Zero: "full screen" is a borderless maximized window
  // the engine
  pid_t pid = -1;
  int to = -1, from = -1;
  uint8_t* frame = nullptr; size_t frameLen = 0;
  int ew = 0, eh = 0;                // its canvas
  float ez = 1, cz = 1;              // its zoom; the last canvasFor()'s
  uint32_t started = 0, stopAt = 0, lastSeq = 0;
  bool stopping = false;
  std::string clip;
  // what's on screen
  std::vector<uint16_t> px; int fw = 0, fh = 0; float fz = 1;
  SDL_Texture* tex = nullptr; int tw = 0, th = 0;
  bool redraw = true;
  uint32_t resizedAt = 0;
  uint32_t titleUntil = 0;
  bool leftDown = false;
  int mx = 0, my = 0;
} sh;

const float kZooms[] = {0.75f, 1.0f, 1.25f, 1.5f, 1.75f, 2.0f, 2.5f, 3.0f};
constexpr int kMinCanvasW = 480, kMinCanvasH = 320, kMaxCanvas = 2048;

float zoom() { return sh.conf.zoom > 0 ? sh.conf.zoom : 1.0f; }   // 0 in the file: 100%
void canvasFor(int w, int h, int& cw, int& ch) {
  float z = zoom();
  z = std::max(z, std::max(w / (float)kMaxCanvas, h / (float)kMaxCanvas));
  z = std::min(z, std::max(0.25f, std::min(w / (float)kMinCanvasW, h / (float)kMinCanvasH)));
  cw = std::max(240, std::min(kMaxCanvas, (int)lroundf(w / z)));
  ch = std::max(240, std::min(kMaxCanvas, (int)lroundf(h / z)));
  sh.cz = z;
}

bool spawnEngine(int cw, int ch) {
  const size_t len = kFrameHdr + (size_t)cw * ch * 2;
  const char* rt = getenv("XDG_RUNTIME_DIR");
  std::string tmpl = std::string(rt && *rt ? rt : "/tmp") + "/wadamesh-frame-XXXXXX";
  int fd = mkstemp(&tmpl[0]);
  if (fd < 0) { perror("[desktop] frame buffer"); return false; }
  unlink(tmpl.c_str());
  if (ftruncate(fd, (off_t)len) != 0) { perror("[desktop] frame buffer"); close(fd); return false; }
  uint8_t* mem = (uint8_t*)mmap(nullptr, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (mem == MAP_FAILED) { perror("[desktop] mmap"); close(fd); return false; }
  auto* hdr = reinterpret_cast<FrameHdr*>(mem);
  hdr->magic = kFrameMagic; hdr->w = (uint32_t)cw; hdr->h = (uint32_t)ch;
  new (&hdr->seq) std::atomic<uint32_t>(0);
  int to[2], from[2];
  if (pipe(to) != 0 || pipe(from) != 0) { perror("[desktop] pipe"); munmap(mem, len); close(fd); return false; }
  fcntl(to[1], F_SETFD, FD_CLOEXEC); fcntl(from[0], F_SETFD, FD_CLOEXEC);
  fcntl(to[1], F_SETFL, O_NONBLOCK); fcntl(from[0], F_SETFL, O_NONBLOCK);
  char spec[48], size[32];
  snprintf(spec, sizeof spec, "%d,%d,%d", to[0], from[1], fd);
  snprintf(size, sizeof size, "%dx%d", cw, ch);
  std::vector<std::string> args = {sh.self, "--engine", spec, "--size", size};
  args.insert(args.end(), sh.engineArgs.begin(), sh.engineArgs.end());
  std::vector<char*> argv;
  for (auto& a : args) argv.push_back(&a[0]);
  argv.push_back(nullptr);
  const pid_t pid = fork();
  if (pid == 0) {
    execv(sh.self.c_str(), argv.data());
    _exit(127);
  }
  close(to[0]); close(from[1]); close(fd);
  if (pid < 0) { perror("[desktop] fork"); close(to[1]); close(from[0]); munmap(mem, len); return false; }
  if (sh.frame) munmap(sh.frame, sh.frameLen);
  sh.pid = pid; sh.to = to[1]; sh.from = from[0];
  sh.frame = mem; sh.frameLen = len; sh.ew = cw; sh.eh = ch; sh.ez = sh.cz;
  sh.started = millis(); sh.stopping = false; sh.lastSeq = 0; sh.clip.clear();
  fprintf(stderr, "[desktop] UI engine %d at %dx%d\n", (int)pid, cw, ch);
  return true;
}

void stopEngine() {
  if (sh.pid <= 0 || sh.stopping) return;
  sendMsg(sh.to, M_QUIT);
  sh.stopping = true; sh.stopAt = millis();
}

void closeEngineLink() {
  if (sh.to >= 0) close(sh.to);
  if (sh.from >= 0) close(sh.from);
  sh.to = sh.from = -1; sh.pid = -1;
}

// A frame from the engine, if it has finished a new one.
void pullFrame() {
  if (!sh.frame || sh.pid <= 0) return;
  auto* hdr = reinterpret_cast<FrameHdr*>(sh.frame);
  const uint32_t s1 = hdr->seq.load(std::memory_order_acquire);
  if (s1 == sh.lastSeq || (s1 & 1)) return;
  const size_t n = (size_t)sh.ew * sh.eh;
  if (sh.px.size() != n) sh.px.resize(n);
  memcpy(sh.px.data(), sh.frame + kFrameHdr, n * 2);
  if (hdr->seq.load(std::memory_order_acquire) != s1) return;   // torn: the next pass takes it
  sh.lastSeq = s1; sh.fw = sh.ew; sh.fh = sh.eh; sh.fz = sh.ez;
  if (!sh.tex || sh.tw != sh.fw || sh.th != sh.fh) {
    if (sh.tex) SDL_DestroyTexture(sh.tex);
    sh.tex = SDL_CreateTexture(s_ren, SDL_PIXELFORMAT_RGB565, SDL_TEXTUREACCESS_STREAMING, sh.fw, sh.fh);
    sh.tw = sh.fw; sh.th = sh.fh;
  }
  SDL_UpdateTexture(sh.tex, nullptr, sh.px.data(), sh.fw * 2);
  sh.redraw = true;
}

// Where the frame goes in the window, in renderer pixels: at the zoom it was made for
// (on a HiDPI screen, times the screen's scale), from the top left. Mid-resize it is cut
// off or has a margin until the UI is laid out again, as in any desktop app.
SDL_Rect frameRect() {
  int ow = 0, oh = 0, ww = 1, wh = 1;
  SDL_GetRendererOutputSize(s_ren, &ow, &oh);
  SDL_GetWindowSize(s_win, &ww, &wh);
  if (sh.fw <= 0 || sh.fh <= 0) return SDL_Rect{0, 0, ow, oh};
  const float s = sh.fz * ow / (float)std::max(1, ww);
  int w = (int)lroundf(sh.fw * s), h = (int)lroundf(sh.fh * s);
  // The canvas is rounded to whole pixels: fill the window when it is the size it was made for.
  if (std::abs(w - ow) <= (int)ceilf(s) && std::abs(h - oh) <= (int)ceilf(s)) { w = ow; h = oh; }
  return SDL_Rect{0, 0, w, h};
}

void draw() {
  if (!sh.redraw) return;
  sh.redraw = false;
  SDL_SetRenderDrawColor(s_ren, 0, 0, 0, 255);
  SDL_RenderClear(s_ren);
  if (sh.tex) { const SDL_Rect r = frameRect(); SDL_RenderCopy(s_ren, sh.tex, nullptr, &r); }
  SDL_RenderPresent(s_ren);
}

// Window coordinates -> canvas pixels; false while the engine is changing size.
bool toCanvas(int x, int y, int& cx, int& cy) {
  if (sh.pid <= 0 || sh.stopping || sh.fw != sh.ew || sh.fh != sh.eh || sh.fw <= 0) return false;
  int ww = 1, wh = 1, ow = 1, oh = 1;
  SDL_GetWindowSize(s_win, &ww, &wh);
  SDL_GetRendererOutputSize(s_ren, &ow, &oh);
  const SDL_Rect r = frameRect();
  const float px = x * (ow / (float)ww), py = y * (oh / (float)wh);
  if (px >= r.x + r.w || py >= r.y + r.h) return false;   // the margin while a resize settles
  cx = std::max(0, std::min(sh.fw - 1, (int)((px - r.x) * sh.fw / r.w)));
  cy = std::max(0, std::min(sh.fh - 1, (int)((py - r.y) * sh.fh / r.h)));
  return true;
}

void showTitle(const char* extra) {
  if (!extra) { SDL_SetWindowTitle(s_win, "WADAMESH"); sh.titleUntil = 0; return; }
  char t[64]; snprintf(t, sizeof t, "WADAMESH - %s", extra);
  SDL_SetWindowTitle(s_win, t);
  sh.titleUntil = millis() + 2000;
}

void setZoom(int dir) {   // +1 / -1 a step, 0 back to 100%
  const float cur = zoom();
  float z = 0;
  if (dir > 0) { z = kZooms[sizeof kZooms / sizeof *kZooms - 1]; for (float s : kZooms) if (s > cur + 0.01f) { z = s; break; } }
  else if (dir < 0) { z = kZooms[0]; for (float s : kZooms) if (s < cur - 0.01f) z = s; }
  sh.conf.zoom = std::fabs(z - 1.0f) < 0.01f ? 0 : z;
  char t[32];
  snprintf(t, sizeof t, "zoom %d%%", (int)lroundf(zoom() * 100));
  showTitle(t);
  sh.resizedAt = millis() - 10000;   // lay out again now
}

bool isFullscreen() {
  if (sh.zero) return sh.conf.fs;
  return (SDL_GetWindowFlags(s_win) & SDL_WINDOW_FULLSCREEN) != 0;
}
void setFullscreen(bool on) {
  sh.conf.fs = on;
  if (!sh.zero || getenv("WADA_REAL_FULLSCREEN")) { SDL_SetWindowFullscreen(s_win, on ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0); return; }
  // The Zero's desktop (labwc + Xwayland) froze a real full-screen window on its first
  // frame: a maximized window without its frame instead.
  SDL_SetWindowBordered(s_win, on ? SDL_FALSE : SDL_TRUE);
  if (on) SDL_MaximizeWindow(s_win);
  else if (!sh.conf.max) SDL_RestoreWindow(s_win);
}

void noteGeometry() {   // the window's normal size and place (not maximized or full screen)
  const Uint32 f = SDL_GetWindowFlags(s_win);
  if (f & (SDL_WINDOW_MAXIMIZED | SDL_WINDOW_FULLSCREEN | SDL_WINDOW_MINIMIZED)) return;
  if (sh.conf.fs) return;
  SDL_GetWindowSize(s_win, &sh.conf.w, &sh.conf.h);
  SDL_GetWindowPosition(s_win, &sh.conf.x, &sh.conf.y);
}

void shellKey(const SDL_Keysym& k) {
  const bool ctrl = (k.mod & (KMOD_CTRL | KMOD_GUI)) != 0;
  if (ctrl) {
    switch (k.sym) {
      case SDLK_q: case SDLK_w: s_quit = 1; return;
      case SDLK_c: case SDLK_x: case SDLK_a: sendMsg(sh.to, M_FIELD, (int32_t)k.sym); return;
      case SDLK_v:
        if (char* t = SDL_GetClipboardText()) { if (*t) sendLong(sh.to, M_PASTE_PART, M_PASTE_END, t); SDL_free(t); }
        return;
      case SDLK_EQUALS: case SDLK_PLUS: case SDLK_KP_PLUS: setZoom(1); return;
      case SDLK_MINUS: case SDLK_KP_MINUS: setZoom(-1); return;
      case SDLK_0: case SDLK_KP_0: setZoom(0); return;
      default: break;
    }
  }
  if (k.sym == SDLK_F11 || (k.sym == SDLK_RETURN && (k.mod & KMOD_ALT))) { setFullscreen(!isFullscreen()); return; }
  if (k.sym == SDLK_F12 && !sh.px.empty()) { savePng(shotName(), sh.px.data(), sh.fw, sh.fh); return; }
  if (k.sym == SDLK_ESCAPE && sh.conf.fs && (k.mod & KMOD_SHIFT)) { setFullscreen(false); return; }
  if (ctrl && k.sym != SDLK_TAB) return;   // other shortcuts are not the UI's
  if (const int c = uiKeyFor(k)) sendMsg(sh.to, M_KEY, c);
}

void shellEvent(const SDL_Event& e) {
  int cx, cy;
  switch (e.type) {
    case SDL_QUIT: s_quit = 1; break;
    case SDL_MOUSEBUTTONDOWN: case SDL_MOUSEBUTTONUP: {
      const bool down = e.type == SDL_MOUSEBUTTONDOWN;
      if (e.button.button == SDL_BUTTON_LEFT) {
        if (down && !toCanvas(e.button.x, e.button.y, cx, cy)) break;
        if (!down && !sh.leftDown) break;
        if (!down) toCanvas(e.button.x, e.button.y, cx, cy);
        sh.leftDown = down;
        sendMsg(sh.to, M_POINTER, down, cx, cy);
      } else if (down && (e.button.button == SDL_BUTTON_RIGHT || e.button.button == SDL_BUTTON_X1)) {
        sendMsg(sh.to, M_KEY, 0x1B);   // Back
      }
      break;
    }
    case SDL_MOUSEMOTION:
      sh.mx = e.motion.x; sh.my = e.motion.y;
      if (sh.leftDown && toCanvas(e.motion.x, e.motion.y, cx, cy)) sendMsg(sh.to, M_POINTER, 1, cx, cy);
      break;
    case SDL_MOUSEWHEEL: {
      const float dy = e.wheel.preciseY != 0 ? e.wheel.preciseY : (float)e.wheel.y;
      const int sign = e.wheel.direction == SDL_MOUSEWHEEL_FLIPPED ? -1 : 1;
      if ((SDL_GetModState() & KMOD_CTRL) && dy != 0) { setZoom(dy * sign > 0 ? 1 : -1); break; }
      if (toCanvas(sh.mx, sh.my, cx, cy)) sendMsg(sh.to, M_WHEEL, cx, cy, (int)(-dy * sign * 48.0f));
      break;
    }
    case SDL_FINGERDOWN: case SDL_FINGERMOTION: case SDL_FINGERUP:
      if (sh.pid > 0 && !sh.stopping && sh.fw == sh.ew)
        sendMsg(sh.to, M_POINTER, e.type != SDL_FINGERUP, (int)(e.tfinger.x * sh.ew), (int)(e.tfinger.y * sh.eh));
      break;
    case SDL_KEYDOWN: shellKey(e.key.keysym); break;
    case SDL_TEXTINPUT:
      if (!(SDL_GetModState() & (KMOD_CTRL | KMOD_GUI))) sendMsg(sh.to, M_TEXT, 0, 0, 0, e.text.text, strlen(e.text.text));
      break;
    case SDL_WINDOWEVENT:
      switch (e.window.event) {
        case SDL_WINDOWEVENT_SIZE_CHANGED: sh.resizedAt = millis(); noteGeometry(); sh.redraw = true; break;
        case SDL_WINDOWEVENT_MOVED: noteGeometry(); break;
        case SDL_WINDOWEVENT_MAXIMIZED: if (!sh.conf.fs) sh.conf.max = true; break;
        case SDL_WINDOWEVENT_RESTORED: if (!sh.conf.fs) sh.conf.max = false; sh.redraw = true; break;
        case SDL_WINDOWEVENT_EXPOSED: sh.redraw = true; break;
        case SDL_WINDOWEVENT_FOCUS_LOST:
          if (sh.leftDown) { sh.leftDown = false; sendMsg(sh.to, M_POINTER, 0, 0, 0); }
          break;
        default: break;
      }
      break;
    default: break;
  }
}

void readEngine() {
  Msg m;
  while (sh.from >= 0 && read(sh.from, &m, sizeof m) == (ssize_t)sizeof m) {
    m.text[sizeof m.text - 1] = 0;
    if (m.type == M_CLIP_PART) sh.clip += m.text;
    else if (m.type == M_CLIP_END) { SDL_SetClipboardText(sh.clip.c_str()); sh.clip.clear(); }
  }
}

// The engine ended: a resize (boot it at the new size), a restart, or the app is closing.
void reapEngine() {
  if (sh.pid <= 0) return;
  int st = 0;
  const pid_t r = waitpid(sh.pid, &st, WNOHANG);
  if (r == 0) {
    if (sh.stopping && millis() - sh.stopAt > 10000) { kill(sh.pid, SIGKILL); }
    return;
  }
  const bool wasStopping = sh.stopping;
  const uint32_t ran = millis() - sh.started;
  closeEngineLink();
  sh.stopping = false;
  int ww, wh, cw, ch;
  SDL_GetWindowSize(s_win, &ww, &wh);
  canvasFor(ww, wh, cw, ch);
  if (s_quit) return;
  if (wasStopping || (WIFEXITED(st) && WEXITSTATUS(st) == kRestartExit)) { spawnEngine(cw, ch); return; }
  if (WIFEXITED(st) && WEXITSTATUS(st) == 0) { s_quit = 1; return; }   // closed (a signal to the engine)
  fprintf(stderr, "[desktop] UI engine ended (%s %d) after %u s\n", WIFSIGNALED(st) ? "signal" : "exit",
          WIFSIGNALED(st) ? WTERMSIG(st) : WEXITSTATUS(st), (unsigned)(ran / 1000));
  if (ran > 15000) spawnEngine(cw, ch);   // a crash after a while: carry on
  else s_quit = 1;                        // at boot: it would only crash again
}

// The window has settled at a size the UI isn't laid out for: boot the UI at that size.
void maybeRelayout() {
  if (sh.pid <= 0 || sh.stopping || millis() - sh.resizedAt < 350) return;
  int ww, wh, cw, ch;
  SDL_GetWindowSize(s_win, &ww, &wh);
  canvasFor(ww, wh, cw, ch);
  if (cw == sh.ew && ch == sh.eh) return;
  if (sh.leftDown) return;   // mid-drag inside the UI
  stopEngine();
}

std::string selfPath(const char* argv0) {
  char buf[4096];
#if defined(__APPLE__)
  uint32_t n = sizeof buf;
  if (_NSGetExecutablePath(buf, &n) == 0) { char r[4096]; if (realpath(buf, r)) return r; return buf; }
#else
  const ssize_t n = readlink("/proc/self/exe", buf, sizeof buf - 1);
  if (n > 0) { buf[n] = 0; return buf; }
#endif
  char r[4096];
  return realpath(argv0, r) ? r : argv0;
}

int pickDisplay() {
#if defined(WADA_ZERO_DESKTOP)
  // Pick the TV: the Zero's own LCD can show up as a second screen of the desktop, and a
  // window that goes full screen there never reaches the HDMI. The display named HDMI,
  // else the biggest one; WADA_DISPLAY=<n> picks one by number.
  const int n = SDL_GetNumVideoDisplays();
  int best = 0; long bestArea = -1; bool hdmi = false;
  for (int i = 0; i < n; ++i) {
    SDL_Rect r{}; SDL_GetDisplayBounds(i, &r);
    const char* nm = SDL_GetDisplayName(i);
    const bool h = nm && (strstr(nm, "HDMI") || strstr(nm, "hdmi"));
    fprintf(stderr, "[desktop] display %d: %s %dx%d at %d,%d\n", i, nm ? nm : "?", r.w, r.h, r.x, r.y);
    const long area = (long)r.w * r.h;
    if ((h && !hdmi) || (h == hdmi && area > bestArea)) { best = i; bestArea = area; hdmi = h; }
  }
  if (const char* e = getenv("WADA_DISPLAY")) best = atoi(e);
  fprintf(stderr, "[desktop] using display %d\n", best);
  return best;
#else
  return 0;
#endif
}

int shellMain(const std::string& self, const std::vector<std::string>& engineArgs) {
  sh.self = self;
  sh.engineArgs = engineArgs;
#if defined(WADA_ZERO_DESKTOP)
  sh.zero = true;
  signal(SIGSEGV, wadaCrashHandler); signal(SIGBUS, wadaCrashHandler); signal(SIGABRT, wadaCrashHandler);
#endif
  signal(SIGPIPE, SIG_IGN);
  signal(SIGTERM, onTerm); signal(SIGINT, onTerm); signal(SIGHUP, onTerm);
  // The window's class/app id, so the desktop's menu entry (StartupWMClass) and icon match it.
  setenv("SDL_VIDEO_X11_WMCLASS", "wadamesh", 0);
  setenv("SDL_VIDEO_WAYLAND_WMCLASS", "wadamesh", 0);
  SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "linear");
#if defined(WADA_ZERO_DESKTOP)
  // Draw on the CPU: the Pi's Mesa EGL path crashed in dri2_query_image on the first
  // present (Debian 13, Mesa 26.2 backport). WADA_GPU=1 tries the GPU renderer again.
  if (!getenv("WADA_GPU")) setenv("SDL_RENDER_DRIVER", "software", 0);
#endif
  if (SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS) != 0) { fprintf(stderr, "SDL_Init: %s\n", SDL_GetError()); return 1; }
  sh.conf = loadConf();
  const int disp = pickDisplay();
  SDL_Rect area{0, 0, 1280, 720};
  if (SDL_GetDisplayUsableBounds(disp, &area) != 0) SDL_GetDisplayBounds(disp, &area);
  int w = sh.conf.w, h = sh.conf.h;
  // First run. The Zero's default graphics memory (cma-64) can't back a window much
  // bigger than 800x480 next to a 1080p desktop (CARDPUTER_ZERO.md, HDMI desktop mode).
  if (w < kMinCanvasW || h < kMinCanvasH) { w = sh.zero ? 800 : 1024; h = sh.zero ? 480 : 640; }
  w = std::min(w, std::max(kMinCanvasW, area.w)); h = std::min(h, std::max(kMinCanvasH, area.h));
  int x = SDL_WINDOWPOS_CENTERED_DISPLAY(disp), y = x;
  // The place it had, if that is still on this screen.
  if (sh.conf.x != INT_MIN && sh.conf.x + w / 2 >= area.x && sh.conf.x + w / 2 < area.x + area.w &&
      sh.conf.y >= area.y - 40 && sh.conf.y + 40 < area.y + area.h) { x = sh.conf.x; y = sh.conf.y; }
  else { sh.conf.x = INT_MIN; }
  Uint32 flags = SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI;
  const bool envFull = getenv("WADA_FULLSCREEN") && atoi(getenv("WADA_FULLSCREEN"));
  if (sh.conf.max || (sh.zero && envFull)) flags |= SDL_WINDOW_MAXIMIZED;
  s_win = SDL_CreateWindow("WADAMESH", x, y, w, h, flags);
  if (!s_win) { fprintf(stderr, "[desktop] no window: %s\n", SDL_GetError()); return 1; }
  SDL_SetWindowMinimumSize(s_win, kMinCanvasW, kMinCanvasH);
#if defined(WADA_HAVE_ICON)
  {
    std::vector<uint8_t> rgba; int iw = 0, ih = 0;
    if (decodePngRgba(kWadaIconPng, sizeof kWadaIconPng, rgba, iw, ih)) {
      if (SDL_Surface* s = SDL_CreateRGBSurfaceFrom(rgba.data(), iw, ih, 32, iw * 4,
                                                    0x000000FF, 0x0000FF00, 0x00FF0000, 0xFF000000)) {
        SDL_SetWindowIcon(s_win, s);
        SDL_FreeSurface(s);
      }
    }
  }
#endif
  s_ren = SDL_CreateRenderer(s_win, -1, SDL_RENDERER_ACCELERATED | SDL_RENDERER_PRESENTVSYNC);
  if (!s_ren) s_ren = SDL_CreateRenderer(s_win, -1, 0);
  if (!s_ren) { fprintf(stderr, "[desktop] no renderer: %s\n", SDL_GetError()); return 1; }
  fprintf(stderr, "[desktop] SDL video %s, window %dx%d\n", SDL_GetCurrentVideoDriver(), w, h);
  SDL_StartTextInput();
  if (sh.conf.max || (sh.zero && envFull)) SDL_MaximizeWindow(s_win);
  if (sh.conf.fs || (!sh.zero && envFull)) setFullscreen(true);
  SDL_RaiseWindow(s_win);
  // Paint the window at once (black), then boot the UI at the size the window got.
  draw();
  SDL_PumpEvents();
  SDL_GetWindowSize(s_win, &w, &h);
  int cw, ch;
  canvasFor(w, h, cw, ch);
  if (!spawnEngine(cw, ch)) return 1;
  setenv("WADA_NO_SPLASH", "1", 1);   // the boot splash once per window, not at every new size
  noteGeometry();

  while (!s_quit) {
    SDL_Event e;
    if (SDL_WaitEventTimeout(&e, 8)) {
      shellEvent(e);
      while (SDL_PollEvent(&e)) shellEvent(e);
    }
    readEngine();
    pullFrame();
    reapEngine();
    maybeRelayout();
    if (sh.titleUntil && (int32_t)(millis() - sh.titleUntil) >= 0) showTitle(nullptr);
    draw();
  }
  // Closing: the engine saves what the device saves on power-off, then the window goes.
  noteGeometry();
  saveConf(sh.conf);
  if (sh.pid > 0) {
    sendMsg(sh.to, M_QUIT);
    kill(sh.pid, SIGTERM);
    int st;
    for (int i = 0; i < 500 && waitpid(sh.pid, &st, WNOHANG) == 0; ++i) {
      SDL_Event e; while (SDL_PollEvent(&e)) {}
      SDL_Delay(20);
    }
    if (waitpid(sh.pid, &st, WNOHANG) == 0) { kill(sh.pid, SIGKILL); waitpid(sh.pid, &st, 0); }
  }
  if (sh.tex) SDL_DestroyTexture(sh.tex);
  SDL_DestroyRenderer(s_ren); SDL_DestroyWindow(s_win); SDL_Quit();
  return 0;
}
}  // namespace

bool wadaHostStep() {
  pumpEvents();
  if (!s_script.lines.empty()) scriptStep();
  wadaBoardStep();
  present();
  return !s_quit;
}

int main(int argc, char** argv) {
  bool headless = false;
  int scale = 1;
  std::string script_path, engine;
#if defined(WADA_ZERO_DESKTOP)
  bool desktop = !getenv("WADA_SINGLE");   // wadamesh-desktop is the desktop app
  // Its look is its own, apart from the LCD app's on the same data dir (TouchPrefsStore.cpp).
  setenv("WADA_PREFS_PROFILE", "desktop", 0);
#else
  bool desktop = false;
#endif
  std::vector<std::string> engineArgs;   // what the engine needs of ours: the node, the shots dir
  WadaBackendChoice choice;   // the demo unless a node is named
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    if (a == "--headless") headless = true;
    else if (a == "--script" && i + 1 < argc) script_path = argv[++i];
    else if (a == "--shots" && i + 1 < argc) { s_shot_dir = argv[++i]; engineArgs.insert(engineArgs.end(), {a, s_shot_dir}); }
    else if (a == "--scale" && i + 1 < argc) scale = atoi(argv[++i]);
    else if (a == "--size" && i + 1 < argc) {   // e.g. 480x960: a phone's portrait canvas
      int w = 0, h = 0;
      if (sscanf(argv[++i], "%dx%d", &w, &h) == 2) wadaWebSetSize(w, h);
    }
    else if (a == "--serial" && i + 1 < argc) { choice.kind = "serial"; choice.arg = argv[++i]; engineArgs.insert(engineArgs.end(), {a, choice.arg}); }
    else if (a == "--tcp" && i + 1 < argc) { choice.kind = "tcp"; choice.arg = argv[++i]; engineArgs.insert(engineArgs.end(), {a, choice.arg}); }
    else if (a == "--read-only") { choice.read_only = true; engineArgs.push_back(a); }
    else if (a == "--engine" && i + 1 < argc) engine = argv[++i];
    else if (a == "--desktop") desktop = true;
    else if (a == "--single") desktop = false;
  }
  setvbuf(stdout, nullptr, _IOLBF, 0);
  if (!engine.empty()) return engineMain(engine.c_str(), choice);
  // A headless run (the smoke tour, CI) stays offline unless asked: no map tiles from
  // the network in its screenshots (compat/wada_http.h).
  if (headless) setenv("WADA_NET", "0", 0);
  if (!script_path.empty()) {
    std::ifstream f(script_path);
    for (std::string l; std::getline(f, l);) s_script.lines.push_back(l);
    if (s_script.lines.empty()) fprintf(stderr, "[web] script %s is empty or missing\n", script_path.c_str());
  }
  wadaHostMkdirs(s_shot_dir);
  if (desktop && !headless && s_script.lines.empty()) {
    const int rc = shellMain(selfPath(argv[0]), engineArgs);
    fflush(stdout);
    _exit(rc);
  }

  if (!headless) {
#if defined(WADA_ZERO_DESKTOP)
    signal(SIGSEGV, wadaCrashHandler); signal(SIGBUS, wadaCrashHandler); signal(SIGABRT, wadaCrashHandler);
    if (!getenv("WADA_GPU")) setenv("SDL_RENDER_DRIVER", "software", 0);   // (see shellMain)
#endif
    if (SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS) != 0) { fprintf(stderr, "SDL_Init: %s\n", SDL_GetError()); return 1; }
    if (scale < 1) scale = 1;
    const int disp = pickDisplay();
    s_win = SDL_CreateWindow("wadamesh", SDL_WINDOWPOS_CENTERED_DISPLAY(disp), SDL_WINDOWPOS_CENTERED_DISPLAY(disp), WADA_WEB_W * scale,
                             WADA_WEB_H * scale, SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI);
    s_ren = SDL_CreateRenderer(s_win, -1, SDL_RENDERER_ACCELERATED | SDL_RENDERER_PRESENTVSYNC);
    if (!s_ren) s_ren = SDL_CreateRenderer(s_win, -1, 0);
    SDL_RenderSetLogicalSize(s_ren, WADA_WEB_W, WADA_WEB_H);   // mouse coordinates arrive in canvas pixels
    s_tex = SDL_CreateTexture(s_ren, SDL_PIXELFORMAT_RGB565, SDL_TEXTUREACCESS_STREAMING, WADA_WEB_W, WADA_WEB_H);
    SDL_StartTextInput();
    // WADA_FULLSCREEN=1: fill the screen
    if (getenv("WADA_FULLSCREEN") && atoi(getenv("WADA_FULLSCREEN"))) SDL_SetWindowFullscreen(s_win, SDL_WINDOW_FULLSCREEN_DESKTOP);
  }

  wadaBoardBegin(choice);   // demo, or the companion node --serial / --tcp named

  while (wadaHostStep()) SDL_Delay(4);
  // Closing the window is the web board's power-off: flush what the device flushes
  // on its deliberate power paths (chat history is written lazily).
  wadaBoardFlush();

  if (s_win) { SDL_DestroyTexture(s_tex); SDL_DestroyRenderer(s_ren); SDL_DestroyWindow(s_win); SDL_Quit(); }
  fflush(stdout);
  _exit(0);   // detached host tasks may still be sleeping; do not unwind them
}
