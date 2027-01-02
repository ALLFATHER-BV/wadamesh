// SPDX-License-Identifier: GPL-3.0-or-later
#include <Arduino.h>
#include <driver/gpio.h>
#include "MeshPagerX2Board.h"

#ifndef PIN_MPX2_POWER_BTN
  #define PIN_MPX2_POWER_BTN 9
#endif
#ifndef PIN_MPX2_BAT_ADC
  #define PIN_MPX2_BAT_ADC 1
#endif
#ifndef PIN_MPX2_I2C_B_SDA
  #define PIN_MPX2_I2C_B_SDA 47
#endif
#ifndef PIN_MPX2_I2C_B_SCL
  #define PIN_MPX2_I2C_B_SCL 48
#endif

extern MeshPagerX2Board board;

// ---- I2C bus recovery ---------------------------------------------------------------
// After a warm reset a slave (the codec on I2C1 in particular) can be left
// mid-byte, holding SDA low. The Wire driver then fails its first transfers and
// the peripheral can keep raising interrupts. Clock SCL until the slave lets
// go of SDA (at most 9 clocks: one byte plus ACK), then send a STOP, before the
// Wire driver takes the pins. On a cold boot SDA is already high and this costs
// a few microseconds.
static void freeI2cBus(uint8_t sda, uint8_t scl) {
  pinMode(sda, INPUT_PULLUP);
  digitalWrite(scl, HIGH);
  pinMode(scl, OUTPUT_OPEN_DRAIN);
  delayMicroseconds(5);
  for (int i = 0; i < 9 && digitalRead(sda) == LOW; ++i) {
    digitalWrite(scl, LOW);
    delayMicroseconds(5);
    digitalWrite(scl, HIGH);
    delayMicroseconds(5);
  }
  // STOP: SDA low -> high while SCL is high.
  digitalWrite(sda, LOW);
  pinMode(sda, OUTPUT_OPEN_DRAIN);
  delayMicroseconds(5);
  digitalWrite(sda, HIGH);
  delayMicroseconds(5);
  pinMode(scl, INPUT);
  pinMode(sda, INPUT);
}

// ---- Early power hold ------------------------------------------------------------
// The power key only powers the board while it is held; after that PWR_HOLD has
// to be high or the unit switches off. setup() starts with a USB console delay
// and the AES self-test, so the hold goes here instead: the framework calls
// initVariant() at the end of initArduino(), before setup().
bool MeshPagerX2Board::earlyPowerHold() {
  if (early_hold_ok_) return true;

  // powerOff() held the backlight low through deep sleep. Keep it low (the
  // panel shows nothing until it is initialised) and let go of the hold.
  digitalWrite(PIN_TFT_LEDA_CTL, MPX2_BL_ACTIVE_HIGH ? LOW : HIGH);
  pinMode(PIN_TFT_LEDA_CTL, OUTPUT);
  gpio_hold_dis((gpio_num_t)PIN_TFT_LEDA_CTL);

  // The power key was an RTC wake input in deep sleep; make it a plain input
  // again (active high, the board pulls it down, so no internal pull).
  if (esp_reset_reason() == ESP_RST_DEEPSLEEP) rtc_gpio_deinit((gpio_num_t)PIN_MPX2_POWER_BTN);
  pinMode(PIN_MPX2_POWER_BTN, INPUT);

  // 1. Free both buses, then start I2C0 (expander + RTC). 100 kHz, as the
  //    vendor runs it.
  freeI2cBus(SDA, SCL);
  freeI2cBus(PIN_MPX2_I2C_B_SDA, PIN_MPX2_I2C_B_SCL);
  Wire.begin(SDA, SCL, 100000);

  // 2. Adopt the expander's live registers (it survives a CPU reset and is
  //    still driving PWR_HOLD and the rails), then hold the power on. output()
  //    writes the level before the direction, so the pin never glitches low.
  if (!xp_.begin(Wire, MPX2_XP_ADDR)) return false;
  early_hold_ok_ = xp_.output(MPX2_XP_PWR_HOLD, true);
  return early_hold_ok_;
}

extern "C" void initVariant() {
  board.earlyPowerHold();
}

// ---- Bring-up ---------------------------------------------------------------------
bool MeshPagerX2Board::rail(uint8_t pin, bool on) {
  if (pin == MPX2_XP_NONE) return true;
  return xp_.output(pin, on ? MPX2_RAIL_ON : !MPX2_RAIL_ON);
}

