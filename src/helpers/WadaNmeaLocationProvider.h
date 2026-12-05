#pragma once

// Wadamesh-owned NMEA location provider: the core's MicroNMEALocationProvider
// plus the motion fields it keeps private.
//
// WHY A COPY: MeshCore's MicroNMEALocationProvider (helpers/sensors/) holds its
// `MicroNMEA nmea` parser as a private member and the LocationProvider
// interface exposes position/altitude/satellites/time only — speed-over-ground
// and course-over-ground are parsed from every RMC sentence and then thrown
// away. A subclass cannot reach them, and patching the core header in libdeps
// is exactly the build-fragile dependency patch this repo avoids. So the
// provider is re-owned here: same behaviour line for line (claim/release, the
// time-sync rules from #89's follow-up, GPS_EN/GPS_RESET polarity macros from
// the core header), plus motion() and optional checksum-driven UART baud
// recovery. Boards opt in by constructing this class in their target.cpp
// instead of the core one. HAS_GPS_MOTION exposes speed/course to Lua; passing
// the UART probe arguments enables baud recovery independently.
//
// Kept in lock-step with the core header it mirrors (meshcomod core-v1.17.4);
// if the core provider gains behaviour, port it here too. ONE deliberate
// deviation (2026-09-02 battery pass): the reset line is parked LOW — not
// asserted — while the GPS is stopped; see the comment in the constructor.

#include <helpers/sensors/MicroNMEALocationProvider.h>   // GPS_EN/GPS_RESET macros, LocationProvider
#include <MicroNMEA.h>
#include <RTClib.h>
#include <helpers/RefCountedDigitalPin.h>
#include "esp32/TouchPrefsStore.h"
#include <limits.h>

class WadaNmeaLocationProvider : public LocationProvider {
  char _nmeaBuffer[100];
  MicroNMEA nmea;
  mesh::RTCClock* _clock;
  Stream* _gps_serial;
  RefCountedDigitalPin* _peripher_power;
  int8_t _claims = 0;
  bool _uart_opened = false;   // begin() opened the GPS UART (see there)
  // Runtime enable level (defaults to the compile-time GPS_EN_ACTIVE). Boards whose
  // GPS enable polarity differs between hardware revisions override it via setEnActive().
  bool _en_active = (GPS_EN_ACTIVE);
  // Optional board hook run at the end of the power-up sequence in begin(), after the enable and reset pins are set
  // (e.g. a wake pulse some GPS modules need). Null on boards that don't set one.
  void (*_post_enable)() = nullptr;
  int _pin_reset;
  int _pin_en;
  unsigned long next_check = 0;
  long time_valid = 0;
  unsigned long _last_time_sync = 0;
  HardwareSerial* _probe_serial = nullptr;
  int8_t _probe_rx = -1;
  int8_t _probe_tx = -1;
  uint8_t _probe_cursor = 0;
  uint32_t _probe_default_baud = 0;
  uint32_t _active_baud = 0;
  uint32_t _probe_deadline_ms = 0;
  bool _stream_locked = false;
  // Probe only while the user has not picked a speed, and keep what it finds apart
  // from that choice (CAP_GPS_BAUD_FIND boards). Off: the probe always runs and the
  // speed it finds becomes the setting (CAP_GPS_BAUD_AUTO boards).
  bool _keep_choice = false;
  bool _ubx_standby = false;      // rest in software standby (setUbxStandby)
  uint8_t _wake_tries = 0;
  uint8_t _start_confirms = 0;    // starts still to repeat after begin(), sentences or not
  uint32_t _wake_check_ms = 0;    // when begin() looks for the stream again (0: not waiting)
  uint32_t _valid_sentences = 0;  // checksummed sentences since boot (the GPS page shows them)
  uint32_t _last_valid_ms = 0;    // millis() of the last one (0: none yet)
  static const unsigned long TIME_SYNC_INTERVAL = 1800000;  // re-sync every 30 minutes
  static const unsigned long BAUD_PROBE_START_MS = 9000;
  static const unsigned long BAUD_PROBE_INTERVAL_MS = 5000;
  static const unsigned long WAKE_CHECK_MS = 1500;
  static const unsigned long WAKE_SLOW_MS = 30000;
  static const uint8_t WAKE_FAST_TRIES = 5;
  static const uint8_t START_CONFIRMS = 2;

