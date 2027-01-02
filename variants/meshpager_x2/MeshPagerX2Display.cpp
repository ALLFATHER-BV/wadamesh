// SPDX-License-Identifier: GPL-3.0-or-later
#include "MeshPagerX2Display.h"

// The GRAM of an ST7789 is 240x320; a smaller glass sits at an offset inside it.
static constexpr int kGramW = 240;
static constexpr int kGramH = 320;

// Logical size after the base rotation: odd rotations swap the axes.
static constexpr int kLogicalW = (MPX2_TFT_ROTATION & 1) ? MPX2_TFT_HEIGHT : MPX2_TFT_WIDTH;
static constexpr int kLogicalH = (MPX2_TFT_ROTATION & 1) ? MPX2_TFT_WIDTH : MPX2_TFT_HEIGHT;

static void backlight(bool on) {
  pinMode(PIN_TFT_LEDA_CTL, OUTPUT);
  digitalWrite(PIN_TFT_LEDA_CTL, (on == (bool)MPX2_BL_ACTIVE_HIGH) ? HIGH : LOW);
}

// ---- MeshPagerX2St7789 ------------------------------------------------------------------
void MeshPagerX2St7789::applyPanelTuning() {
  struct Cmd { uint8_t cmd; uint8_t len; uint8_t data[14]; };
  static const Cmd kTuning[] = {
    { 0xB2, 5,  { 0x0C, 0x0C, 0x00, 0x33, 0x33 } },   // porch control
    { 0xB7, 1,  { 0x56 } },                           // gate voltages
    { 0xBB, 1,  { 0x1D } },                           // VCOM
    { 0xC0, 1,  { 0x2C } },                           // LCM control
    { 0xC2, 1,  { 0x01 } },                           // VDV / VRH from the commands below
    { 0xC3, 1,  { 0x0F } },                           // VRH
    { 0xC6, 1,  { 0x0F } },                           // frame rate in normal mode (60 Hz)
    { 0xD0, 1,  { 0xA7 } },
    { 0xD0, 2,  { 0xA4, 0xA1 } },                     // power control 1
    { 0xD6, 1,  { 0xA1 } },
    { 0xE0, 14, { 0xF0, 0x02, 0x07, 0x05, 0x06, 0x14, 0x2F, 0x54, 0x46, 0x38, 0x13, 0x11, 0x2E, 0x35 } },
    { 0xE1, 14, { 0xF0, 0x08, 0x0C, 0x0C, 0x09, 0x05, 0x2F, 0x43, 0x46, 0x36, 0x10, 0x12, 0x2C, 0x32 } },
  };
  for (const Cmd& c : kTuning) sendCommand(c.cmd, c.data, c.len);
}

void MeshPagerX2St7789::setRotation(uint8_t m) {
  Adafruit_ST7789::setRotation(m);
#if MPX2_TFT_BGR
  // Same MADCTL as the library's for this rotation, with the BGR bit set.
  static const uint8_t kMadctl[4] = {
    ST77XX_MADCTL_MX | ST77XX_MADCTL_MY,
    ST77XX_MADCTL_MY | ST77XX_MADCTL_MV,
    0,
    ST77XX_MADCTL_MX | ST77XX_MADCTL_MV,
  };
  const uint8_t madctl = kMadctl[rotation & 3] | 0x08;
  sendCommand(ST77XX_MADCTL, &madctl, 1);
#endif
}

// ---- MeshPagerX2Display -----------------------------------------------------------------
MeshPagerX2Display::MeshPagerX2Display()
    : DisplayDriver(kLogicalW, kLogicalH),
      spi_(FSPI),
      tft_(&spi_, PIN_TFT_CS, PIN_TFT_DC, -1 /* reset is on the expander (21) */) {}

bool MeshPagerX2Display::begin() {
  if (on_) return true;
  spi_.begin(PIN_TFT_SCL, -1, PIN_TFT_SDA, PIN_TFT_CS);
  tft_.init(MPX2_TFT_WIDTH, MPX2_TFT_HEIGHT);
#if MPX2_TFT_COL_OFFSET || MPX2_TFT_ROW_OFFSET
  // Explicit offsets win over the library's "centred in 240x320" guess. The
  // second pair is the offset seen from the opposite edge (rotations 2 and 3).
  tft_.setOffsets(MPX2_TFT_COL_OFFSET, MPX2_TFT_ROW_OFFSET,
                  kGramW - MPX2_TFT_WIDTH - MPX2_TFT_COL_OFFSET,
                  kGramH - MPX2_TFT_HEIGHT - MPX2_TFT_ROW_OFFSET);
#endif
  tft_.applyPanelTuning();
  tft_.invertDisplay(MPX2_TFT_INVERT);
  tft_.setRotation(MPX2_TFT_ROTATION & 3);
  tft_.setSPISpeed(MPX2_TFT_SPI_HZ);
  setLogicalSize(tft_.width(), tft_.height());
  tft_.fillScreen(ST77XX_BLACK);
  tft_.setTextColor(ST77XX_WHITE);
  tft_.setTextSize(2);
  tft_.cp437(true);
  backlight(true);
  on_ = true;
  return true;
}

void MeshPagerX2Display::turnOn() { begin(); }

void MeshPagerX2Display::turnOff() {
  if (!on_) return;
  backlight(false);
  on_ = false;
}

void MeshPagerX2Display::panelSleep(bool sleep) {
  tft_.enableSleep(sleep);
}

void MeshPagerX2Display::clear() { tft_.fillScreen(ST77XX_BLACK); }

void MeshPagerX2Display::startFrame(ColorVal bkg) {
  tft_.fillScreen(bkg);
  tft_.setTextColor(color_ = UIColor::primary_txt);
  tft_.setTextSize(1);
  tft_.cp437(true);
}

void MeshPagerX2Display::setTextSize(int sz) { tft_.setTextSize(sz); }
void MeshPagerX2Display::setColor(ColorVal c) { tft_.setTextColor(color_ = c); }
void MeshPagerX2Display::setCursor(int x, int y) { tft_.setCursor(x, y); }
void MeshPagerX2Display::print(const char* str) { tft_.print(str); }
void MeshPagerX2Display::fillRect(int x, int y, int w, int h) { tft_.fillRect(x, y, w, h, color_); }
void MeshPagerX2Display::drawRect(int x, int y, int w, int h) { tft_.drawRect(x, y, w, h, color_); }

void MeshPagerX2Display::drawXbm(int x, int y, const uint8_t* bits, int w, int h) {
  const int bw = (w + 7) / 8;
  for (int j = 0; j < h; j++)
    for (int i = 0; i < w; i++)
      if (bits[j * bw + i / 8] & (0x80 >> (i & 7))) tft_.drawPixel(x + i, y + j, color_);
}

uint16_t MeshPagerX2Display::getTextWidth(const char* str) {
  int16_t x1, y1;
  uint16_t w, h;
  tft_.getTextBounds(str, 0, 0, &x1, &y1, &w, &h);
  return w;
}

void MeshPagerX2Display::writePixelsRGB565(int x, int y, int w, int h, const uint16_t* pixels) {
  if (!on_ || !pixels || w <= 0 || h <= 0) return;
  tft_.startWrite();
  tft_.setAddrWindow(x, y, w, h);
  tft_.writePixels(const_cast<uint16_t*>(pixels), (uint32_t)(w * h), true, false);
  tft_.endWrite();
}

void MeshPagerX2Display::setDisplayRotation(uint8_t r) {
  tft_.setRotation((uint8_t)((r + MPX2_TFT_ROTATION) & 3));
  setLogicalSize(tft_.width(), tft_.height());
}
