// SPDX-License-Identifier: GPL-3.0-or-later
//
// g++ -std=c++17 -I src test/test_icy_stream.cpp -o /tmp/test_icy_stream && /tmp/test_icy_stream

#include <assert.h>
#include <stdio.h>
#include <string.h>

#include <string>
#include <vector>

#include "ui-touch/IcyStream.h"

using namespace IcyStream;

static void testUrl() {
  Url u;
  assert(parseUrl("http://ice1.somafm.com/groovesalad-128-mp3", &u) == UrlResult::Ok);
  assert(!strcmp(u.host, "ice1.somafm.com") && u.port == 80 && !strcmp(u.path, "/groovesalad-128-mp3"));

  assert(parseUrl("HTTP://10.0.0.5:8000", &u) == UrlResult::Ok);
  assert(!strcmp(u.host, "10.0.0.5") && u.port == 8000 && !strcmp(u.path, "/"));

  assert(parseUrl("http://host?x=1", &u) == UrlResult::Ok);
  assert(!strcmp(u.path, "/?x=1"));

  assert(parseUrl("https://secure.example/stream", &u) == UrlResult::Https);
  assert(parseUrl("ftp://x/y", &u) == UrlResult::Bad);
  assert(parseUrl("http://", &u) == UrlResult::Bad);
  assert(parseUrl("http://host:/x", &u) == UrlResult::Bad);
  assert(parseUrl("http://host:70000/x", &u) == UrlResult::Bad);
  assert(parseUrl("http://user@host/x", &u) == UrlResult::Bad);
  assert(parseUrl("http://host/a b", &u) == UrlResult::Bad);              // would split the request line
  assert(parseUrl("http://host/a\r\nX-Evil: 1", &u) == UrlResult::Bad);   // header injection
}

static void testStatusAndHeaders() {
  assert(statusCode("HTTP/1.0 200 OK") == 200);
  assert(statusCode("HTTP/1.1 302 Found") == 302);
  assert(statusCode("ICY 200 OK") == 200);   // Shoutcast v1
  assert(statusCode("icy 404 Not Found") == 404);
  assert(statusCode("HTTP/1.1 200") == 200);
  assert(statusCode("SIP/2.0 200 OK") == -1);
  assert(statusCode("HTTP/1.1 20") == -1);
  assert(statusCode("HTTP/1.1 2000") == -1);

  assert(!strcmp(headerValue("icy-metaint: 16000", "Icy-MetaInt"), "16000"));
  assert(!strcmp(headerValue("Content-Type:audio/mpeg", "content-type"), "audio/mpeg"));
  assert(!strcmp(headerValue("Location:  http://x/y", "Location"), "http://x/y"));
  assert(headerValue("Content-Typo: x", "Content-Type") == nullptr);
  assert(headerValue("Content-Type-X: x", "Content-Type") == nullptr);
}

static void testClassify() {
  assert(classify("audio/mpeg") == Kind::Mp3);
  assert(classify("Audio/MPEG; charset=binary") == Kind::Mp3);
  assert(classify("audio/x-scpls") == Kind::Playlist);
  assert(classify("audio/x-mpegurl") == Kind::Playlist);
  assert(classify("application/vnd.apple.mpegurl") == Kind::Hls);
  assert(classify("audio/aacp") == Kind::Aac);
  assert(classify("application/ogg") == Kind::Aac);
  assert(classify("text/html") == Kind::Unknown);
  assert(classify("") == Kind::Unknown);
  assert(classify(nullptr) == Kind::Unknown);

  assert(looksLikePlaylist("/radio.pls"));
  assert(looksLikePlaylist("/listen.M3U?sid=1"));
  assert(looksLikePlaylist("/live.m3u8"));
  assert(!looksLikePlaylist("/stream.mp3"));
  assert(!looksLikePlaylist("/"));
}