  void nudgeReceiver() {
    if (!_probe_serial) return;
    _probe_serial->write((uint8_t)'\r');
    _probe_serial->write((uint8_t)'\n');
    _probe_serial->flush();
  }

  void probeNextBaud() {
    if (!_probe_serial || _probe_rx < 0) return;
    const uint32_t candidates[] = {
      _probe_default_baud, 9600u, 19200u, 38400u, 57600u, 115200u
    };
    for (size_t attempt = 0; attempt < sizeof(candidates) / sizeof(candidates[0]); ++attempt) {
      const uint32_t candidate = candidates[_probe_cursor];
      _probe_cursor = (uint8_t)((_probe_cursor + 1) %
                                (sizeof(candidates) / sizeof(candidates[0])));
      if (candidate == 0 || candidate == _active_baud) continue;
      _probe_serial->end();
#if defined(HAS_THINKNODE_M9)
      _probe_serial->setRxBufferSize(4096);
#endif
      _probe_serial->setPins(_probe_rx, _probe_tx);
      _probe_serial->begin(candidate);
      nmea.clear();
      time_valid = 0;
      _active_baud = candidate;
      _probe_deadline_ms = millis() + BAUD_PROBE_INTERVAL_MS;
      nudgeReceiver();
      // A receiver left stopped only hears the start at its own speed, and a stopped one
      // sends nothing for the probe to lock on to, so every candidate gets one.
      ubxGnss(true);
      return;
    }
  }

  // A receiver without an enable line keeps its power when "stopped". A u-blox one is told
  // to stop and restart its GNSS engine instead (UBX-CFG-RST, controlled GNSS stop / start),
  // or to rest in software standby (setUbxStandby: the T-Deck Plus and the Pager): it keeps
  // everything it knows, so the next fix is a hot start, and it draws a fraction of its
  // tracking current meanwhile. Receivers that do not speak UBX ignore the binary message.
  void ubxGnss(bool run) {
    static const uint8_t kStop[]  = { 0xB5, 0x62, 0x06, 0x04, 0x04, 0x00, 0x00, 0x00, 0x08, 0x00, 0x16, 0x74 };
    static const uint8_t kStart[] = { 0xB5, 0x62, 0x06, 0x04, 0x04, 0x00, 0x00, 0x00, 0x09, 0x00, 0x17, 0x76 };
    // Software standby (UBX-RXM-PMREQ: backup, no time limit, woken by UART RX): the core
    // powers down and only the RTC and backup RAM stay up, tens of µA instead of the
    // milliamps a stopped engine still draws, and the receiver still wakes into a hot start.
    // Any byte we send wakes it; begin()'s nudge does.
    static const uint8_t kStandby[] = { 0xB5, 0x62, 0x02, 0x41, 0x10, 0x00,
                                        0x00, 0x00, 0x00, 0x00,     // version, reserved
                                        0x00, 0x00, 0x00, 0x00,     // duration: until woken
                                        0x02, 0x00, 0x00, 0x00,     // flags: backup
                                        0x08, 0x00, 0x00, 0x00,     // wakeupSources: uartrx
                                        0x5D, 0x4B };
    if (_pin_en != -1 || !_gps_serial) return;
    if (!run && _ubx_standby) _gps_serial->write(kStandby, sizeof kStandby);
    else                      _gps_serial->write(run ? kStart : kStop, sizeof kStop);
    _gps_serial->flush();
  }

