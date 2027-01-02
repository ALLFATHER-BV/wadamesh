// SPDX-License-Identifier: GPL-3.0-or-later
// wadaHttpRequest (compat/wada_http.h): the firmware's tile server and Store, same-origin;
// other servers directly (CORS); never the update check, OTA or reports.
#include "wada_http.h"
#include "HTTPClient.h"
#include "wada_host.h"
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <cstdio>
#include <strings.h>
#if defined(__EMSCRIPTEN__)
#include <emscripten.h>
#include <emscripten/fetch.h>
#include <emscripten/threading.h>
#else
#include <curl/curl.h>
#include <mutex>
#endif

#if !defined(WADA_TILE_SERVER) || !defined(WADA_STORE_BASE)
#error "WADA_TILE_SERVER / WADA_STORE_BASE: web/CMakeLists.txt reads them from the firmware's sources"
#endif

namespace {
std::atomic<int> g_online{-1};   // -1: not set yet (native: from WADA_NET)
// WADA_HTTP_DEBUG=1 (native) logs every request and its outcome.
void dbg(const std::string& url, int code, size_t n) {
  static const bool on = [] { const char* e = getenv("WADA_HTTP_DEBUG"); return e && *e == '1'; }();
  if (on) fprintf(stderr, "[http] %s -> %d (%u bytes)\n", url.c_str(), code, (unsigned)n);
}

// Where a request may go. The firmware's own servers are reached through the page's
// host, same-origin (local path next to the page, proxied by serve.py / nginx):
//   the map tile server (tiles, line-of-sight elevation)
//   the Store (app + language catalogs, app files, .lang files)
// The rest of the firmware server stays unreachable: the update check, OTA images,
// beta reports and the install count (CAP_OTA 0; nothing phones home from a page).
// Any other URL (a Lua app's wada.net request, the Reader) is fetched directly: it
// works when that server allows it (CORS), and fails cleanly otherwise. No open proxy.
struct Route { const char* base; const char* local; };
const Route kRoutes[] = {
  { WADA_TILE_SERVER, "tiles" },
  { WADA_STORE_BASE, "fw/apps" },
};
const char* const kNever[] = { "http://firmware.wadamesh.com", "https://firmware.wadamesh.com",
                               WADA_TILE_SERVER };
enum class Way { Refused, Proxied, Direct };
bool under(const std::string& url, const char* base) {
  const size_t n = strlen(base);
  return url.compare(0, n, base) == 0 && (url.size() == n || url[n] == '/' || url[n] == '?');
}
// For Proxied: `route` is the matching route, `rest` the part after its base.
Way classify(const std::string& url, const Route** route, std::string& rest) {
  for (const Route& r : kRoutes) {
    if (!under(url, r.base)) continue;
    rest = url.substr(strlen(r.base));
    if (rest.find("..") != std::string::npos) return Way::Refused;
    *route = &r;
    return Way::Proxied;
  }
  for (const char* b : kNever) if (under(url, b)) return Way::Refused;
  if (url.compare(0, 7, "http://") == 0 || url.compare(0, 8, "https://") == 0) return Way::Direct;
  return Way::Refused;
}
}  // namespace

bool wadaNetOnline() {
  int v = g_online.load();
  if (v < 0) {
#if defined(__EMSCRIPTEN__)
    v = 1;   // until the page says otherwise
#else
    const char* e = getenv("WADA_NET");
    v = (e && *e == '0') ? 0 : 1;   // host_main.cpp sets WADA_NET=0 for --headless unless given
#endif
    g_online.store(v);
  }
  return v == 1;
}
void wadaNetSetOnline(bool online) { g_online.store(online ? 1 : 0); }

#if defined(__EMSCRIPTEN__)
extern "C" EMSCRIPTEN_KEEPALIVE void wadaWebOnline(int up) { wadaNetSetOnline(up != 0); }

