// SPDX-License-Identifier: GPL-3.0-or-later
//
// meshpager_x2 board configuration: every pin and every value bring-up may have to
// change, in one place. The fixed GPIO numbers live in platformio.ini (as on the
// other boards); this header holds the TCA6424A expander map, which the build
// flags cannot express, plus the panel, radio and battery values.
//
// The map and the sequencing follow the vendor's own port (their numbering:
// expander pin = port * 8 + bit, 0..23). What is still unknown is listed at the
// bottom of this file and marked TODO(x2) where it is used.
#pragma once

#include <stdint.h>

// =============================================================================
//  TCA6424A I/O expander at 0x22 on I2C0 (SDA17/SCL18), /INT on GPIO2.
//  Pin = port * 8 + bit: P00..P07 = 0..7, P10..P17 = 8..15, P20..P27 = 16..23.
// =============================================================================
#define MPX2_XP_ADDR      0x22
#define MPX2_XP_INT_PIN   2
#define MPX2_XP_NONE      0xFF   // "not wired"

// Inputs. The keys are active low.
#define MPX2_XP_KEY_UP      0
#define MPX2_XP_KEY_DOWN    1
#define MPX2_XP_KEY_LEFT    2
#define MPX2_XP_KEY_RIGHT   3
#define MPX2_XP_KEY_CONFIRM 4
#define MPX2_XP_KEY_RETURN  5    // Return on the first revision; unconnected on V1.0 (below)
#define MPX2_XP_CHG_STAT    6    // charger STAT (open drain): LOW = charging; HIGH = full,
                                    // disabled or no USB; a 1 Hz blink = charge fault
#define MPX2_XP_SD_DET      7    // microSD card detect
#define MPX2_XP_IMU_INT1    10   // LSM6DSO INT1
// Outputs to the GNSS receiver's control pins.
#define MPX2_XP_GNSS_RTC_INT   8    // driven low
#define MPX2_XP_GNSS_SLEEP_INT 9    // driven high while the receiver runs
// Rails: outputs, HIGH = on.
#define MPX2_XP_SEN_EN      12   // sensor + codec rail (everything on I2C1)
#define MPX2_XP_SD_PWR      13   // microSD
#define MPX2_XP_LCD_PWR     14   // panel
#define MPX2_XP_GNSS_VRTC   15   // GNSS backup (RTC) domain, kept up for hot starts
#define MPX2_XP_GNSS_PWR    16   // GNSS main rail
#define MPX2_XP_BAT_ADC_EN  17   // battery divider onto GPIO1
#define MPX2_XP_PA_PWR      18   // speaker amplifier
// Power hold: HIGH keeps the unit on. It stays high through deep sleep too, so
// the board RTC keeps running; "power off" is a deep sleep the power key ends.
#define MPX2_XP_PWR_HOLD    20
// Resets, active low.
#define MPX2_XP_LCD_RST     21
#define MPX2_XP_LORA_RST    22
#define MPX2_XP_GNSS_RST    23
// USB power in (P23, input). TODO(x2): the level is assumed HIGH with USB in (it comes
// from VBUS); the boot log prints it, so one plug and unplug confirms it.
#define MPX2_XP_USB_IN      19
#define MPX2_USB_IN_PRESENT 1
// 11 is not used; nothing here ever drives it.

#define MPX2_RAIL_ON        1
#define MPX2_RST_ASSERTED   0
#define MPX2_KEY_PRESSED    0   // expander key inputs read low while held
// Card in reads LOW (100 k pull-up to the SD rail, so only valid with the SD rail on).
#define MPX2_SD_DET_PRESENT 0
#define MPX2_CHG_ACTIVE     0   // STAT level while charging

// GNSS reset: a MOSFET inverts this pin on the way to the receiver, so HIGH
// holds it in reset and LOW lets it run (bring-up: high 10 ms, then low).
#define MPX2_GNSS_RST_RUN   0

// Power key: GPIO9, ACTIVE HIGH, no pull-up (the board pulls it down).
#define MPX2_POWER_PRESSED  1

// =============================================================================
//  Front keys
// =============================================================================
enum MeshPagerX2NavKey : uint8_t {
  MPX2_NAV_NONE = 0,
  MPX2_NAV_UP,
  MPX2_NAV_DOWN,
  MPX2_NAV_LEFT,
  MPX2_NAV_RIGHT,
  MPX2_NAV_CONFIRM,
  MPX2_NAV_RETURN,
};

// Return (Back). Production boards (V1.0, as the public wiki and Meshtastic's
// seeed_meshpager_x2 env have it) wire it to GPIO0, active low, and leave P05
// unconnected: it is driven low then, so it neither floats nor reads as a key.
// The first revision had Return on P05; build with -D MPX2_RETURN_GPIO=-1 for it.
#ifndef MPX2_RETURN_GPIO
  #define MPX2_RETURN_GPIO 0
#endif

// Expander input -> logical key. The keys sit on port 0 and are read in one
// transaction (Return only on the first revision).
#if MPX2_RETURN_GPIO >= 0
#define MPX2_NAV_KEY_TABLE {                      \
    { MPX2_XP_KEY_UP,      MPX2_NAV_UP      }, \
    { MPX2_XP_KEY_DOWN,    MPX2_NAV_DOWN    }, \
    { MPX2_XP_KEY_LEFT,    MPX2_NAV_LEFT    }, \
    { MPX2_XP_KEY_RIGHT,   MPX2_NAV_RIGHT   }, \
    { MPX2_XP_KEY_CONFIRM, MPX2_NAV_CONFIRM }, \
  }
