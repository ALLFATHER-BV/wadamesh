// SPDX-License-Identifier: GPL-3.0-or-later
//
// meshpager_x2 SPI TFT: ST7789 (P3 variant), 240x320 glass run as a 320x240
// landscape panel. Same public shape as the core's ST7789LCDDisplay (the UI
// talks to it through writePixelsRGB565 / setDisplayRotation); the panel values
// are MeshPagerX2Config.h defines. The panel has its own SPI host (FSPI); the radio
// is on HSPI.
//
// Reset (expander 21) and panel power (expander 14) are sequenced by
// MeshPagerX2Board::begin(); this class owns the backlight (GPIO46) until the UI
// takes it over for PWM dimming.
#pragma once

#include <Arduino.h>
#include <SPI.h>
#include <Adafruit_GFX.h>
#include <Adafruit_ST7789.h>
#include <helpers/ui/DisplayDriver.h>
#include "MeshPagerX2Config.h"

// Adafruit_ST7789 with the GRAM offsets settable (they are protected members),
// the P3 glass's panel tuning, and an optional BGR colour order.
class MeshPagerX2St7789 : public Adafruit_ST7789 {
public:
  MeshPagerX2St7789(SPIClass* spi, int8_t cs, int8_t dc, int8_t rst) : Adafruit_ST7789(spi, cs, dc, rst) {}
  void setOffsets(uint8_t col, uint8_t row, uint8_t col2, uint8_t row2) {
    _colstart = col; _rowstart = row; _colstart2 = col2; _rowstart2 = row2;
  }
  // Porch, gate and VCOM voltages, power control and gamma for the P3 glass.
  // Adafruit's generic ST7789 init leaves these at the controller defaults.
  void applyPanelTuning();
  void setRotation(uint8_t m) override;
};

class MeshPagerX2Display : public DisplayDriver {
  SPIClass spi_;
  MeshPagerX2St7789 tft_;
  bool on_ = false;
  uint16_t color_ = 0xFFFF;

public:
  MeshPagerX2Display();

  bool begin();
  bool isOn() override { return on_; }
  void turnOn() override;
  void turnOff() override;
  void clear() override;
  void startFrame(ColorVal bkg = UIColor::window_bkg) override;
  void setTextSize(int sz) override;
  void setColor(ColorVal c) override;
  void setCursor(int x, int y) override;
  void print(const char* str) override;
  void fillRect(int x, int y, int w, int h) override;
  void drawRect(int x, int y, int w, int h) override;
  void drawXbm(int x, int y, const uint8_t* bits, int w, int h) override;
  uint16_t getTextWidth(const char* str) override;
  void endFrame() override {}

  void writePixelsRGB565(int x, int y, int w, int h, const uint16_t* pixels);
  // UI rotation 0..3 relative to the upright landscape panel (MPX2_TFT_ROTATION).
  void setDisplayRotation(uint8_t r);
  // Panel sleep (SLPIN / SLPOUT) for screen-off, keeps GRAM.
  void panelSleep(bool sleep);
};
