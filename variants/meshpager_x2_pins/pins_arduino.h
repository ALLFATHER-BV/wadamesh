// SPDX-License-Identifier: GPL-3.0-or-later
//
// meshpager_x2 framework pin map. Kept alone in its own folder, separate from
// variants/meshpager_x2/ (the board glue), for the same reason as the Pager's
// variants/lilygo_tlora_pager_pins/: PlatformIO's arduino-esp32 build compiles
// every source under <variants_dir>/<board.variant>/ as a framework library
// without our include paths, so this folder holds nothing but this header.
//
// Why the board needs its own map at all: the stock esp32s3 variant puts
// SDA/SCL on GPIO8/9, which on this board are the LoRa BUSY line and the power
// button. Any pin-less Wire.begin() would then grab those two pads.
#ifndef Pins_Arduino_h
#define Pins_Arduino_h

#include <stdint.h>

#define USB_VID 0x303A
#define USB_PID 0x1001
#define USB_MANUFACTURER "wadamesh"
#define USB_PRODUCT "wadamesh"

static const uint8_t LED_BUILTIN = 255;   // no status LED
#define BUILTIN_LED  LED_BUILTIN
#define LED_BUILTIN LED_BUILTIN

// UART0 is the GNSS (AG3335) on this board, not a console: the console is the
// native USB CDC.
static const uint8_t TX = 43;
static const uint8_t RX = 44;

// I2C bus A: TCA6424A expander (0x22) and the RTC. Bus B (sensors + audio
// codecs, SCL48/SDA47) is Wire1 and is brought up by the board when its rail is on.
static const uint8_t SDA = 17;
static const uint8_t SCL = 18;

// Default SPI pins = the display bus (no MISO on the panel; 13 is its DC line,
// so the default MISO points at the radio's MISO, which is on another host).
static const uint8_t SS   = 10;
static const uint8_t MOSI = 11;
static const uint8_t MISO = 5;
static const uint8_t SCK  = 12;

static const uint8_t A0 = 1;
static const uint8_t A1 = 2;
static const uint8_t A2 = 3;
static const uint8_t A3 = 4;
static const uint8_t A4 = 5;
static const uint8_t A5 = 6;
static const uint8_t A6 = 7;
static const uint8_t A7 = 8;
static const uint8_t A8 = 9;
static const uint8_t A9 = 10;
static const uint8_t A10 = 11;
static const uint8_t A11 = 12;
static const uint8_t A12 = 13;
static const uint8_t A13 = 14;
static const uint8_t A14 = 15;
static const uint8_t A15 = 16;
static const uint8_t A16 = 17;
static const uint8_t A17 = 18;
static const uint8_t A18 = 19;
static const uint8_t A19 = 20;

static const uint8_t T1 = 1;
static const uint8_t T2 = 2;
static const uint8_t T3 = 3;
static const uint8_t T4 = 4;
static const uint8_t T5 = 5;
static const uint8_t T6 = 6;
static const uint8_t T7 = 7;
static const uint8_t T8 = 8;
static const uint8_t T9 = 9;
static const uint8_t T10 = 10;
static const uint8_t T11 = 11;
static const uint8_t T12 = 12;
static const uint8_t T13 = 13;
static const uint8_t T14 = 14;

#endif /* Pins_Arduino_h */