void MeshPagerX2Board::begin() {
  ESP32Board::begin();   // Wire on I2C0 is already running (initVariant); this keeps it

  // Power-off held the radio select HIGH through deep sleep (a falling edge
  // would wake the chip). Let go of it before anything drives the pin.
  gpio_hold_dis((gpio_num_t)P_LORA_NSS);
  gpio_deep_sleep_hold_dis();

  // Park both SPI selects before any bus traffic: the radio and the panel are
  // on separate SPI hosts, but a floating select still lets a chip listen.
  digitalWrite(P_LORA_NSS, HIGH);
  pinMode(P_LORA_NSS, OUTPUT);
  digitalWrite(PIN_TFT_CS, HIGH);
  pinMode(PIN_TFT_CS, OUTPUT);
  pinMode(MPX2_XP_INT_PIN, INPUT_PULLUP);   // TCA6424A /INT is open drain

  // Steps 1-2 normally ran in initVariant(); try again if the expander did not
  // answer that early.
  const bool early = early_hold_ok_;
  const bool xp_ok = earlyPowerHold();
  Serial.printf("[BOOT] tca6424a %s (power hold %s)\n", xp_ok ? "ok" : "PROBE FAILED",
                early ? "early" : (xp_ok ? "late" : "missed"));
  if (!xp_ok) {
    // Every rail and reset is behind this chip. Without it there is no panel,
    // radio or GNSS; say so on the console and let main.cpp report the radio.
    return;
  }

  // 3. Inputs: the six keys, the power key, card detect, IMU INT1.
  static const uint8_t kInputs[] = {
    MPX2_XP_KEY_UP, MPX2_XP_KEY_DOWN, MPX2_XP_KEY_LEFT, MPX2_XP_KEY_RIGHT,
    MPX2_XP_KEY_CONFIRM, MPX2_XP_CHG_STAT, MPX2_XP_SD_DET, MPX2_XP_IMU_INT1,
    MPX2_XP_USB_IN,
  };
  for (uint8_t p : kInputs) xp_.input(p);
#if MPX2_RETURN_GPIO >= 0
  xp_.output(MPX2_XP_KEY_RETURN, 0);   // unconnected on V1.0: driven low, never floating
  pinMode(MPX2_RETURN_GPIO, INPUT_PULLUP);
#else
  xp_.input(MPX2_XP_KEY_RETURN);
#endif
  // First-boot checks (TODO(x2) items): USB in and the charger, and Return idle (1).
  uint32_t in_bits = 0;
  if (xp_.readAll(&in_bits))
    Serial.printf("[BOOT] x2 inputs 0x%06lX: usb_in=%d chg_stat=%d keys=0x%02lX return=%d\n",
                  (unsigned long)in_bits, (int)((in_bits >> MPX2_XP_USB_IN) & 1u),
                  (int)((in_bits >> MPX2_XP_CHG_STAT) & 1u), (unsigned long)(in_bits & 0x1Fu),
#if MPX2_RETURN_GPIO >= 0
                  digitalRead(MPX2_RETURN_GPIO)
#else
                  (int)((in_bits >> MPX2_XP_KEY_RETURN) & 1u)
#endif
                  );

  // 4. Rails, staggered against inrush. The vendor also switches the amp rail
  //    on here; with no audio driver it stays off (same 10 ms slot kept).
  rail(MPX2_XP_BAT_ADC_EN, true);  delay(10);
  rail(MPX2_XP_SEN_EN, true);      delay(10);
  rail(MPX2_XP_SD_PWR, true);      delay(100);
  rail(MPX2_XP_PA_PWR, false);     delay(10);
  xp_.output(MPX2_XP_LORA_RST, !MPX2_RST_ASSERTED);

  // 5. Panel: power, reset pulse, then the 120 ms the controller needs before
  //    it takes commands.
  rail(MPX2_XP_LCD_PWR, true);     delay(20);
  xp_.output(MPX2_XP_LCD_RST, MPX2_RST_ASSERTED);  delay(20);
  xp_.write(MPX2_XP_LCD_RST, !MPX2_RST_ASSERTED);  delay(120);

  // 6. LoRa reset pulse.
  resetRadio();

  // 7. GNSS.
  gnssPowerUp();

  // I2C1 (sensors and the audio codecs, on SEN_EN, which is up since step 4).
  // Probed for the boot log only: no driver uses it yet.
  Wire1.begin(PIN_MPX2_I2C_B_SDA, PIN_MPX2_I2C_B_SCL, 400000);
  Wire1.setTimeOut(20);
  static const struct { uint8_t addr; const char* name; } kBusB[] = {
    { 0x44, "sht4x" },   { 0x6A, "lsm6dso" }, { 0x6B, "lsm6dso" },
    { 0x14, "es7243e/bmm350" }, { 0x15, "bmm350" }, { 0x18, "es8311" },
    { 0x77, "spa06" },
  };
  for (const auto& d : kBusB) {
    Wire1.beginTransmission(d.addr);
    Serial.printf("[BOOT] i2c1 %s @0x%02X %s\n", d.name, d.addr,
                  Wire1.endTransmission() == 0 ? "ok" : "absent");
  }

  if (esp_reset_reason() == ESP_RST_DEEPSLEEP) {
    const uint64_t wake = esp_sleep_get_ext1_wakeup_status();
    if (wake & (1ULL << P_LORA_DIO_1)) startup_reason = BD_STARTUP_RX_PACKET;
    rtc_gpio_hold_dis((gpio_num_t)P_LORA_NSS);
    rtc_gpio_deinit((gpio_num_t)P_LORA_DIO_1);
  }
}

