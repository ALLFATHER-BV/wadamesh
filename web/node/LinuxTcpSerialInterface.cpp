// Adapted from MeshCoreRPI (https://github.com/engperini/MeshCoreRPI, commit f68e48d,
// host/rpi_native_cli/src/LinuxTcpSerialInterface.cpp) for wadamesh-node: binds a
// configurable address, builds on macOS too. Original license (license.txt):
//
// MIT License
//
// Copyright (c) 2025 Scott Powell / rippleradios.com (there are modifications made by
// Bernhard Marker to run the base Code on native Raspberry PI)
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this
// software and associated documentation files (the "Software"), to deal in the Software
// without restriction, including without limitation the rights to use, copy, modify,
// merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
// permit persons to whom the Software is furnished to do so, subject to the following
// conditions:
//
// The above copyright notice and this permission notice shall be included in all copies
// or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
// INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
// PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
// HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
// CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR
// THE USE OR OTHER DEALINGS IN THE SOFTWARE.
#include "LinuxTcpSerialInterface.h"

#include <arpa/inet.h>
#include <cerrno>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <cstdio>
#include <cstring>

#if defined(MSG_NOSIGNAL)
#define WADA_SEND_FLAGS MSG_NOSIGNAL
#else
#define WADA_SEND_FLAGS 0   // macOS: SO_NOSIGPIPE on each client socket instead
#endif

// A client that stops reading is dropped once this much is queued for it.
static const size_t MAX_CLIENT_BACKLOG = 1u << 20;

LinuxTcpSerialInterface::LinuxTcpSerialInterface(const std::string& host_, int port_) : host(host_), port(port_) {}

LinuxTcpSerialInterface::~LinuxTcpSerialInterface() {
  closeAll();
}

void LinuxTcpSerialInterface::enable() {
  if (enabled) return;
  enabled = true;
  open();
}

void LinuxTcpSerialInterface::disable() {
  enabled = false;
  closeAll();
}

bool LinuxTcpSerialInterface::isEnabled() const {
  return enabled;
}

bool LinuxTcpSerialInterface::isConnected() const {
  return !clients.empty();
}

bool LinuxTcpSerialInterface::isWriteBusy() const {
  return false;
}

size_t LinuxTcpSerialInterface::writeFrame(const uint8_t src[], size_t len) {
  if (!enabled || len == 0 || len > MAX_FRAME_SIZE) return 0;
  if (clients.empty()) return len;
  std::vector<uint8_t> frame;
  frame.resize(3 + len);
  frame[0] = '>';
  frame[1] = static_cast<uint8_t>(len & 0xFF);
  frame[2] = static_cast<uint8_t>((len >> 8) & 0xFF);
  std::memcpy(frame.data() + 3, src, len);
  for (auto& c : clients) {
    c.send_buffer.insert(c.send_buffer.end(), frame.begin(), frame.end());
  }
  sendToClients();
  return len;
}

size_t LinuxTcpSerialInterface::checkRecvFrame(uint8_t dest[]) {
  if (!enabled) return 0;
  acceptClientsIfAny();
  recvFromClients();
  sendToClients();
  if (inbound_frames.empty()) return 0;

  auto frame = inbound_frames.front();
  inbound_frames.pop_front();
  const size_t n = std::min(frame.size(), static_cast<size_t>(MAX_FRAME_SIZE));
  std::memcpy(dest, frame.data(), n);
  return n;
}

bool LinuxTcpSerialInterface::open() {
  if (listen_fd >= 0) return true;
  addrinfo hints{};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  hints.ai_flags = AI_PASSIVE | AI_NUMERICSERV;
  addrinfo* res = nullptr;
  const std::string port_s = std::to_string(port);
  int gai = ::getaddrinfo(host.empty() ? nullptr : host.c_str(), port_s.c_str(), &hints, &res);
  if (gai != 0) {
    std::fprintf(stderr, "wadamesh-node: listen %s:%d: %s\n", host.c_str(), port, gai_strerror(gai));
    return false;
  }
  int err = 0;
  for (addrinfo* ai = res; ai && listen_fd < 0; ai = ai->ai_next) {
    int fd = ::socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
    if (fd < 0) { err = errno; continue; }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    if (::bind(fd, ai->ai_addr, ai->ai_addrlen) != 0 || ::listen(fd, 4) != 0) {
      err = errno;
      ::close(fd);
      continue;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    listen_fd = fd;
  }
  ::freeaddrinfo(res);
  if (listen_fd < 0) {
    std::fprintf(stderr, "wadamesh-node: listen %s:%d: %s\n", host.c_str(), port, std::strerror(err));
    return false;
  }
  return true;
}

void LinuxTcpSerialInterface::closeAll() {
  for (auto& c : clients) {
    if (c.fd >= 0) ::close(c.fd);
  }
  clients.clear();
  owner_fd = -1;
  if (listen_fd >= 0) {
    ::close(listen_fd);
    listen_fd = -1;
  }
}

void LinuxTcpSerialInterface::acceptClientsIfAny() {
  if (listen_fd < 0) return;
  while (true) {
    sockaddr_storage caddr{};
    socklen_t clen = sizeof(caddr);
    int fd = ::accept(listen_fd, reinterpret_cast<sockaddr*>(&caddr), &clen);
    if (fd < 0) return;
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#if defined(SO_NOSIGPIPE)
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    ClientState cs;
    cs.fd = fd;
    clients.push_back(std::move(cs));
    if (owner_fd < 0) owner_fd = fd;
  }
}

void LinuxTcpSerialInterface::dropClient(size_t idx) {
  if (idx >= clients.size()) return;
  if (clients[idx].fd >= 0) {
    ::close(clients[idx].fd);
  }
  const int dropped_fd = clients[idx].fd;
  clients.erase(clients.begin() + static_cast<long>(idx));
  if (dropped_fd == owner_fd) {
    owner_fd = -1;
    chooseOwner();
  }
}

void LinuxTcpSerialInterface::chooseOwner() {
  if (clients.empty()) {
    owner_fd = -1;
    return;
  }
  // Prefer a non-webgui client if available.
  for (const auto& c : clients) {
    if (!c.is_webgui) {
      owner_fd = c.fd;
      return;
    }
  }
  owner_fd = clients.front().fd;
}

bool LinuxTcpSerialInterface::shouldAcceptInboundFrom(const ClientState& client) const {
  if (clients.size() <= 1) return true;
  return client.fd == owner_fd;
}

void LinuxTcpSerialInterface::recvFromClients() {
  uint8_t tmp[1024];
  for (size_t i = 0; i < clients.size(); ) {
    auto& c = clients[i];
    ssize_t n = ::recv(c.fd, tmp, sizeof(tmp), 0);
    if (n == 0) {
      dropClient(i);
      continue;
    }
    if (n < 0) {
      if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
        ++i;
        continue;
      }
      dropClient(i);
      continue;
    }
    c.recv_buffer.insert(c.recv_buffer.end(), tmp, tmp + n);
    parseIncomingFrames(c);
    ++i;
  }
}

