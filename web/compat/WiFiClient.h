#pragma once
// WiFiClient for the web board. In a browser (Emscripten) a TCP client that never
// connects: a page has no sockets. Natively (the desktop apps, the Cardputer Zero) a
// real POSIX TCP client with arduino-esp32's behaviour (compat/src/wifi_client_host.cpp):
// the MQTT bridge reaches its broker through it. HTTPClient takes a client and ignores
// it (compat/HTTPClient.h), so the UI's downloads never open one.
#include "Arduino.h"
#include "arduino/Client.h"
#if defined(__EMSCRIPTEN__)
class WiFiClient : public Client {
public:
  WiFiClient() {}
  int connect(IPAddress ip, uint16_t port) override { (void)ip; (void)port; return 0; }
  int connect(IPAddress ip, uint16_t port, int32_t timeout) { (void)ip; (void)port; (void)timeout; return 0; }
  int connect(const char* host, uint16_t port) override { (void)host; (void)port; return 0; }
  int connect(const char* host, uint16_t port, int32_t timeout) { (void)host; (void)port; (void)timeout; return 0; }
  size_t write(uint8_t) override { return 0; }
  size_t write(const uint8_t*, size_t) override { return 0; }
  int available() override { return 0; }
  int read() override { return -1; }
  int read(uint8_t*, size_t) override { return -1; }
  int peek() override { return -1; }
  void flush() override {}
  void stop() override {}
  uint8_t connected() override { return 0; }
  operator bool() override { return false; }
  int fd() const { return -1; }
  int setNoDelay(bool) { return 0; }
  int setTimeout(uint32_t) { return 0; }
  IPAddress remoteIP() const { return IPAddress((uint32_t)0); }
  uint16_t remotePort() const { return 0; }
  using Print::write;
};
#else
#include <memory>
class WiFiClient : public Client {
public:
  WiFiClient() {}
  // A host name or address; tries each address the resolver gives until one answers.
  // 1 connected, 0 not. The timeout (ms) bounds the connect, not the name lookup.
  int connect(IPAddress ip, uint16_t port) override { return connect(ip, port, _conn_timeout_ms); }
  int connect(IPAddress ip, uint16_t port, int32_t timeout_ms);
  int connect(const char* host, uint16_t port) override { return connect(host, port, _conn_timeout_ms); }
  int connect(const char* host, uint16_t port, int32_t timeout_ms);
  // Waits (bounded) for room when the socket's buffer is full; a write that cannot
  // finish closes the link, as a half-sent packet would leave the stream corrupt.
  size_t write(uint8_t b) override { return write(&b, 1); }
  size_t write(const uint8_t* buf, size_t size) override;
  // Reads never block: 0 / -1 when nothing is waiting, as on the device.
  int available() override;
  int read() override;
  int read(uint8_t* buf, size_t size) override;
  int peek() override;
  void flush() override {}   // writes are not buffered here
  void stop() override { _sock.reset(); }
  uint8_t connected() override;
  operator bool() override { return connected(); }
  int fd() const;
  int setNoDelay(bool on);
  int setTimeout(uint32_t seconds);
  IPAddress remoteIP() const;
  uint16_t remotePort() const;
  using Print::write;
private:
  struct Socket;                    // the descriptor; closed when the last copy lets go
  std::shared_ptr<Socket> _sock;
  int32_t _conn_timeout_ms = 3000;  // WIFI_CLIENT_DEF_CONN_TIMEOUT_MS
};
#endif