// ---- Rails and resets -------------------------------------------------------------
bool MeshPagerX2Board::resetRadio() {
  if (!xp_.write(MPX2_XP_LORA_RST, MPX2_RST_ASSERTED)) return false;
  delay(10);
  const bool ok = xp_.write(MPX2_XP_LORA_RST, !MPX2_RST_ASSERTED);
  delay(10);
  return ok;
}

// Vendor GNSS sequence: main rail, backup rail, reset pulse (high 10 ms, then
// the running level, see MPX2_GNSS_RST_RUN), SLEEP_INT high, RTC_INT low.
bool MeshPagerX2Board::gnssPowerUp() {
  if (!xp_.ok()) return false;
  bool ok = rail(MPX2_XP_GNSS_PWR, true);                          delay(10);
  ok = rail(MPX2_XP_GNSS_VRTC, true) && ok;                        delay(10);
  ok = xp_.output(MPX2_XP_GNSS_RST, !MPX2_GNSS_RST_RUN) && ok;  delay(10);
  ok = xp_.write(MPX2_XP_GNSS_RST, MPX2_GNSS_RST_RUN) && ok;    delay(10);
  ok = xp_.output(MPX2_XP_GNSS_SLEEP_INT, true) && ok;             delay(10);
  ok = xp_.output(MPX2_XP_GNSS_RTC_INT, false) && ok;
  gps_on_ = ok;
  return ok;
}

// Logic line low first so it cannot back-power the receiver, then the main
// rail. The backup rail stays up so the receiver can hot-start.
bool MeshPagerX2Board::gnssPowerDown() {
  if (!xp_.ok()) return false;
  bool ok = xp_.write(MPX2_XP_GNSS_SLEEP_INT, false);
  ok = rail(MPX2_XP_GNSS_PWR, false) && ok;
  if (ok) gps_on_ = false;
  return ok;
}

// The UART is the provider's to release (MeshPagerX2Gps), so the ESP32 does not
// feed the unpowered module.
bool MeshPagerX2Board::setGpsPower(bool on) { return on ? gnssPowerUp() : gnssPowerDown(); }

bool MeshPagerX2Board::setSdPower(bool on) { return rail(MPX2_XP_SD_PWR, on); }

bool MeshPagerX2Board::sdCardPresent() {
  const int v = xp_.read(MPX2_XP_SD_DET);
  if (v < 0) return true;
  return v == MPX2_SD_DET_PRESENT;
}

bool MeshPagerX2Board::setAmpPower(bool on) { return rail(MPX2_XP_PA_PWR, on); }

// Charger STAT, cached for a second (the status bar asks often). A charge fault
// blinks the line at 1 Hz, so it may read either way; unknown reads as not charging.
bool MeshPagerX2Board::charging() {
  const uint32_t now = millis();
  if (chg_ms_ == 0 || now - chg_ms_ >= 1000) {
    const int v = xp_.read(MPX2_XP_CHG_STAT);
    chg_ = (v >= 0) && v == MPX2_CHG_ACTIVE;
    chg_ms_ = now ? now : 1;
  }
  return chg_;
}

int MeshPagerX2Board::usbIn() {
  const uint32_t now = millis();
  if (usb_ms_ == 0 || now - usb_ms_ >= 1000) {
    const int v = xp_.read(MPX2_XP_USB_IN);
    usb_ = v < 0 ? -1 : (v == MPX2_USB_IN_PRESENT ? 1 : 0);
    usb_ms_ = now ? now : 1;
  }
  return usb_;
}

// ---- Battery ------------------------------------------------------------------------
uint16_t MeshPagerX2Board::getBattMilliVolts() {
  // The status bar asks several times a second; a pack moves slowly. One
  // reading serves every caller for 2 s. The divider stays switched in (step 4),
  // as the vendor runs it: their +4.5 % correction was taken that way.
  const uint32_t now = millis();
  if (batt_ms_ && now - batt_ms_ < 2000) return batt_mv_;
  batt_ms_ = now ? now : 1;
  analogReadResolution(12);
  uint32_t sum = 0;
  for (int i = 0; i < 8; ++i) sum += analogReadMilliVolts(PIN_MPX2_BAT_ADC);
  batt_mv_ = (uint16_t)((float)(sum / 8) * MPX2_BATT_ADC_MUL);
  return batt_mv_;
}