  void noteValidSentence() {
    if (!_probe_serial || _stream_locked) return;
    _stream_locked = true;
    _probe_deadline_ms = 0;
    if (touchPrefsGetGpsBaud(_probe_default_baud) == _active_baud) return;
    // One write per change of receiver, from the loop task (a valid sentence, not input).
    if (_keep_choice) touchPrefsSetGpsBaudFound(_active_baud);
    else              (void)touchPrefsSetGpsBaud(_active_baud);
  }

public:
  WadaNmeaLocationProvider(Stream& ser, mesh::RTCClock* clock = NULL, int pin_reset = GPS_RESET,
                           int pin_en = GPS_EN, RefCountedDigitalPin* peripher_power = NULL)
      : nmea(_nmeaBuffer, sizeof(_nmeaBuffer)), _clock(clock), _gps_serial(&ser),
        _peripher_power(peripher_power), _pin_reset(pin_reset), _pin_en(pin_en) {
    if (_pin_reset != -1) {
      pinMode(_pin_reset, OUTPUT);
      // Park the reset line LOW while the GPS is off — NOT "asserted" (the
      // core's convention). On a direct-wired active-LOW reset LOW *is*
      // asserted, so this changes nothing there. On the M9 the polarity is
      // inverted by a transistor (GPS_RST1 -> R46 -> NPN Q16: GPIO HIGH =
      // reset asserted), so the core convention holds the GPIO HIGH and
      // sources (3.3 V - Vbe)/R46 of Q16 base current the entire time the
      // GPS is OFF — its default state — for a module that is unpowered
      // anyway (EN inactive cuts its rail; the reset level is moot). LOW is
      // the zero-current level for both circuits. A clean reset at power-on
      // is still guaranteed: every start path (initBasicGPS / start_gps)
      // calls begin() then reset(), and reset() pulses the line explicitly.
      digitalWrite(_pin_reset, LOW);
    }
    if (_pin_en != -1) {
      pinMode(_pin_en, OUTPUT);
      digitalWrite(_pin_en, !_en_active);
    }
  }

  WadaNmeaLocationProvider(HardwareSerial& ser, mesh::RTCClock* clock,
                           int pin_reset, int pin_en, int serial_rx, int serial_tx,
                           uint32_t default_baud, bool keep_choice = false)
      : WadaNmeaLocationProvider(static_cast<Stream&>(ser), clock, pin_reset, pin_en) {
    _keep_choice = keep_choice;
    _probe_serial = &ser;
    _probe_rx = (int8_t)serial_rx;
    _probe_tx = (int8_t)serial_tx;
    _probe_default_baud = default_baud;
  }

  // u-blox receivers without an enable line: rest in software standby rather than with the
  // GNSS engine stopped (see ubxGnss). Opt-in per board, once its module is known to wake.
  void setUbxStandby(bool on) { _ubx_standby = on; }

  // Override the enable pin's active level at runtime (e.g. once the hardware
  // revision is known). Re-drives the pin so an already-running GPS stays on and an
  // idle one stays off under the new polarity.
  void setEnActive(bool active_high) {
    _en_active = active_high;
    if (_pin_en != -1) digitalWrite(_pin_en, _claims > 0 ? _en_active : !_en_active);
  }

  void setPostEnableHook(void (*hook)()) { _post_enable = hook; }

  void claim() {
    _claims++;
    if (_peripher_power) _peripher_power->claim();
  }

  void release() {
    if (_claims == 0) return;  // avoid negative _claims
    _claims--;
    if (_peripher_power) _peripher_power->release();
  }

