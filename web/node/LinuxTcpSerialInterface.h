// Adapted from MeshCoreRPI (https://github.com/engperini/MeshCoreRPI, commit f68e48d,
// host/rpi_native_cli/src/LinuxTcpSerialInterface.h) for wadamesh-node: binds a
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
#pragma once

#include <helpers/BaseSerialInterface.h>

#include <cstddef>
#include <cstdint>
#include <deque>
#include <string>
#include <vector>

// The companion protocol over TCP, framed as the device's TCP / USB transports frame it:
// to the node '<' + u16 LE length + payload, from the node '>' + u16 LE length + payload.
// Every client gets every frame; with several connected, only the owner's commands are
// taken (the first non "mc-webgui" client).
class LinuxTcpSerialInterface : public BaseSerialInterface {
public:
  LinuxTcpSerialInterface(const std::string& host, int port);
  ~LinuxTcpSerialInterface();

  // Binds and listens; false (with the reason on stderr) if the address can't be had.
  bool open();

  void enable() override;
  void disable() override;
  bool isEnabled() const override;

  bool isConnected() const override;
  bool isWriteBusy() const override;
  size_t writeFrame(const uint8_t src[], size_t len) override;
  size_t checkRecvFrame(uint8_t dest[]) override;

private:
  struct ClientState {
    int fd = -1;
    bool is_webgui = false;
    std::vector<uint8_t> recv_buffer;
    std::vector<uint8_t> send_buffer;
  };

  std::string host;
  int port;
  int listen_fd = -1;
  std::deque<ClientState> clients;
  int owner_fd = -1;
  bool enabled = false;

  std::deque<std::vector<uint8_t>> inbound_frames;

  void closeAll();
  void acceptClientsIfAny();
  void dropClient(size_t idx);
  void chooseOwner();
  void recvFromClients();
  void sendToClients();
  void parseIncomingFrames(ClientState& client);
  bool shouldAcceptInboundFrom(const ClientState& client) const;
  void maybeUpdateClientIdentity(ClientState& client, const std::vector<uint8_t>& payload);
};