// Redirects: the browser's fetch follows them itself (max_redirects is not used).
int wadaHttpRequest(const char* method, const std::string& url, const std::vector<std::string>& headers,
                    const uint8_t* body, size_t body_len, uint32_t timeout_ms, WadaHttpReply& out,
                    int max_redirects) {
  (void)max_redirects;
  out = WadaHttpReply();
  const Route* route = nullptr;
  std::string rest;
  const Way way = classify(url, &route, rest);
#if defined(WADA_NO_THREADS)
  // One thread: only a task (the net worker fiber) may wait for the network.
  if (way == Way::Refused || !wadaNetOnline() || !wadaCoopInTask()) return HTTPC_ERROR_CONNECTION_REFUSED;
#else
  if (way == Way::Refused || !wadaNetOnline() || emscripten_is_main_browser_thread())
    return HTTPC_ERROR_CONNECTION_REFUSED;
#endif
  // Proxied: same origin, relative to the page's folder (a pthread resolves it against
  // wadamesh.js, which sits next to index.html): /tiles/... locally, /web/tiles/... on
  // the site. Direct: the URL itself (CORS decides; an http:// one from an https page
  // is blocked by the browser).
  const std::string target = way == Way::Proxied ? std::string(route->local) + rest : url;
  emscripten_fetch_attr_t attr;
  emscripten_fetch_attr_init(&attr);
  strncpy(attr.requestMethod, method && *method ? method : "GET", sizeof(attr.requestMethod) - 1);
#if defined(WADA_NO_THREADS)
  // Asynchronous, and the task yields until it lands (a synchronous fetch would block
  // the page's only thread).
  attr.attributes = EMSCRIPTEN_FETCH_LOAD_TO_MEMORY | EMSCRIPTEN_FETCH_REPLACE;
  static volatile int s_done;   // one request at a time: only the net worker fetches
  s_done = 0;
  attr.onsuccess = [](emscripten_fetch_t*) { s_done = 1; };
  attr.onerror = [](emscripten_fetch_t*) { s_done = 1; };
#else
  attr.attributes = EMSCRIPTEN_FETCH_LOAD_TO_MEMORY | EMSCRIPTEN_FETCH_SYNCHRONOUS | EMSCRIPTEN_FETCH_REPLACE;
#endif
  // The device bounds each socket read (2 s); here one call is the whole request through
  // a proxy that may fetch the file first, and this pthread has no watchdog.
  attr.timeoutMSecs = timeout_ms > 15000 ? timeout_ms : 15000;
  // Request headers a page may set (not User-Agent / Host: the proxy sets those).
  std::vector<std::string> kv;
  for (const std::string& h : headers) {
    const size_t c = h.find(':');
    if (c == std::string::npos) continue;
    std::string k = h.substr(0, c), v = h.substr(c + 1);
    while (!v.empty() && v[0] == ' ') v.erase(0, 1);
    if (strcasecmp(k.c_str(), "Content-Type") == 0 || strcasecmp(k.c_str(), "Accept") == 0) { kv.push_back(k); kv.push_back(v); }
  }
  std::vector<const char*> hp;
  for (const std::string& x : kv) hp.push_back(x.c_str());
  hp.push_back(nullptr);
  if (kv.size()) attr.requestHeaders = hp.data();
  if (body && body_len) { attr.requestData = (const char*)body; attr.requestDataSize = body_len; }
  emscripten_fetch_t* f = emscripten_fetch(&attr, target.c_str());
  if (!f) return HTTPC_ERROR_CONNECTION_REFUSED;
#if defined(WADA_NO_THREADS)
  while (!s_done) wadaCoopSleep(5);
#endif
  const int status = f->status;
  if (status > 0) {
    out.status = status;
    if (f->data && f->numBytes) out.body.assign((const uint8_t*)f->data, (const uint8_t*)f->data + f->numBytes);
    out.location = target;
  }
  emscripten_fetch_close(f);
  return status > 0 ? status : HTTPC_ERROR_CONNECTION_LOST;
}

#else  // native: libcurl straight to the server, http:// and https://

namespace {
constexpr size_t kMaxBody = 4u * 1024 * 1024;
struct Sink { std::vector<uint8_t>* body; bool over = false; };
size_t onBody(char* p, size_t sz, size_t n, void* ud) {
  Sink* s = static_cast<Sink*>(ud);
  const size_t len = sz * n;
  if (s->body->size() + len > kMaxBody) { s->over = true; return 0; }   // ends the transfer
  s->body->insert(s->body->end(), (const uint8_t*)p, (const uint8_t*)p + len);
  return len;
}
int curlError(CURLcode rc) {
  switch (rc) {
    case CURLE_OPERATION_TIMEDOUT: return HTTPC_ERROR_READ_TIMEOUT;
    case CURLE_SEND_ERROR: return HTTPC_ERROR_SEND_HEADER_FAILED;
    case CURLE_RECV_ERROR:
    case CURLE_GOT_NOTHING:
    case CURLE_PARTIAL_FILE: return HTTPC_ERROR_CONNECTION_LOST;
    case CURLE_OUT_OF_MEMORY: return HTTPC_ERROR_TOO_LESS_RAM;
    default: return HTTPC_ERROR_CONNECTION_REFUSED;   // DNS, connect, TLS (a bad certificate)
  }
}
}  // namespace

static int nativeRequest(const char* method, const std::string& url, const std::vector<std::string>& headers,
                         const uint8_t* body, size_t body_len, uint32_t timeout_ms, int max_redirects,
                         WadaHttpReply& out);
