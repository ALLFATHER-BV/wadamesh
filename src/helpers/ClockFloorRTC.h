#pragma once

#include <helpers/AutoDiscoverRTCClock.h>
#include <helpers/CoreClockRatchets.h>
#include <sys/time.h>

// Monotonic clock floor for outgoing protocol timestamps (issue #89 follow-up).
//
// MeshCore servers keep a per-client "newest timestamp seen" high-water mark and
// silently drop anything at-or-below it (replay guard) — and since beta_28 our
// room keep-alives refresh that mark every ~2 minutes. A device clock that steps
// BACKWARD (reboot without GPS/phone around, or a sync correcting a fast clock)
// therefore black-holes every login/post/keep-alive with zero feedback. On a
// board with no working battery-backed clock (a T-Deck, or any board whose chip
// came back with its integrity bit latched — see HardwareRtcClock.h) a power
// cycle without a time source is exactly such a step.
//
// getCurrentTime() ratchets: it never returns less than the highest value it has
// ever returned — and getCurrentTimeUnique() (which stamps every login, post and
// keep-alive in the core) builds directly on it. The ratchet is seeded from a
// persisted copy at boot and written back rate-capped (see the UITask wiring +
// touchPrefsGet/SetClockFloor), so it survives power loss.
//
// Two escape hatches keep a WRONG-future clock from sticking forever:
  //   • setCurrentTime() rejects anything at or below MIN_VALID_EPOCH, whatever the
//     source — this centrally kills the 1902/1970-class garbage sets (GPS date
//     bugs, unset system clocks) for every path: GPS NMEA, phone CMD, NTP.
//   • a set that lands more than TRUSTED_BACK_CAP below the floor pulls the
//     floor down to it: a >10 min backward correction means the floor itself was
//     built on a bad clock, and freezing time for hours to bridge it would be
//     worse than the one-time server re-lock it avoids (which the login skew
//     warning surfaces to the user anyway).
class ClockFloorRTC : public AutoDiscoverRTCClock {
public:
  // How good the current time actually is (issue #383). RAM-only — it describes
  // THIS boot, not anything persisted. Treating "above MIN_VALID_EPOCH" as
  // "current" is what let a device with a frozen clock look authoritative; this
  // makes the difference explicit, both for the user (diagnostics) and for the
  // cold-boot network sync, which only has a reason to run while the time is not
  // current. The one thing a boot can inherit is Restart, and only on the evidence
  // ClockRestartCarry.h asks for.
  //
  // Ordered worst-to-best. timeIsCurrent() is the way to ask "is my wall time
  // actually current?": everything from Restart up is.
  enum class ClockSource : uint8_t {
    Seed = 0,       // compile-time ESP32 fallback — no idea what time it is
    Floor,          // persisted monotonic floor: safe for replay ordering, stale as wall time
    Restart,        // a current time carried across a software restart (ClockRestartCarry.h)
    HardwareRTC,    // battery-backed chip that passed integrity + plausibility checks
    ExternalSync,   // NTP / GPS / companion / CLI / accepted peer time, this boot
  };

private:
  uint32_t    _floor = 0;
  uint32_t    _pending_peer_ts = 0;
  uint32_t    _pending_peer_id = 0;
  volatile uint32_t _step_backs = 0;   // trusted backward corrections this boot
  ClockSource _source = ClockSource::Seed;
  bool        _hw_present = false;
  bool        _restart_carry = false;
  bool        _mesh_time = false;      // the floor was last moved by a peer quorum (#939)

public:
  ClockFloorRTC(mesh::RTCClock& fallback) : AutoDiscoverRTCClock(fallback) {}

  // The core's own unset-clock seed (ESP32RTCClock::begin, RTC_TIME_MIN): 1 Mar 2026 from
  // MeshCore 1.18, 15 May 2024 (1715770351) before. It has to be the seed itself, not
  // anything below it: a set equal to the seed is the "Sync clock from system" poisoning
  // described at pushSystemClock(), and a seed above this value would read as a real time.
  static constexpr uint32_t MIN_VALID_EPOCH            = 1772323200UL;
  static constexpr uint32_t TRUSTED_BACK_CAP           = 10UL * 60UL;
  static constexpr uint32_t PEER_QUORUM_TOLERANCE_SECS = 900UL;        // two peers must agree this closely
  static constexpr uint32_t LOCAL_RECORD_WINDOW_SECS   = 20UL * 60UL;  // floor save cadence (15 min) + margin