static void testPlaylist() {
  char out[128];
  const char* pls =
      "[playlist]\r\nNumberOfEntries=2\r\nFile1=http://a.example:8000/live\r\n"
      "Title1=A\r\nFile2=http://b.example/live\r\nVersion=2\r\n";
  assert(playlistUrl(pls, strlen(pls), out, sizeof out) == PlaylistResult::Ok);
  assert(!strcmp(out, "http://a.example:8000/live"));

  const char* m3u = "#EXTM3U\n#EXTINF:-1,Station\n  http://c.example/stream  \nhttp://d.example/\n";
  assert(playlistUrl(m3u, strlen(m3u), out, sizeof out) == PlaylistResult::Ok);
  assert(!strcmp(out, "http://c.example/stream"));

  const char* https_only = "https://e.example/stream\n";
  assert(playlistUrl(https_only, strlen(https_only), out, sizeof out) == PlaylistResult::Ok);
  assert(!strcmp(out, "https://e.example/stream"));   // the caller reports https as unsupported

  const char* hls = "#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:10,\nhttp://f.example/seg1.ts\n";
  assert(playlistUrl(hls, strlen(hls), out, sizeof out) == PlaylistResult::Hls);
  const char* hls_late = "#EXTM3U\nhttp://f.example/seg1.ts\n#EXT-X-ENDLIST\n";
  assert(playlistUrl(hls_late, strlen(hls_late), out, sizeof out) == PlaylistResult::Hls);

  const char* empty = "[playlist]\nNumberOfEntries=0\n";
  assert(playlistUrl(empty, strlen(empty), out, sizeof out) == PlaylistResult::Empty);

  // Too long for the buffer: skipped, not truncated into a different URL.
  char tiny[12];
  assert(playlistUrl(m3u, strlen(m3u), tiny, sizeof tiny) == PlaylistResult::Empty);
}

static void testTitle() {
  char t[32];
  const char* m = "StreamTitle='Artist - Song';StreamUrl='';";
  assert(streamTitle(m, strlen(m), t, sizeof t) && !strcmp(t, "Artist - Song"));
  const char* q = "StreamTitle='Guns N' Roses - Don't Cry';";
  assert(streamTitle(q, strlen(q), t, sizeof t) && !strcmp(t, "Guns N' Roses - Don't Cry"));
  const char* last = "StreamTitle='End'";
  assert(streamTitle(last, strlen(last), t, sizeof t) && !strcmp(t, "End"));
  const char* none = "StreamUrl='x';";
  assert(!streamTitle(none, strlen(none), t, sizeof t));

  // Truncation never splits a UTF-8 character.
  char small[6];
  const char* utf = "StreamTitle='abcd\xc3\xa9xyz';";   // "abcdé..."
  assert(streamTitle(utf, strlen(utf), small, sizeof small) && !strcmp(small, "abcd"));
}

// Builds a stream of `metaint`-byte audio runs with a metadata block after each.
static std::vector<uint8_t> icyStream(uint32_t metaint, const std::vector<std::string>& metas,
                                      std::string* audio_out) {
  std::vector<uint8_t> s;
  uint8_t next = 0;
  for (const std::string& meta : metas) {
    for (uint32_t i = 0; i < metaint; ++i) {
      s.push_back(next);
      audio_out->push_back((char)next);
      ++next;
    }
    const size_t blocks = (meta.size() + 15) / 16;
    s.push_back((uint8_t)blocks);
    std::string padded = meta;
    padded.resize(blocks * 16, '\0');
    s.insert(s.end(), padded.begin(), padded.end());
  }
  return s;
}

static void testDemux() {
  static Demux d;   // ~4 KB of metadata buffer: keep it off the stack
  std::string want;
  const std::vector<uint8_t> s =
      icyStream(37, {"StreamTitle='One';", "", "StreamTitle='One';", "StreamTitle='Two';"}, &want);

  // Every chunking must give the same audio and titles: blocks cross reads.
  for (size_t chunk : {(size_t)1, (size_t)3, (size_t)16, (size_t)37, (size_t)38, (size_t)55}) {
    d.reset(37);
    std::string got;
    std::vector<std::string> titles;
    uint8_t buf[1024];
    for (size_t i = 0; i < s.size(); i += chunk) {
      const size_t n = (s.size() - i < chunk) ? s.size() - i : chunk;
      const size_t a = d.feed(s.data() + i, n, buf);
      got.append((const char*)buf, a);
      if (d.takeChanged()) titles.push_back(d.title());
    }
    assert(got == want);
    assert(titles.size() == 2 && titles[0] == "One" && titles[1] == "Two");   // a repeat is not a change
    assert(!d.takeChanged());
  }

  // metaint 0: the server sent no metadata, everything is audio.
  d.reset(0);
  const uint8_t raw[5] = {1, 2, 3, 4, 5};
  uint8_t out[5];
  assert(d.feed(raw, 5, out) == 5 && !memcmp(raw, out, 5));
  assert(d.title()[0] == '\0' && !d.takeChanged());
}

int main() {
  testUrl();
  testStatusAndHeaders();
  testClassify();
  testPlaylist();
  testTitle();
  testDemux();
  puts("test_icy_stream: ok");
  return 0;
}
