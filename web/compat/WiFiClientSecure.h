#pragma once
// No TLS on the web board: a secure client never connects. Natively WiFiClient is a real
// socket, and a caller that asked for TLS must not be given plaintext instead.
// HTTPClient takes either client and ignores it (compat/HTTPClient.h).
#include "WiFiClient.h"
class WiFiClientSecure : public WiFiClient {
public:
  int connect(IPAddress, uint16_t) override { return 0; }
  int connect(IPAddress, uint16_t, int32_t) { return 0; }
  int connect(const char*, uint16_t) override { return 0; }
  int connect(const char*, uint16_t, int32_t) { return 0; }
  void setInsecure() {}
  void setCACert(const char*) {}
  void setHandshakeTimeout(unsigned long) {}
};
