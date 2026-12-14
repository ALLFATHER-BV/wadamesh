#include <Arduino.h>
#include "target.h"
#include <helpers/HardwareRtcClock.h>

TDeckBoard board;

#if defined(P_LORA_SCLK)
  static SPIClass spi;
  RADIO_CLASS radio = new Module(P_LORA_NSS, P_LORA_DIO_1, P_LORA_RESET, P_LORA_BUSY, spi);
#else
  RADIO_CLASS radio = new Module(P_LORA_NSS, P_LORA_DIO_1, P_LORA_RESET, P_LORA_BUSY);
#endif

TargetRadioWrapper radio_driver(radio, board);

SPIClass* tdeckSharedSPI() {
#if defined(P_LORA_SCLK)
  return &spi;     // already begun (SCLK/MISO/MOSI) by radio.std_init
#else
  return nullptr;
#endif
}

ESP32RTCClock fallback_clock;
// The T-Deck ships with no battery-backed clock, but a DS3231 module on the I2C
// bus is a common self-fit (#378). The adapter is transparent when nothing is
// there: reads come from the software clock and writes stop at it, so a board
// without the module behaves exactly as before.
HardwareRtcClock     hw_rtc(fallback_clock);
ClockFloorRTC        rtc_clock(hw_rtc);
// Wadamesh's provider for its UART probe: T-Deck Plus receivers talk 38400 or 9600
// depending on the unit, so the speed is found while the user has not picked one in
// Settings (CAP_GPS_BAUD_FIND). No enable or reset line on this board; the ESP
// receives on PIN_GPS_TX (the core's naming).
WadaNmeaLocationProvider gps(Serial1, &rtc_clock, -1 /*reset*/, -1 /*enable*/,
                             PIN_GPS_TX, PIN_GPS_RX, GPS_BAUD_RATE, true /*keep_choice*/);
EnvironmentSensorManager sensors(gps);

#ifdef DISPLAY_CLASS
  DISPLAY_CLASS display;
  MomentaryButton user_btn(PIN_USER_BTN, 1000, true);
#endif

#define PIN_TOUCH_SDA 18
#define PIN_TOUCH_SCL 8

bool radio_init() {
  fallback_clock.begin();
  // The T-Deck Plus receiver (u-blox MIA-M10Q) rests in software standby, as on the
  // T-LoRa Pager, instead of with its GNSS engine stopped. A stopped engine can go on
  // sending empty sentences, so a start lost after the boot-time stop left it "talking at
  // 38400" without ever getting a fix (#778). Standby is silent and wakes on any byte we
  // send, which the provider keeps doing until sentences flow. Receivers that do not
  // speak UBX ignore it. Runs before sensors.begin(), whose GPS detect ends in a stop().
  gps.setUbxStandby(true);

  // I2C bus recovery: if a peripheral is mid-byte and holding SDA low, clock SCL
  // up to 9 times so it can finish, then leave the lines idle-high.
  pinMode(PIN_TOUCH_SCL, OUTPUT);
  digitalWrite(PIN_TOUCH_SCL, HIGH);
  pinMode(PIN_TOUCH_SDA, INPUT_PULLUP);
  for (int i = 0; i < 9 && digitalRead(PIN_TOUCH_SDA) == LOW; ++i) {
    digitalWrite(PIN_TOUCH_SCL, LOW);  delayMicroseconds(6);
    digitalWrite(PIN_TOUCH_SCL, HIGH); delayMicroseconds(6);
  }

  // Force a clean re-route onto 18/8. ESP32 Arduino's Wire was already begun on
  // DEFAULT pins in ESP32Board::begin(); a second begin() with new pins does not
  // always re-assign them, so end() first guarantees the pins actually move.
  Wire.end();
  Wire.begin(PIN_TOUCH_SDA, PIN_TOUCH_SCL);
  // A DS3231 fitted to this bus, if there is one. This is NOT the generic
  // address probe the comment below warns about: it is a declared chip type at
  // its own address with a positive identity proof, and a bus with nothing at
  // 0x68 simply logs and carries on. CAP_HARDWARE_RTC stays 0 for the board,
  // since the module is an aftermarket addition rather than something a T-Deck
  // has, which keeps the cold-boot network time sync on offer for everyone else.
  hw_rtc.begin(Wire, HardwareRtcClock::Chip::DS3231);
  rtc_clock.noteHardwareClock(hw_rtc.present());
  if (hw_rtc.adopted()) rtc_clock.noteHardwareTime();
  // NO generic rtc_clock.begin(Wire) here (issue #383). This board has no declared
  // battery-backed clock, and the call was doubly wrong: it ran BEFORE the bus
  // was even begun, so "the probe found nothing" was never evidence of anything.
  // A board either drives a documented chip through HardwareRtcClock (see the
  // Pager and the M9) or has none — "the generic probe happened to be quiet" is
  // not a capability test. CAP_HARDWARE_RTC is 0 here, which is what makes the
  // opt-in cold-boot network time sync worth offering on this board.

#if defined(P_LORA_SCLK)
  return radio.std_init(&spi);
#else
  return radio.std_init();
#endif
}

// Second chance for a DS3231 the radio_init() probe missed (#378). That probe
// runs only a few hundred ms after TDeckBoard::begin() switched on the
// peripheral rail that feeds the keyboard, the touch controller and the bus
// pull-ups, and before anything has talked on the bus. The touch driver later
// re-asserts the rail, lets it settle, recovers the lines and finds its own
// devices, so once it is up the bus is known to work. The UI calls this right
// after that succeeds, from the main loop and before the touch poll task starts.
// One address probe on a T-Deck without the module, then nothing.
void tdeckRtcLateProbe() {
  static bool s_done = false;
  if (s_done) return;
  s_done = true;
  // Found at boot (adopted or not), or 0x68 is some other chip: nothing to retry.
  if (hw_rtc.present() || hw_rtc.status() != HardwareRtcClock::Status::Absent) return;

  // A time that is already current this boot must not be replaced by the
  // chip's reading; the chip is then only probed, and written from it below.
  const bool current = rtc_clock.timeIsCurrent();
  Serial.println("[rtc] DS3231 not found at boot; probing again now that the I2C bus is up");
  hw_rtc.begin(Wire, HardwareRtcClock::Chip::DS3231, !current);
  if (!hw_rtc.present()) return;
  rtc_clock.noteHardwareClock(true);
  if (!current) {
    if (hw_rtc.adopted()) rtc_clock.noteHardwareTime();
  } else if (rtc_clock.source() == ClockFloorRTC::ClockSource::ExternalSync) {
    // Same contract as any external sync: write it through to the chip.
    hw_rtc.setCurrentTime(rtc_clock.getCurrentTime());
  }
}

mesh::LocalIdentity radio_new_identity() {
  RadioNoiseListener rng(radio);
  return mesh::LocalIdentity(&rng); // create new random identity
}
