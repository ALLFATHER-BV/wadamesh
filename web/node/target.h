// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// <target.h> for wadamesh-node: the globals a variants/*/target.h declares, for a Linux or
// macOS host. The radio is chosen at run time (NodeRadio.h): the simulated ether, or an
// SX1262 on spidev (Linux).
#include <Mesh.h>
#include <helpers/SensorManager.h>
#include "../../src/helpers/ClockFloorRTC.h"
#include "NodeRadio.h"

class NodeBoard : public mesh::MainBoard {
public:
  uint16_t getBattMilliVolts() override { return 0; }
  const char* getManufacturerName() const override { return "wadamesh-node"; }
  void reboot() override;
  void powerOff() override;
  uint8_t getStartupReason() const override { return BD_STARTUP_NORMAL; }
};

// The host's wall clock. A set from a companion app or the CLI shifts it for this
// process only (the OS owns the real clock), so the time never restarts from a seed.
class NodeRTCClock : public mesh::RTCClock {
  int64_t _offset = 0;
public:
  uint32_t getCurrentTime() override;
  void setCurrentTime(uint32_t t) override;
};

extern NodeBoard board;
extern NodeRadio radio_driver;
extern ClockFloorRTC rtc_clock;
extern SensorManager sensors;

mesh::LocalIdentity radio_new_identity();

// The OS CSPRNG (getentropy / arc4random): identities and the mesh's randomness.
class NodeRNG : public mesh::RNG {
public:
  void random(uint8_t* dest, size_t sz) override;
};
