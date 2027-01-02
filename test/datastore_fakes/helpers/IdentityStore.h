// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <Arduino.h>
#define FILESYSTEM fs::FS
#define PUB_KEY_SIZE 32
#define MESH_DEBUG_PRINTLN(...) {}
namespace mesh {
struct RTCClock { uint32_t getCurrentTime() { return 0; } };
struct Utils { static void toHex(char* d, const uint8_t* s, size_t n) { while (n--) d += sprintf(d, "%02X", *s++); } };
struct Identity {
  uint8_t pub_key[PUB_KEY_SIZE];
  Identity() {}
  Identity(const uint8_t* p) { memcpy(pub_key, p, PUB_KEY_SIZE); }
};
struct LocalIdentity : Identity {
  size_t writeTo(uint8_t*, size_t) { return 0; }
  void readFrom(const uint8_t*, size_t) {}
};
}
struct IdentityStore {
  IdentityStore(fs::FS&, const char*) {}
  void use(fs::FS&, const char*) {}
  bool load(const char*, mesh::LocalIdentity&) { return false; }
  bool save(const char*, const mesh::LocalIdentity&) { return true; }
};