  // High-side twin of MIN_VALID_EPOCH: an external RTC chip with corrupted/unset date
  // registers can read as a *future* date (seen live: a T-Display P4's PCF8563 came back
  // from a reboot asserting 2043). Future garbage is worse than past garbage — it passes
  // the MIN check, latches the ratchet, and every timestamp sticks years ahead until a
  // >10 min backward set arrives. Anything past ~(build year + 3) cannot be a real clock.
  static constexpr uint32_t BUILD_YEAR =
      (uint32_t)(__DATE__[7]-'0')*1000u + (uint32_t)(__DATE__[8]-'0')*100u +
      (uint32_t)(__DATE__[9]-'0')*10u   + (uint32_t)(__DATE__[10]-'0');
  static constexpr uint32_t MAX_PLAUSIBLE_EPOCH = (BUILD_YEAR + 3u - 1970u) * 31557600u;

  uint32_t getCurrentTime() override {
    uint32_t t = AutoDiscoverRTCClock::getCurrentTime();
    if (t > MAX_PLAUSIBLE_EPOCH || t < _floor) {
      // The hardware clock is asserting garbage-future, or reads behind the floor
      // (stopped oscillator, failed I2C read, a write that did not take). The system
      // clock mirrors every accepted set (pushSystemClock) and keeps running, so use
      // it when it is ahead of the floor. Without this a T-Display P4 whose PCF8563
      // misbehaves stayed on the floor/seed forever after a good Wi-Fi sync: the
      // status bar (system clock) was right while backups were named "nodate" (#746).
      const uint32_t sys = systemSeconds();
      if (sys > _floor && sys > MIN_VALID_EPOCH && sys <= MAX_PLAUSIBLE_EPOCH) {
        _floor = sys;
        return sys;
      }
      if (t > MAX_PLAUSIBLE_EPOCH) {
        // Hold at the last trusted point (or the core's unset seed) until a real source sets us.
        return (_floor >= MIN_VALID_EPOCH) ? _floor : MIN_VALID_EPOCH;
      }
      return _floor;
    }
    _floor = t;
    return t;
  }

  void setCurrentTime(uint32_t time) override {
    if (time <= MIN_VALID_EPOCH || time > MAX_PLAUSIBLE_EPOCH) return;  // garbage set — ignore, whatever the source
    AutoDiscoverRTCClock::setCurrentTime(time);
    pushSystemClock(time);
    if (_floor > time + TRUSTED_BACK_CAP) {
      _floor = time;
      // The clock ran ahead and has been corrected. The core's own send ratchet would
      // keep stamping from the old time until a reboot (seen with a floor 14 days
      // ahead: the status bar showed the right date, every sent message the wrong
      // one), and the persisted floor would bring the bad time back at every boot.
      // Reset the ratchet here; MyMesh resets the DM ratchet and UITask lowers the
      // persisted floor when they see _step_backs move.
      core_clock_ratchets::resetUnique(*this);
      _step_backs = _step_backs + 1;
    }
    // An accepted set is real time: lift the floor to it. A hardware clock whose write
    // did not take then reads below the floor, and getCurrentTime() follows the system
    // clock this set started (#746). Without it a chip stuck at the seed (or frozen at
    // the floor) read exactly AT the floor, never below it, and kept the stale time
    // after a good Wi-Fi sync.
    else if (time > _floor) _floor = time;
    // Every caller of this is a real time source (NTP, GPS, companion, CLI,
    // accepted mesh time) — the boot-time hardware adoption goes through the
    // board adapter's own software clock instead, precisely so it does not
    // claim to be an external sync.
    _source = ClockSource::ExternalSync;
  }

