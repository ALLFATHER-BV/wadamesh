// SPDX-License-Identifier: GPL-3.0-or-later
// WiFiClient on a POSIX socket (native builds; the browser's stays the stub in
// compat/WiFiClient.h). arduino-esp32's semantics: connect() 1/0, reads that never block,
// writes that wait a bounded time for room. Every call is on whichever thread owns the
// client (the MQTT bridge hands it between its connect task and the loop).
#if !defined(__EMSCRIPTEN__)
#include "WiFiClient.h"
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>
#include <chrono>
#include <cstdio>

namespace {
constexpr int kWriteBudgetMs = 1000;   // the most one write() waits for the peer to take bytes

int64_t nowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch()).count();
}

// poll() for `events`, retrying an interrupted wait against the same deadline.
bool waitFor(int fd, short events, int64_t deadline) {
  for (;;) {
    const int64_t left = deadline - nowMs();
    if (left <= 0) return false;
    pollfd p = {fd, events, 0};
    const int r = ::poll(&p, 1, (int)left);
    if (r > 0) return (p.revents & (events | POLLERR | POLLHUP)) != 0;
    if (r == 0 || errno != EINTR) return false;
  }
}

// One address: a non-blocking connect bounded by the deadline. The descriptor, or -1.
int connectOne(const sockaddr* sa, socklen_t len, int64_t deadline) {
#if defined(SOCK_CLOEXEC)
  const int fd = ::socket(sa->sa_family, SOCK_STREAM | SOCK_CLOEXEC, 0);
#else
  const int fd = ::socket(sa->sa_family, SOCK_STREAM, 0);
#endif
  if (fd < 0) return -1;
  // Not inherited by a program the app starts: the link must close when the app does
  // (the broker's last will is how a subscriber learns the node went away).
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
#if defined(SO_NOSIGPIPE)
  const int one = 1;   // macOS: a write to a closed link fails instead of raising SIGPIPE
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
  if (::connect(fd, sa, len) == 0) return fd;
  int err = errno;
  if (err == EINPROGRESS && waitFor(fd, POLLOUT, deadline)) {
    socklen_t el = sizeof err;
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && err == 0) return fd;
  }
  ::close(fd);
  return -1;
}

bool wouldBlock(int e) { return e == EAGAIN || e == EWOULDBLOCK || e == EINTR; }
}  // namespace

struct WiFiClient::Socket {
  int fd;
  explicit Socket(int f) : fd(f) {}
  ~Socket() { ::close(fd); }
  Socket(const Socket&) = delete;
  Socket& operator=(const Socket&) = delete;
};

int WiFiClient::fd() const { return _sock ? _sock->fd : -1; }

int WiFiClient::connect(IPAddress ip, uint16_t port, int32_t timeout_ms) {
  stop();
  _conn_timeout_ms = timeout_ms;
  sockaddr_in sa = {};
  sa.sin_family = AF_INET;
  sa.sin_port = htons(port);
  sa.sin_addr.s_addr = (uint32_t)ip;   // IPAddress keeps the address in network order
  const int fd = connectOne((const sockaddr*)&sa, sizeof sa, nowMs() + timeout_ms);
  if (fd < 0) return 0;
  _sock = std::make_shared<Socket>(fd);
  return 1;
}

int WiFiClient::connect(const char* host, uint16_t port, int32_t timeout_ms) {
  stop();
  _conn_timeout_ms = timeout_ms;
  if (!host || !*host) return 0;
  addrinfo hints = {};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  char service[8];
  snprintf(service, sizeof service, "%u", (unsigned)port);
  addrinfo* found = nullptr;
  if (getaddrinfo(host, service, &hints, &found) != 0 || !found) return 0;
  const int64_t deadline = nowMs() + timeout_ms;
  int fd = -1;
  for (const addrinfo* a = found; a && fd < 0; a = a->ai_next) fd = connectOne(a->ai_addr, a->ai_addrlen, deadline);
  freeaddrinfo(found);
  if (fd < 0) return 0;
  _sock = std::make_shared<Socket>(fd);
  return 1;
}

size_t WiFiClient::write(const uint8_t* buf, size_t size) {
  const int fd = this->fd();
  if (fd < 0 || !buf || !size) return 0;
#if defined(MSG_NOSIGNAL)
  const int flags = MSG_NOSIGNAL;   // Linux: a write to a closed link fails instead of raising SIGPIPE
#else
  const int flags = 0;
#endif
  const int64_t deadline = nowMs() + kWriteBudgetMs;
  size_t sent = 0;
  while (sent < size) {
    const ssize_t n = ::send(fd, buf + sent, size - sent, flags);
    if (n > 0) { sent += (size_t)n; continue; }
    if (n < 0 && wouldBlock(errno) && waitFor(fd, POLLOUT, deadline)) continue;
    stop();   // a hard error, or no room in time: part of a packet may be out already
    break;
  }
  return sent;
}

int WiFiClient::available() {
  const int fd = this->fd();
  if (fd < 0) return 0;
  int n = 0;
  return ioctl(fd, FIONREAD, &n) == 0 && n > 0 ? n : 0;
}

int WiFiClient::read(uint8_t* buf, size_t size) {
  const int fd = this->fd();
  if (fd < 0 || !buf) return -1;
  if (!size) return 0;
  const ssize_t n = ::recv(fd, buf, size, MSG_DONTWAIT);
  if (n >= 0) return (int)n;              // 0: nothing waiting, or the peer closed
  return wouldBlock(errno) ? 0 : -1;
}

int WiFiClient::read() {
  uint8_t b = 0;
  return read(&b, 1) == 1 ? b : -1;
}

int WiFiClient::peek() {
  const int fd = this->fd();
  if (fd < 0) return -1;
  uint8_t b = 0;
  return ::recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT) == 1 ? b : -1;
}

// Up while the peer has not closed or reset it (data still waiting to be read counts as up).
uint8_t WiFiClient::connected() {
  const int fd = this->fd();
  if (fd < 0) return 0;
  uint8_t b = 0;
  const ssize_t n = ::recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT);
  if (n > 0) return 1;
  if (n == 0) return 0;
  return wouldBlock(errno) ? 1 : 0;
}

int WiFiClient::setNoDelay(bool on) {
  const int fd = this->fd();
  if (fd < 0) return 0;
  const int v = on ? 1 : 0;
  return setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &v, sizeof v);
}

int WiFiClient::setTimeout(uint32_t seconds) {
  Client::setTimeout(seconds * 1000);   // Stream's read timeout, as arduino-esp32 sets it
  _conn_timeout_ms = (int32_t)(seconds * 1000);
  return 0;
}

IPAddress WiFiClient::remoteIP() const {
  sockaddr_storage ss = {};
  socklen_t len = sizeof ss;
  const int fd = this->fd();
  if (fd < 0 || getpeername(fd, (sockaddr*)&ss, &len) != 0 || ss.ss_family != AF_INET) return IPAddress((uint32_t)0);
  return IPAddress((uint32_t)((const sockaddr_in*)&ss)->sin_addr.s_addr);
}

uint16_t WiFiClient::remotePort() const {
  sockaddr_storage ss = {};
  socklen_t len = sizeof ss;
  const int fd = this->fd();
  if (fd < 0 || getpeername(fd, (sockaddr*)&ss, &len) != 0) return 0;
  if (ss.ss_family == AF_INET) return ntohs(((const sockaddr_in*)&ss)->sin_port);
  if (ss.ss_family == AF_INET6) return ntohs(((const sockaddr_in6*)&ss)->sin6_port);
  return 0;
}
#endif  // !__EMSCRIPTEN__