// ---- Sleep and power off -------------------------------------------------------------
// Vendor shutdown order: the logic lines that could back-power a chip go low
// first, then the rails, panel / GNSS / SD / amp / sensors / battery divider.
// PWR_HOLD stays high (the RTC keeps time) and so does the GNSS backup rail (hot
// start after the wake).
void MeshPagerX2Board::shutdownPeripherals() {
  if (!xp_.ok()) return;
  auto put = [this](uint8_t pin, bool level) {
    for (int attempt = 0; attempt < 3; ++attempt) {
      if (xp_.write(pin, level)) return;
      delay(2);
    }
  };
  put(MPX2_XP_LCD_RST, MPX2_RST_ASSERTED);
  put(MPX2_XP_GNSS_SLEEP_INT, false);
  put(MPX2_XP_LCD_PWR,     !MPX2_RAIL_ON);
  put(MPX2_XP_GNSS_PWR,    !MPX2_RAIL_ON);
  put(MPX2_XP_SD_PWR,      !MPX2_RAIL_ON);
  put(MPX2_XP_PA_PWR,      !MPX2_RAIL_ON);
  put(MPX2_XP_SEN_EN,      !MPX2_RAIL_ON);
  put(MPX2_XP_BAT_ADC_EN,  !MPX2_RAIL_ON);
  gps_on_ = false;
}

static void backlightOffHeld() {
  ledcDetachPin(PIN_TFT_LEDA_CTL);   // the UI dims it with LEDC
  digitalWrite(PIN_TFT_LEDA_CTL, MPX2_BL_ACTIVE_HIGH ? LOW : HIGH);
  pinMode(PIN_TFT_LEDA_CTL, OUTPUT);
  gpio_hold_en((gpio_num_t)PIN_TFT_LEDA_CTL);   // released in earlyPowerHold()
}

void MeshPagerX2Board::enterDeepSleep(uint32_t secs, int pin_wake_btn) {
  esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_PERIPH, ESP_PD_OPTION_ON);
  rtc_gpio_set_direction((gpio_num_t)P_LORA_DIO_1, RTC_GPIO_MODE_INPUT_ONLY);
  rtc_gpio_pulldown_en((gpio_num_t)P_LORA_DIO_1);
  rtc_gpio_hold_en((gpio_num_t)P_LORA_NSS);
  // Both wake sources are active high, so one ext1 ANY_HIGH mask covers them.
  uint64_t mask = 1ULL << P_LORA_DIO_1;
  if (pin_wake_btn >= 0) mask |= 1ULL << pin_wake_btn;
  esp_sleep_enable_ext1_wakeup(mask, ESP_EXT1_WAKEUP_ANY_HIGH);
  if (secs > 0) esp_sleep_enable_timer_wakeup((uint64_t)secs * 1000000ULL);
  esp_deep_sleep_start();
}

void MeshPagerX2Board::powerOff() {
  // Dark first, so it reads as "off" even while the key is still held.
  backlightOffHeld();
  // The wake is ext1 ANY_HIGH on the power key, so a key still held when the
  // chip goes to sleep would wake it at once: wait for the release.
  const uint32_t t0 = millis();
  while (digitalRead(PIN_MPX2_POWER_BTN) == MPX2_POWER_PRESSED && millis() - t0 < 10000) delay(10);
  delay(30);   // let the contact settle

  shutdownPeripherals();

  // The radio sleeps (radio_driver.powerOff() ran first); a falling edge on its
  // select would wake it, so hold the select high. Released in begin().
  digitalWrite(P_LORA_NSS, HIGH);
  gpio_hold_en((gpio_num_t)P_LORA_NSS);
  gpio_deep_sleep_hold_en();

  // Park both buses: with the sensor rail down, a driven or pulled-up line
  // would feed its chips through their protection diodes.
  Wire1.end();
  pinMode(PIN_MPX2_I2C_B_SDA, ANALOG);
  pinMode(PIN_MPX2_I2C_B_SCL, ANALOG);
  Wire.end();
  pinMode(SDA, ANALOG);
  pinMode(SCL, ANALOG);

  // Woken by the power key only: a packet must not turn a switched-off unit on.
  esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_ALL);
  esp_sleep_enable_ext1_wakeup(1ULL << PIN_MPX2_POWER_BTN, ESP_EXT1_WAKEUP_ANY_HIGH);
  esp_deep_sleep_start();
}