  void begin() override {
    claim();
    // Whatever the parser holds is from before the receiver stopped: its fix flag, its date
    // and its time of day. Left in place, loop() saw "valid for > 2 s" at once and, with the
    // 30-minute re-sync due (it always is after a long enough rest), set the clock to the
    // moment the receiver went to rest. With the GPS saver resting it 2 to 30 minutes at a
    // time, that is the clock running behind by up to half an hour (Discord, ThinkNode M9).
    // A cleared parser needs three seconds of FRESH valid sentences before it sets the clock.
    nmea.clear();
    time_valid = 0;
    // What waited in the UART while the receiver rested is old news, and it would read as
    // the stream being back before the receiver has woken.
    if (_pin_en == -1) while (_gps_serial->available()) _gps_serial->read();
    if (_pin_en != -1) digitalWrite(_pin_en, _en_active);
    if (_pin_reset != -1) digitalWrite(_pin_reset, !GPS_RESET_ACTIVE);
#if defined(HAS_THINKNODE_M9)
    if (_probe_serial && _probe_rx >= 0 && _probe_tx >= 0) {
      // Re-attach UART1 RX/TX pins after stop() tri-stated them to prevent ESD back-powering.
      _probe_serial->setPins(_probe_rx, _probe_tx);
    }
#endif
    if (_pin_en != -1 && _post_enable) _post_enable();
    if (_probe_serial && !_uart_opened) {
      // Core 1.18 opened the GPS UART at boot (EnvironmentSensorManager::initBasicGPS(),
      // pins plus the saved GPS speed). Core 1.19 leaves that to its own NmeaGpsDriver,
      // which this provider does not use, so the first start opens it, the same way.
      _uart_opened = true;
      if (_probe_rx >= 0 && _probe_tx >= 0) _probe_serial->setPins(_probe_rx, _probe_tx);
      _probe_serial->begin(touchPrefsGetGpsBaud(_probe_default_baud));
    }
    if (_probe_serial) {
#if defined(HAS_THINKNODE_M9)
      const uint32_t want_baud = touchPrefsGetGpsBaud(_probe_default_baud);
      if (_active_baud != 0 && _active_baud != want_baud) {
        _probe_serial->end();
        _probe_serial->setRxBufferSize(1024);
        if (_probe_rx >= 0 && _probe_tx >= 0) _probe_serial->setPins(_probe_rx, _probe_tx);
        _probe_serial->begin(want_baud);
      }
      _active_baud = want_baud;
#else
      _active_baud = touchPrefsGetGpsBaud(_probe_default_baud);
#endif
      _probe_cursor = 0;
      // A speed the user picked is used as it is: no probe, nothing saved.
      const bool probe = !(_keep_choice && touchPrefsGpsBaudChosen());
      _stream_locked = !probe;
      _probe_deadline_ms = probe ? millis() + BAUD_PROBE_START_MS : 0;
      nudgeReceiver();
    }
    ubxGnss(true);
    // The start can be lost: a receiver in standby spends the first bytes waking up, and
    // one that was told to stop a moment ago (the boot sequence stops it, then starts it)
    // can drop a start that follows too closely. A stopped receiver sends nothing, so it
    // would stay silent until the next restart of the GPS (#778). loop() repeats the nudge
    // and the start until sentences flow again.
    // Sentences are no proof the start was heard either: a u-blox whose GNSS engine is
    // stopped can go on sending empty sentences, which read as "talking" but never carry a
    // fix (#778 on beta_103 and beta_106). So the first repeats go out whatever arrives.
    _start_confirms = _pin_en == -1 ? START_CONFIRMS : 0;
    _wake_tries = 0;
    _wake_check_ms = _pin_en == -1 ? millis() + WAKE_CHECK_MS : 0;
  }

  void reset() override {
    if (_pin_reset != -1) {
      digitalWrite(_pin_reset, GPS_RESET_ACTIVE);
      delay(10);
      digitalWrite(_pin_reset, !GPS_RESET_ACTIVE);
#if defined(HAS_THINKNODE_M9)
      if (_claims > 0 && _pin_en != -1 && _post_enable) _post_enable();
#endif
    }
  }

