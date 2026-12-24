// SPDX-License-Identifier: GPL-3.0-or-later
//
// Internet radio (#823): the parts of an Icecast / Shoutcast MP3 stream that are
// plain text and bytes, kept free of Arduino so the host test can run them.
//
//   * parseUrl:        http://host[:port]/path (https:// is refused: no TLS here)
//   * statusCode:      "HTTP/1.x 200 OK" and Shoutcast v1's "ICY 200 OK"
//   * headerValue:     one "Name: value" line, the name matched case-blind
//   * classify:        what the Content-Type says the body is
//   * playlistUrl:     the first stream in a .pls or .m3u (HLS is refused)
//   * Demux:           strips the in-band metadata blocks (Icy-MetaData: 1) from
//                      the audio and keeps the latest StreamTitle
//
// The firmware side (the connection, the decoder, the speaker) is
// luaAudioRunStream in UITask.cpp.
#pragma once

#include <stddef.h>
#include <stdint.h>
#include <string.h>

namespace IcyStream {

static inline char lower(char c) { return (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : c; }

static inline bool startsWithNoCase(const char* s, const char* prefix) {
  for (; *prefix; ++s, ++prefix)
    if (!*s || lower(*s) != lower(*prefix)) return false;
  return true;
}

struct Url {
  char host[128];
  uint16_t port;
  char path[224];
};

enum class UrlResult : uint8_t { Ok, Bad, Https };

// http://host[:port][/path[?query]]. No user:password@ part, no IPv6 literal.
static inline UrlResult parseUrl(const char* url, Url* out) {
  if (!url || !out) return UrlResult::Bad;
  if (startsWithNoCase(url, "https://")) return UrlResult::Https;
  if (!startsWithNoCase(url, "http://")) return UrlResult::Bad;
  const char* p = url + 7;
  const char* host_end = p;
  while (*host_end && *host_end != ':' && *host_end != '/' && *host_end != '?') {
    if (*host_end == '@' || *host_end == '[' || *host_end == ' ') return UrlResult::Bad;
    ++host_end;
  }
  const size_t host_len = (size_t)(host_end - p);
  if (!host_len || host_len >= sizeof out->host) return UrlResult::Bad;
  memcpy(out->host, p, host_len);
  out->host[host_len] = '\0';
  out->port = 80;
  p = host_end;
  if (*p == ':') {
    ++p;
    uint32_t port = 0;
    int digits = 0;
    while (*p >= '0' && *p <= '9') {
      port = port * 10 + (uint32_t)(*p - '0');
      if (++digits > 5 || port > 65535) return UrlResult::Bad;
      ++p;
    }
    if (!digits || !port) return UrlResult::Bad;
    out->port = (uint16_t)port;
  }
  if (*p && *p != '/' && *p != '?') return UrlResult::Bad;
  const size_t path_len = strlen(p);
  if (path_len + 2 > sizeof out->path) return UrlResult::Bad;
  size_t o = 0;
  if (*p != '/') out->path[o++] = '/';
  for (size_t i = 0; i < path_len; ++i) {
    const unsigned char c = (unsigned char)p[i];
    if (c <= ' ' || c == 0x7F) return UrlResult::Bad;   // a space or CR/LF would split the request line
    out->path[o++] = (char)c;
  }
  out->path[o] = '\0';
  return UrlResult::Ok;
}

// The status code of "HTTP/1.0 200 OK", "HTTP/1.1 302 Found" or "ICY 200 OK"; -1 otherwise.
static inline int statusCode(const char* line) {
  if (!line) return -1;
  const char* p;
  if (startsWithNoCase(line, "HTTP/")) {
    p = line + 5;
    while (*p && *p != ' ') ++p;
  } else if (startsWithNoCase(line, "ICY")) {
    p = line + 3;
  } else {
    return -1;
  }
  while (*p == ' ') ++p;
  if (!(p[0] >= '0' && p[0] <= '9' && p[1] >= '0' && p[1] <= '9' && p[2] >= '0' && p[2] <= '9'))
    return -1;
  if (p[3] && p[3] != ' ' && p[3] != '\r') return -1;
  return (p[0] - '0') * 100 + (p[1] - '0') * 10 + (p[2] - '0');
}

// The value of a "Name: value" header line when its name is `name`, leading
// spaces skipped; nullptr for any other header.
static inline const char* headerValue(const char* line, const char* name) {
  if (!line || !name) return nullptr;
  const size_t n = strlen(name);
  for (size_t i = 0; i < n; ++i)
    if (!line[i] || lower(line[i]) != lower(name[i])) return nullptr;
  if (line[n] != ':') return nullptr;
  const char* v = line + n + 1;
  while (*v == ' ' || *v == '\t') ++v;
  return v;
}

enum class Kind : uint8_t { Mp3, Playlist, Hls, Aac, Unknown };

// What a Content-Type says the body is. Parameters (";charset=...") are ignored.
static inline Kind classify(const char* content_type) {
  if (!content_type || !content_type[0]) return Kind::Unknown;
  char t[48];
  size_t n = 0;
  while (content_type[n] && content_type[n] != ';' && content_type[n] != ' ' && n + 1 < sizeof t) {
    t[n] = lower(content_type[n]);
    ++n;
  }
  t[n] = '\0';
  if (!strcmp(t, "audio/mpeg") || !strcmp(t, "audio/mp3") || !strcmp(t, "audio/mpeg3") ||
      !strcmp(t, "audio/x-mpeg") || !strcmp(t, "audio/x-mp3") || !strcmp(t, "audio/mpg"))
    return Kind::Mp3;
  if (!strcmp(t, "application/vnd.apple.mpegurl") || !strcmp(t, "application/x-mpegurl"))
    return Kind::Hls;
  if (!strcmp(t, "audio/x-scpls") || !strcmp(t, "audio/scpls") || !strcmp(t, "application/pls+xml") ||
      !strcmp(t, "audio/x-mpegurl") || !strcmp(t, "audio/mpegurl"))
    return Kind::Playlist;
  if (!strcmp(t, "audio/aac") || !strcmp(t, "audio/aacp") || !strcmp(t, "audio/x-aac") ||
      !strcmp(t, "audio/mp4") || !strcmp(t, "audio/ogg") || !strcmp(t, "application/ogg") ||
      !strcmp(t, "audio/flac") || !strcmp(t, "audio/opus") || !strcmp(t, "audio/webm"))
    return Kind::Aac;   // any codec minimp3 cannot decode
  return Kind::Unknown;
}

// A URL that names a playlist file (.pls, .m3u, .m3u8), for servers that send
// one as text/plain or application/octet-stream.
static inline bool looksLikePlaylist(const char* path) {
  if (!path) return false;
  size_t n = 0;
  while (path[n] && path[n] != '?' && path[n] != '#') ++n;
  auto ends = [&](const char* ext) {
    const size_t e = strlen(ext);
    if (n < e) return false;
    for (size_t i = 0; i < e; ++i)
      if (lower(path[n - e + i]) != ext[i]) return false;
    return true;
  };
  return ends(".pls") || ends(".m3u") || ends(".m3u8");
}

enum class PlaylistResult : uint8_t { Ok, Empty, Hls };

// The first http(s):// stream in a .pls ("File1=http://...") or .m3u (one URL a
// line, # comments) body. An HLS media playlist (#EXT-X- tags) is reported as
// such: its URLs are seconds-long segments, not a stream.
static inline PlaylistResult playlistUrl(const char* body, size_t len, char* out, size_t cap) {
  if (!body || !out || cap < 2) return PlaylistResult::Empty;
  out[0] = '\0';
  bool found = false;
  size_t i = 0;
  while (i < len) {
    size_t s = i;
    while (i < len && body[i] != '\n' && body[i] != '\r') ++i;
    size_t e = i;
    while (i < len && (body[i] == '\n' || body[i] == '\r')) ++i;
    while (s < e && (body[s] == ' ' || body[s] == '\t')) ++s;
    while (e > s && (body[e - 1] == ' ' || body[e - 1] == '\t')) --e;
    if (e - s >= 6 && !memcmp(body + s, "#EXT-X", 6)) return PlaylistResult::Hls;
    if (s == e || body[s] == '#' || body[s] == ';' || found) continue;
    // .pls: FileN=<url>
    if (e - s > 4 && lower(body[s]) == 'f' && lower(body[s + 1]) == 'i' &&
        lower(body[s + 2]) == 'l' && lower(body[s + 3]) == 'e') {
      size_t k = s + 4;
      while (k < e && body[k] >= '0' && body[k] <= '9') ++k;
      if (k < e && body[k] == '=') s = k + 1;
    }
    const size_t n = e - s;
    char head[9];
    const size_t hn = n < 8 ? n : 8;
    memcpy(head, body + s, hn);
    head[hn] = '\0';
    if ((startsWithNoCase(head, "http://") || startsWithNoCase(head, "https://")) && n < cap) {
      memcpy(out, body + s, n);
      out[n] = '\0';
      found = true;   // keep reading: an #EXT-X tag further down still makes it HLS
    }
  }
  return found ? PlaylistResult::Ok : PlaylistResult::Empty;
}

// StreamTitle='Artist - Song'; out of one metadata block. The title may itself
// hold an apostrophe, so it ends at "';", not at the next quote.
static inline bool streamTitle(const char* meta, size_t len, char* out, size_t cap) {
  static const char kKey[] = "StreamTitle='";
  const size_t kn = sizeof kKey - 1;
  if (!meta || !out || !cap) return false;
  for (size_t i = 0; i + kn <= len; ++i) {
    if (memcmp(meta + i, kKey, kn)) continue;
    const size_t s = i + kn;
    size_t e = s;
    while (e < len && meta[e] && !(meta[e] == '\'' && (e + 1 >= len || meta[e + 1] == ';' || meta[e + 1] == '\0')))
      ++e;
    size_t n = e - s;
    if (n >= cap) {
      n = cap - 1;
      while (n && ((unsigned char)meta[s + n] & 0xC0) == 0x80) --n;   // don't cut a UTF-8 character
    }
    memcpy(out, meta + s, n);
    out[n] = '\0';
    return true;
  }
  return false;
}

// Separates the audio from the metadata a server interleaves when asked
// (Icy-MetaData: 1): `metaint` audio bytes, one length byte L, then L*16 bytes
// of text, repeating. metaint 0 = the server sent none, everything is audio.
class Demux {
 public:
  void reset(uint32_t metaint) {
    metaint_ = metaint;
    audio_left_ = metaint;
    meta_left_ = -1;
    meta_len_ = 0;
    title_[0] = '\0';
    changed_ = false;
  }

  // Copies the audio bytes of `in` to `audio` (room for n bytes is always
  // enough) and returns how many there were.
  size_t feed(const uint8_t* in, size_t n, uint8_t* audio) {
    if (!metaint_) {
      memcpy(audio, in, n);
      return n;
    }
    size_t out = 0;
    size_t i = 0;
    while (i < n) {
      if (audio_left_) {
        size_t k = n - i;
        if (k > audio_left_) k = audio_left_;
        memcpy(audio + out, in + i, k);
        out += k;
        i += k;
        audio_left_ -= (uint32_t)k;
      } else if (meta_left_ < 0) {
        meta_left_ = (int)in[i++] * 16;
        meta_len_ = 0;
        if (!meta_left_) { meta_left_ = -1; audio_left_ = metaint_; }
      } else {
        size_t k = n - i;
        if (k > (size_t)meta_left_) k = (size_t)meta_left_;
        memcpy(meta_ + meta_len_, in + i, k);
        meta_len_ += k;
        i += k;
        meta_left_ -= (int)k;
        if (!meta_left_) {
          char t[sizeof title_];
          if (streamTitle(meta_, meta_len_, t, sizeof t) && strcmp(t, title_)) {
            memcpy(title_, t, sizeof title_);
            changed_ = true;
          }
          meta_left_ = -1;
          audio_left_ = metaint_;
        }
      }
    }
    return out;
  }

  const char* title() const { return title_; }
  // True once after each new title.
  bool takeChanged() { const bool c = changed_; changed_ = false; return c; }

 private:
  uint32_t metaint_ = 0;
  uint32_t audio_left_ = 0;
  int meta_left_ = -1;          // -1: the next byte is a length
  size_t meta_len_ = 0;
  char meta_[255 * 16];
  char title_[96] = "";
  bool changed_ = false;
};

}  // namespace IcyStream