void LinuxTcpSerialInterface::sendToClients() {
  for (size_t i = 0; i < clients.size(); ) {
    auto& c = clients[i];
    if (c.send_buffer.empty()) {
      ++i;
      continue;
    }
    ssize_t n = ::send(c.fd, c.send_buffer.data(), c.send_buffer.size(), WADA_SEND_FLAGS);
    if (n == 0) {
      dropClient(i);
      continue;
    }
    if (n < 0) {
      if ((errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) && c.send_buffer.size() <= MAX_CLIENT_BACKLOG) {
        ++i;
        continue;
      }
      dropClient(i);
      continue;
    }
    c.send_buffer.erase(c.send_buffer.begin(), c.send_buffer.begin() + n);
    ++i;
  }
}

void LinuxTcpSerialInterface::maybeUpdateClientIdentity(ClientState& client, const std::vector<uint8_t>& payload) {
  // CMD_APP_START: command byte + 7 reserved bytes + app name starting at offset 8.
  // We detect the WebGUI and avoid letting it steal "owner" from real apps.
  if (payload.empty()) return;

  const uint8_t cmd = payload[0];
  // Ownership transfer heuristic: if current owner is webgui and another client starts talking,
  // prefer the other client.
  auto is_owner_webgui = false;
  for (const auto& c : clients) {
    if (c.fd == owner_fd) {
      is_owner_webgui = c.is_webgui;
      break;
    }
  }
  if (!client.is_webgui && is_owner_webgui && (cmd == 1 || cmd == 22)) { // CMD_APP_START or CMD_DEVICE_QUERY
    owner_fd = client.fd;
  }

  if (cmd != 1) return; // CMD_APP_START
  if (payload.size() < 9) return;
  const size_t name_off = 8;
  if (payload.size() <= name_off) return;
  std::string name;
  for (size_t i = name_off; i < payload.size(); ++i) {
    const char ch = static_cast<char>(payload[i]);
    if (ch == '\0') break;
    name.push_back(ch);
  }
  if (name == "mc-webgui") {
    client.is_webgui = true;
  }
  // If the current owner is webgui and a non-webgui client identifies itself, transfer ownership.
  if (!client.is_webgui && (owner_fd < 0 || is_owner_webgui)) {
    owner_fd = client.fd;
  }
}

void LinuxTcpSerialInterface::parseIncomingFrames(ClientState& client) {
  while (!client.recv_buffer.empty()) {
    // Out of step (not a frame start): skip to the next '<' rather than reading a length from noise.
    if (client.recv_buffer[0] != '<') {
      auto next = std::find(client.recv_buffer.begin() + 1, client.recv_buffer.end(), static_cast<uint8_t>('<'));
      client.recv_buffer.erase(client.recv_buffer.begin(), next);
      continue;
    }
    if (client.recv_buffer.size() < 3) return;
    const uint16_t len = static_cast<uint16_t>(client.recv_buffer[1] | (client.recv_buffer[2] << 8));
    if (len == 0 || len > MAX_FRAME_SIZE) {
      client.recv_buffer.erase(client.recv_buffer.begin());
      continue;
    }
    if (client.recv_buffer.size() < static_cast<size_t>(3 + len)) return;

    std::vector<uint8_t> payload(len);
    std::memcpy(payload.data(), client.recv_buffer.data() + 3, len);
    maybeUpdateClientIdentity(client, payload);
    if (shouldAcceptInboundFrom(client)) {
      inbound_frames.push_back(std::move(payload));
    }
    client.recv_buffer.erase(client.recv_buffer.begin(), client.recv_buffer.begin() + 3 + len);
  }
}