  void stop() override {
#if defined(HAS_THINKNODE_M9)
    ubxGnss(false);
#endif
    if (_pin_en != -1) digitalWrite(_pin_en, !_en_active);
    // LOW, not GPS_RESET_ACTIVE — the zero-current park level for both reset
    // circuits (see the constructor comment; on the M9 "asserted" = GPIO HIGH
    // through R46 into Q16's base = a constant drain while the GPS is off).
    if (_pin_reset != -1) digitalWrite(_pin_reset, LOW);
#if defined(HAS_THINKNODE_M9)
    // Prevent UART1 TX/RX from back-powering the unpowered GPS IC through its
    // upper ESD protection diodes while _pin_en cuts VCC.
    if (_pin_en != -1 && _probe_tx >= 0) pinMode(_probe_tx, INPUT);
    if (_pin_en != -1 && _probe_rx >= 0) pinMode(_probe_rx, INPUT);
  #if defined(PIN_GPS_STANDBY)
    pinMode(PIN_GPS_STANDBY, INPUT);
  #endif
#endif
    _probe_deadline_ms = 0;
    _stream_locked = false;
    _wake_check_ms = 0;
#if !defined(HAS_THINKNODE_M9)
    ubxGnss(false);
#endif
    release();
  }

  bool isActive() override {
    // Read the enable pin directly if present: the GPS can be switched outside
    // of here.
    if (_pin_en != -1) return digitalRead(_pin_en) == (int)_en_active;
    return true;  // no enable pin, so it must be active
  }

  // True between begin() and stop(): the receiver is meant to be running.
  bool claimed() const { return _claims > 0; }

  // Boot-time presence check (core 1.19 autoDetect(), after begin()): a module is there
  // once it sends anything. Polls up to the timeout and returns at the first byte, so a
  // fast module adds no boot delay; the same test core 1.18's initBasicGPS() made.
  bool detect(uint32_t timeout_ms) override {
    for (uint32_t waited = 0; waited < timeout_ms; waited += 250) {
      delay(250);
      if (_gps_serial->available() > 0) return true;
    }
    return false;
  }

  void syncTime() override { nmea.clear(); LocationProvider::syncTime(); }
  long getLatitude() override { return nmea.getLatitude(); }
  long getLongitude() override { return nmea.getLongitude(); }
  long getAltitude() override {
    long alt = 0;
    nmea.getAltitude(alt);
    return alt;
  }
  long satellitesCount() override { return nmea.getNumSatellites(); }
  bool isValid() override { return nmea.isValid(); }

  long getTimestamp() override {
    DateTime dt(nmea.getYear(), nmea.getMonth(), nmea.getDay(), nmea.getHour(), nmea.getMinute(),
                nmea.getSecond());
    return dt.unixtime();
  }

  void sendSentence(const char* sentence) override { nmea.sendSentence(*_gps_serial, sentence); }

  // Every checksummed sentence, handed to this hook as it arrives (wada.gps.nmea,
  // #896). Null = off, which is the default: no copy is made unless a Lua app with
  // the hardware permission asked for them. Called from loop(), the loop task.
  typedef void (*SentenceTap)(const char* sentence);
  static SentenceTap& sentenceTap() { static SentenceTap tap = nullptr; return tap; }

  // For the GPS page: is the receiver talking at all? Satellites at 0 with sentences
  // arriving is a receiver still searching; no sentences is a silent or mis-clocked one.
  uint32_t validSentences() const { return _valid_sentences; }
  uint32_t msSinceValidSentence() const { return _last_valid_ms ? millis() - _last_valid_ms : UINT32_MAX; }
  uint32_t activeBaud() const { return _active_baud; }

