// SPDX-License-Identifier: GPL-3.0-or-later
//
// meshpager_x2 location provider: the wadamesh NMEA provider for the GNSS receiver
// on UART1 (the ESP32 transmits on 43, receives on 44; 115200), with its power
// behind the expander (main rail 16, backup rail 15, reset 23, SLEEP_INT 9,
// RTC_INT 8). Same shape as the Pager's PagerGps: the base provider gets -1 for
// enable and reset, and this class switches the rail.
//  - powerDown() drops SLEEP_INT and then the main rail (MeshPagerX2Board), releases
//    the UART and parks its lines LOW so the ESP32 does not feed the unpowered
//    module. The backup rail stays up for a hot start.
//  - begin()/loop() run the vendor power-up sequence again when it is down.
#pragma once

#include "../../src/helpers/WadaNmeaLocationProvider.h"
#include "MeshPagerX2Board.h"

extern MeshPagerX2Board board;

class MeshPagerX2Gps : public WadaNmeaLocationProvider {
  HardwareSerial& _uart;
  int _rx, _tx;
  uint32_t _default_baud;

public:
  // serial_rx is the pin the ESP32 receives on (the module's TX).
  MeshPagerX2Gps(HardwareSerial& ser, mesh::RTCClock* clock, int serial_rx, int serial_tx,
             uint32_t default_baud)
      : WadaNmeaLocationProvider(ser, clock, -1 /*reset*/, -1 /*enable*/,
                                 serial_rx, serial_tx, default_baud),
        _uart(ser), _rx(serial_rx), _tx(serial_tx), _default_baud(default_baud) {}

  void begin() override {
    if (!board.gpsPowerIsOn()) railUp();
    WadaNmeaLocationProvider::begin();
  }

  void loop() override {
    // The core calls loop() while the GPS is off too (MeshCore 1.19): only a started GPS
    // gets its rail back, as on the Pager.
    if (!claimed()) { WadaNmeaLocationProvider::loop(); return; }
    if (!board.gpsPowerIsOn()) railUp();   // begin() found the expander busy: try again
    WadaNmeaLocationProvider::loop();
  }

  bool isActive() override { return board.gpsPowerIsOn(); }

  void powerDown() {
    if (!board.gpsPowerIsOn() || !board.setGpsPower(false)) return;
    _uart.end();
    pinMode(_tx, INPUT_PULLDOWN);
    pinMode(_rx, INPUT_PULLDOWN);
  }

private:
  void railUp() {
    if (!board.setGpsPower(true)) return;
    _uart.setPins(_rx, _tx);
    _uart.begin(touchPrefsGetGpsBaud(_default_baud));
  }
};