  // The UI reads the ESP32 *system* clock for every displayed time (status bar, chat
  // bubbles, logs — see the note at addMessage()), while protocol timestamps come from
  // this class. On a board with NO RTC chip they are the same clock: AutoDiscoverRTCClock
  // falls through to ESP32RTCClock, whose set IS settimeofday(), so the two can never
  // disagree. The T-LoRa Pager and the ThinkNode M9 now go through HardwareRtcClock,
  // which is also settimeofday()-backed on the read path and writes the chip on the
  // side, so the same holds there. Only the T-Display P4 still calls the core's
  // rtc_clock.begin() probe, and with a chip detected that way the base class writes
  // ONLY the chip, so the system clock keeps
  // ESP32RTCClock::begin()'s power-on seed forever. That seed is
  // exactly MIN_VALID_EPOCH, which is why the P4 showed 15 May 2024 in the UI while sent
  // messages carried the correct time — and why "Sync clock from system" then poisoned
  // the good clock: it fed that seed back in as a real set, clearing the MIN check by
  // being precisely equal to it.
  //
  // So mirror every ACCEPTED value into the system clock. The validation above has
  // already run, so 1902/2043-class garbage never reaches the display either.
  static void pushSystemClock(uint32_t t) {
    struct timeval tv;
    tv.tv_sec  = (time_t)t;
    tv.tv_usec = 0;
    settimeofday(&tv, nullptr);
  }
  static uint32_t systemSeconds() {
    struct timeval tv;
    if (gettimeofday(&tv, nullptr) != 0 || tv.tv_sec < 0) return 0;
    return (uint32_t)tv.tv_sec;
  }

  // Boot seed. An RTC chip is battery-backed, so it already knows the time while the
  // system clock is still on the power-on seed — pull it across once so the UI reads
  // correctly with no network and no GPS fix. Goes through getCurrentTime(), so the
  // garbage-future hatch and the persisted floor both apply. No-op on the chipless
  // boards (it reads the system clock and writes the same value back).
  void seedSystemClock() {
    const uint32_t before = _floor;
    const uint32_t t = getCurrentTime();
    if (t < MIN_VALID_EPOCH || t > MAX_PLAUSIBLE_EPOCH) return;
    pushSystemClock(t);
    if (timeIsCurrent()) return;   // a real sync already landed, or this was classified before
    // A battery-backed chip is the only thing that can be AHEAD of the floor at
    // boot without a network or a GPS fix, so that is what distinguishes real
    // retention from replaying the persisted high-water mark. Without one, a
    // restart the board vouched for (noteRestartCarry) is the only other way the
    // restored time is still the real one.
        _source = (t <= MIN_VALID_EPOCH)       ? ClockSource::Seed
          : (_hw_present && t > before)  ? ClockSource::HardwareRTC
          : _restart_carry               ? ClockSource::Restart
                 : ClockSource::Floor;
  }

  // Declared by the board when its RTC adapter actually ADOPTED a validated
  // hardware time at boot. Called from radio_init(), long before the floor is
  // restored or the UI starts, so anything that asks "do I know what time it
  // is?" early in boot — the cold-boot network sync above all — gets the right
  // answer instead of waiting for seedSystemClock().
  void noteHardwareTime() {
    if (_source < ClockSource::HardwareRTC) _source = ClockSource::HardwareRTC;
  }

  // Declared by the board glue, before seedSystemClock(), when this boot is a software
  // restart of a session whose time was current and the clock that came back has lost
  // next to nothing (ClockRestartCarry::consume). seedSystemClock() then keeps the
  // time current instead of dropping it to the floor. The value still has to pass
  // seedSystemClock()'s own checks: a restored seed stays a seed.
  void noteRestartCarry() { _restart_carry = true; }

  // Declared by the board after its RTC adapter probed (variants/*/target.cpp).
  // Nothing infers this from "the generic probe happened to find something":
  // that guess is exactly what made a chipless T-Deck look RTC-backed.
  void noteHardwareClock(bool present) { _hw_present = present; }
  bool hardwareClockPresent() const { return _hw_present; }

  ClockSource source() const { return _source; }
  const char* sourceName() const {
    switch (_source) {
      case ClockSource::Seed:         return "seed";
      case ClockSource::Floor:        return _mesh_time ? "mesh peers" : "floor";
      case ClockSource::Restart:      return "kept across restart";
      case ClockSource::HardwareRTC:  return "hardware RTC";
      case ClockSource::ExternalSync: return "external sync";
    }
    return "?";
  }
  // "Do I actually know what time it is right now?" — the question the cold-boot
  // network sync and the UI's stale-clock treatment both need answered.
  bool timeIsCurrent() const { return _source >= ClockSource::Restart; }
  // Two signed peers agreed on the time and nothing better has set it since (#939). The
  // UI may show it when the user opted in; everything else still treats the
  // clock as not current (cold-boot sync, replay rules, the RTC chip).
  bool meshTime() const { return _mesh_time && _source == ClockSource::Floor; }