  // ---- the addition -------------------------------------------------------
  // Speed and course over ground from the last RMC sentence. MicroNMEA stores
  // knots×1000 and degrees×1000, LONG_MIN after clear(). An EMPTY course field
  // (a stationary receiver emits one) parses as 0, which is indistinguishable
  // from "heading north" — so course is reported only while moving faster
  // than `min_course_kmh`. Returns false with nothing to report (no fix, or
  // no RMC yet); speed_kmh is always set when true, course_deg is NAN when
  // the device is not moving enough to trust it.
  bool motion(float* speed_kmh, float* course_deg, float min_course_kmh = 1.0f) {
    if (!nmea.isValid()) return false;
    const long sp = nmea.getSpeed();
    if (sp == LONG_MIN || sp < 0) return false;
    const float kmh = (float)sp * 1.852f / 1000.0f;
    if (speed_kmh) *speed_kmh = kmh;
    if (course_deg) {
      const long co = nmea.getCourse();
      *course_deg = (co != LONG_MIN && kmh >= min_course_kmh) ? (float)co / 1000.0f : NAN;
    }
    return true;
  }

  void loop() override {
    // Core 1.19 calls loop() whether the GPS is on or not (1.18 skipped it while off).
    // Stopped: drop what an always-powered module keeps sending, so a GPS switched off
    // neither sets the clock nor feeds an app's sentence tap.
    if (!claimed()) {
      while (_gps_serial->available()) _gps_serial->read();
      return;
    }
    while (_gps_serial->available()) {
      char c = _gps_serial->read();
#ifdef GPS_NMEA_DEBUG
      Serial.print(c);
#endif
      const bool sentence_end = c == '\r' || c == '\n';
      nmea.process(c);
      if (sentence_end) {
        const char* sentence = nmea.getSentence();
        if (sentence && sentence[0] == '$' && MicroNMEA::testChecksum(sentence)) {
          _valid_sentences++;
          _last_valid_ms = millis();
          if (!_last_valid_ms) _last_valid_ms = 1;
          noteValidSentence();
          if (SentenceTap tap = sentenceTap()) tap(sentence);
        }
      }
    }

    if (_wake_check_ms && (int32_t)(millis() - _wake_check_ms) >= 0) {
      // A sentence from inside this last window, not any byte: the tail of what a stopping
      // receiver sent is still in the UART when the start goes out.
      const bool flowing = _last_valid_ms && millis() - _last_valid_ms < WAKE_CHECK_MS;
      if (flowing && !_start_confirms) {
        // Flowing, but keep watching: a receiver still finishing an earlier stop goes on
        // sending for a moment after the start, then falls silent for good.
        _wake_tries = 0;
        _wake_check_ms = millis() + WAKE_SLOW_MS;
      } else {
        bool fast = true;
        if (_start_confirms) _start_confirms--;
        if (!flowing) {
          fast = _wake_tries < WAKE_FAST_TRIES;
          if (fast) _wake_tries++;
        }
        nudgeReceiver();
        ubxGnss(true);
        _wake_check_ms = millis() + (fast ? WAKE_CHECK_MS : WAKE_SLOW_MS);
      }
    }

    if (_probe_serial && !_stream_locked && _probe_deadline_ms &&
        (int32_t)(millis() - _probe_deadline_ms) >= 0)
      probeNextBaud();

    if (!isValid()) time_valid = 0;

    if ((long)(millis() - next_check) > 0) {
      next_check = millis() + 1000;
      // Re-enable time sync periodically when GPS has a valid fix.
      if (!_time_sync_needed && _clock != NULL && (millis() - _last_time_sync) > TIME_SYNC_INTERVAL) {
        _time_sync_needed = true;
      }
      if (_time_sync_needed && time_valid > 2) {
        // Only trust the GPS time once it carries a sane DATE. A position fix
        // can arrive before the date is decoded (nmea.getYear()==0), and
        // DateTime(0,...).unixtime() is ~1902-10-11 — pushing that into the
        // RTC stamps our adverts as decades old so peers reject them as stale,
        // and it clobbers a good NTP time (re-syncing every 30 min). Keep
        // _time_sync_needed set so we retry once a real date lands.
        if (_clock != NULL && nmea.getYear() >= 2020) {
          _clock->setCurrentTime(getTimestamp());
          _time_sync_needed = false;
          _last_time_sync = millis();
        }
      }
      if (isValid()) time_valid++;
    }
  }
};