#else
#define MPX2_NAV_KEY_TABLE {                      \
    { MPX2_XP_KEY_UP,      MPX2_NAV_UP      }, \
    { MPX2_XP_KEY_DOWN,    MPX2_NAV_DOWN    }, \
    { MPX2_XP_KEY_LEFT,    MPX2_NAV_LEFT    }, \
    { MPX2_XP_KEY_RIGHT,   MPX2_NAV_RIGHT   }, \
    { MPX2_XP_KEY_CONFIRM, MPX2_NAV_CONFIRM }, \
    { MPX2_XP_KEY_RETURN,  MPX2_NAV_RETURN  }, \
  }
#endif

// =============================================================================
//  Display: ST7789 (P3 variant) on SPI2 / FSPI (CS10 DC13 MOSI11 SCK12, no
//  MISO), reset on expander 21, power on expander 14, backlight LEDC on GPIO46.
// =============================================================================
#define MPX2_TFT_WIDTH        240    // native (portrait) glass, offsets 0/0
#define MPX2_TFT_HEIGHT       320
#define MPX2_TFT_COL_OFFSET   0
#define MPX2_TFT_ROW_OFFSET   0
// Base rotation in Adafruit_GFX terms. The vendor runs the panel with LovyanGFX
// offset_rotation 1 (MADCTL MV|MX), which is Adafruit_ST7789 rotation 3, and
// gets a 320x240 landscape UI from it.
#define MPX2_TFT_ROTATION     3
#define MPX2_TFT_INVERT       1      // IPS glass: colour inversion on
// MADCTL colour order. 0 = RGB (Adafruit's default, and what the vendor's LVGL
// UI path uses). TODO(x2): verify. The vendor's other, non-LVGL UI path
// sets BGR; if red and blue come out swapped, set 1.
#define MPX2_TFT_BGR          0
#define MPX2_TFT_SPI_HZ       80000000   // GPIO10..12 are FSPI's IO_MUX pins
// Backlight: non-inverted PWM into the LED driver's EN/PWM pin (steady low =
// off). It runs at the UI's shared 20 kHz (out of hearing); the vendor's main
// UI uses 44 kHz. The vendor's default level is about 130/255.
#define MPX2_BL_ACTIVE_HIGH   1

// =============================================================================
//  LoRa: LR2021 on SPI3 / HSPI (SCK3 MOSI4 MISO5 NSS6), BUSY GPIO8,
//  IRQ on chip DIO8 -> GPIO7, reset on expander 22.
// =============================================================================
#define MPX2_LR2021_TCXO_VOLTAGE   3.0f   // TCXO supplied from DIO3
// RF switch on the chip's own DIO5 / DIO6, driven by the LR2021 per mode (table
// in target.cpp). Levels (DIO5, DIO6): STBY L,L  RX H,H  TX L,H  RX_HF L,H
// TX_HF H,H.
#define MPX2_LR2021_RFSW_DIO_A     RADIOLIB_LR2021_DIO5
#define MPX2_LR2021_RFSW_DIO_B     RADIOLIB_LR2021_DIO6

// =============================================================================
//  Battery: GPIO1 through a 1:2 divider that expander 17 switches in.
// =============================================================================
// 2.0 for the divider plus the vendor's +4.5 % correction of the ADC reading.
#define MPX2_BATT_ADC_MUL      2.09f
// The charger terminates at 4.4 V, so the cell is a high-voltage (LiHV) one: a
// 4.2 V curve would read "100 %" for the whole top fifth. APPROXIMATE LiHV curve
// under a light load (mV -> %, highest first), not a measurement of this pack;
// the UI interpolates linearly. Capacity is not known.
#define MPX2_BATT_CURVE {              \
    { 4360, 100 }, { 4230, 90 }, { 4130, 80 }, \
    { 4040, 70 },  { 3960, 60 }, { 3890, 50 }, \
    { 3840, 40 },  { 3800, 30 }, { 3760, 20 }, \
    { 3700, 10 },  { 3450, 0 },                \
  }
#define MPX2_BATT_FULL_MV      4360

// =============================================================================
//  I2C1 (SDA47/SCL48, powered by SEN_EN): ES8311 DAC 0x18, ES7243E ADC 0x14,
//  SHT4x 0x44, LSM6DSO, BMM350. I2S: MCLK38 BCK39 WS40 DOUT41 DIN42. The speaker
//  path (MeshPagerX2Audio) switches the amplifier rail (expander 18) on per sound.
//
//  I2C0 also carries the board RTC at 0x32 (interrupt on GPIO45). It is an
//  RX8900-class part with no driver in HardwareRtcClock, and the core's probe
//  at 0x32 assumes an RX8130CE, whose register map differs, so neither is used
//  and CAP_HARDWARE_RTC stays 0. The ESP32 clock survives "power off" anyway,
//  because PWR_HOLD keeps the chip powered through deep sleep.
// =============================================================================

// =============================================================================
//  Still unknown
// =============================================================================
//  - The battery's capacity and its own discharge curve (MPX2_BATT_CURVE is
//    an approximate LiHV curve).
//  - USB power detect: expander 23 sits on a VBUS divider + RC network with no
//    pull-down, so it is not a usable "USB in" signal; nothing reads it.
//  - Whether PPS reaches GPIO21 (from the block diagram only).
//  - Panel colour order (MPX2_TFT_BGR).
//  - GNSS standby: lowering SLEEP_INT alone is not a validated standby command;
//    "GPS off" cuts the main rail and keeps the backup rail instead.
//  - The upper 16 MB of the 32 MB flash: not validated, the table uses 16 MB.
//  - BMM350 address: 0x14 (shared with the ES7243E) or 0x15; the boot log
//    probes both.
//  - The board RTC (0x32) is RX8900-compatible for timekeeping (one-hot weekday,
//    VLF = reg 0x0E bit 1), but there is no driver for it yet.
//    probes both.