  // Boot-time seed from the persisted floor (only ever raises), and the getter
  // the persister reads back. Benign u32 races: both cores may touch _floor.
  // A poisoned persisted value (saved while the hw clock asserted garbage) is refused.
  void seedFloor(uint32_t persisted) {
    if (persisted > MAX_PLAUSIBLE_EPOCH) return;
    if (persisted > _floor) _floor = persisted;
  }
  uint32_t getFloor() const { return _floor; }
  // Count of trusted backward corrections this boot; consumers keep the last value seen.
  uint32_t stepBacks() const { return _step_backs; }

  // Mesh peer time (#835). A node with no clock of its own (no RTC chip, Wi-Fi and GPS
  // off) otherwise sits on its persisted floor, possibly days stale. Peer time is the
  // weakest source there is: any node can claim any time, and one repeater with a wrong
  // clock is a real, recurring sight on the mesh. A wrong forward clock is worse than a
  // stale one (the floor ratchets and is persisted, so it sticks until real time passes
  // it), so the rules are strict:
  //   - only while our own time is not current, and only ever forward;
  //   - only from peers that carry a verified public key (signed adverts, decrypted DMs).
  //     Channel posts are refused: their sender is just a name in the text;
  //   - every step needs two DIFFERENT keys agreeing within PEER_QUORUM_TOLERANCE_SECS,
  //     so one node cannot move us, repeatedly or in small steps. The lower of the two
  //     is taken;
  //   - _source stays Floor: never ExternalSync, never written to the RTC chip, so the
  //     cold-boot network sync still runs and a real set (NTP, GPS, phone) corrects it
  //     (a >TRUSTED_BACK_CAP backward set pulls the floor down).
  // peer_id is a non-zero hash of the peer's public key; 0 means "no verified identity".
  bool adoptMeshPeerTime(uint32_t peer_ts, uint32_t peer_id) {
    if (timeIsCurrent() || peer_id == 0) return false;
    if (peer_ts <= MIN_VALID_EPOCH || peer_ts > MAX_PLAUSIBLE_EPOCH) return false;
    if (peer_ts <= getCurrentTime()) return false;   // only ever forward
    if (_pending_peer_id != 0 && peer_id != _pending_peer_id) {
      const uint32_t diff = (peer_ts >= _pending_peer_ts) ? (peer_ts - _pending_peer_ts)
                                                          : (_pending_peer_ts - peer_ts);
      if (diff <= PEER_QUORUM_TOLERANCE_SECS) {
        const uint32_t t = (peer_ts < _pending_peer_ts) ? peer_ts : _pending_peer_ts;
        _pending_peer_ts = 0;
        _pending_peer_id = 0;
        if (t <= getCurrentTime()) return false;
        _floor = t;
        pushSystemClock(t);
        if (_source < ClockSource::Floor) _source = ClockSource::Floor;
        _mesh_time = true;
        return true;
      }
    }
    _pending_peer_ts = peer_ts;   // first witness (or a newer claim): wait for a second key
    _pending_peer_id = peer_id;
    return false;
  }

  // Our own records (sent messages in the history store) can carry a later stamp than
  // the persisted floor when power was cut between floor saves. Raise the floor to them,
  // but only within LOCAL_RECORD_WINDOW_SECS above it (the save cadence plus margin):
  // a record further ahead was stamped by a clock that has since been corrected, and
  // re-raising to it on every boot would wedge the clock forward. Only while the time
  // is not current, and only on top of a real persisted floor. Returns the ceiling a
  // candidate may not exceed, or 0 when no raise applies.
  uint32_t localRecordCeiling() const {
    if (timeIsCurrent() || _floor <= MIN_VALID_EPOCH) return 0;
    return _floor + LOCAL_RECORD_WINDOW_SECS;
  }
  bool raiseFloorFromLocalRecord(uint32_t ts) {
    const uint32_t ceiling = localRecordCeiling();
    if (ceiling == 0 || ts <= _floor || ts > ceiling || ts > MAX_PLAUSIBLE_EPOCH) return false;
    _floor = ts;
    return true;
  }
};