int wadaHttpRequest(const char* method, const std::string& url, const std::vector<std::string>& headers,
                    const uint8_t* body, size_t body_len, uint32_t timeout_ms, WadaHttpReply& out,
                    int max_redirects) {
  const int code = nativeRequest(method, url, headers, body, body_len, timeout_ms, max_redirects, out);
  dbg(url, code, out.body.size());
  return code;
}
// One hop per curl_easy_perform: each redirect target is classified again, so a redirect
// cannot reach what a direct request may not.
static int nativeRequest(const char* method, const std::string& url, const std::vector<std::string>& headers,
                         const uint8_t* body, size_t body_len, uint32_t timeout_ms, int max_redirects,
                         WadaHttpReply& out) {
  out = WadaHttpReply();
  static std::once_flag s_init;
  std::call_once(s_init, [] { curl_global_init(CURL_GLOBAL_DEFAULT); });
  std::string verb = method && *method ? method : "GET";
  std::string cur = url;
  for (int hop = 0;; ++hop) {
    const Route* route = nullptr;
    std::string rest;
    const Way way = classify(cur, &route, rest);
    if (way == Way::Refused || !wadaNetOnline()) return HTTPC_ERROR_CONNECTION_REFUSED;
    const std::string full = way == Way::Proxied ? std::string(route->base) + rest : cur;
    CURL* c = curl_easy_init();
    if (!c) return HTTPC_ERROR_TOO_LESS_RAM;
    curl_slist* hl = nullptr;
    bool ua = false;
    for (const std::string& h : headers) {
      if (strncasecmp(h.c_str(), "User-Agent:", 11) == 0) ua = true;
      hl = curl_slist_append(hl, h.c_str());
    }
    if (!ua) hl = curl_slist_append(hl, "User-Agent: wadamesh-web (https://github.com/ALLFATHER-BV/wadamesh)");
    hl = curl_slist_append(hl, "Expect:");   // no 100-continue round trip before a body
    out.body.clear();
    Sink sink{&out.body};
    // As the socket path before it: each wait (connect, a read) gets the caller's timeout,
    // at least 8 s; the whole request at most 3 minutes (a Store download).
    const long wait_ms = timeout_ms > 8000 ? (long)timeout_ms : 8000L;
    curl_easy_setopt(c, CURLOPT_URL, full.c_str());
    curl_easy_setopt(c, CURLOPT_HTTPHEADER, hl);
    curl_easy_setopt(c, CURLOPT_NOSIGNAL, 1L);   // called from worker threads
    curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT_MS, wait_ms);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_TIME, (wait_ms + 999) / 1000);
    curl_easy_setopt(c, CURLOPT_TIMEOUT, 180L);
    curl_easy_setopt(c, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(c, CURLOPT_SSL_VERIFYPEER, 1L);   // the system's CA store
    curl_easy_setopt(c, CURLOPT_SSL_VERIFYHOST, 2L);
#if LIBCURL_VERSION_NUM >= 0x075500
    curl_easy_setopt(c, CURLOPT_PROTOCOLS_STR, "http,https");
#else
    curl_easy_setopt(c, CURLOPT_PROTOCOLS, (long)(CURLPROTO_HTTP | CURLPROTO_HTTPS));
#endif
    curl_easy_setopt(c, CURLOPT_WRITEFUNCTION, onBody);
    curl_easy_setopt(c, CURLOPT_WRITEDATA, &sink);
    if (verb == "GET") {
      curl_easy_setopt(c, CURLOPT_HTTPGET, 1L);
    } else if (verb == "HEAD") {
      curl_easy_setopt(c, CURLOPT_NOBODY, 1L);
    } else {
      if (body && body_len) {
        curl_easy_setopt(c, CURLOPT_POSTFIELDS, (const char*)body);
        curl_easy_setopt(c, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_len);
      } else if (verb == "POST") {
        curl_easy_setopt(c, CURLOPT_POSTFIELDS, "");
        curl_easy_setopt(c, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)0);
      }
      if (verb != "POST") curl_easy_setopt(c, CURLOPT_CUSTOMREQUEST, verb.c_str());
    }
    const CURLcode rc = curl_easy_perform(c);
    long status = 0;
    curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &status);
    const char* next = nullptr;
    curl_easy_getinfo(c, CURLINFO_REDIRECT_URL, &next);
    const std::string next_url = next ? next : "";
    curl_easy_cleanup(c);
    curl_slist_free_all(hl);
    // A reply over the limit keeps what fit, as the socket path did.
    if (rc != CURLE_OK && !(rc == CURLE_WRITE_ERROR && sink.over && status > 0)) return curlError(rc);
    if (status <= 0) return HTTPC_ERROR_NO_HTTP_SERVER;
    out.status = (int)status;
    out.location = cur;
    if (status >= 300 && status < 400 && hop < max_redirects && !next_url.empty()) {
      // 303, and a POST answered 301/302, continue as a GET without the body (as browsers do).
      if (status == 303 || ((status == 301 || status == 302) && verb == "POST")) {
        verb = "GET";
        body = nullptr;
        body_len = 0;
      }
      cur = next_url;
      continue;
    }
    return (int)status;
  }
}
#endif
