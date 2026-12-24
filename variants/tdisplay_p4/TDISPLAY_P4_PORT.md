# LilyGo T-Display P4 — wadamesh port tracker

A phone-class ESP32-P4 + ESP32-C6 handheld with an SX1262 or LR2021. Essentially a **touchscreen
Tanmatsu**, so we reuse the Tanmatsu P4/IDF/esp-hosted foundation (approach A: standalone IDF app
in `tdisplay_p4/`, sharing the Tanmatsu's ESP-IDF 5.5.1 via symlink). Full pinout + rationale:
memory `tdisplay-p4-port`. Device confirmed: ESP32-P4, 16 MB flash, MAC 30:ed:a0:e1:c2:a7,
flashes over the right-side USB (USB-Serial-JTAG). LoRa region = EU 868.

## Pinout (from LilyGo `components/private_library/t_display_p4_config.h`)
- **SX1262 / LR2021** SPI SCLK=2/MOSI=3/MISO=4, CS=24, BUSY=6 (raw GPIO); both use
  **RST=XL9535-IO16, DIO1=XL9535-IO17**. LR2021 uses internal DIO11 for IRQ, DIO6/7/8/10 for
  its RF paths, and a 3.3 V TCXO, matching LilyGo's V1 driver.
- **XL9535 I2C expander** on I2C_1 (SDA=7/SCL=8, INT=GPIO5): power rails, C6-EN(IO14), SD-EN(IO15),
  SCREEN_RST(IO2), TOUCH_RST(IO3)/INT(IO4), radio RST(IO16)/DIO1(IO17), RF-switch VCTL(IO1), GPS-WAKE
- **Display** two SKUs (LilyGo branches [rm69a10]/[hi8561]): RM69A10 AMOLED MIPI-DSI 568×1232, or
  HI8561 TFT-LCD MIPI-DSI 540×1168 — both portrait, reset via XL9535 IO2. Build-time select (below).
- **Touch** per-SKU on I2C_1 (7/8), RST/INT via XL9535: AMOLED = Goodix GT9895 (0x5D); LCD = HI8561
  integrated TDDI touch (0x68)
- **C6** esp-hosted over SDIO_2 (CLK18/CMD19/D0-3=14-17); **SD** SD_MMC on SDIO_1 slot 0 (43/44/39-42)
- **GPS** L76K UART: ESP RX=22 / TX=23. **RTC** PCF8563, **gauge** BQ27220 on I2C_1
- **IMU** (V1) TDK ICM-20948 @0x68, or on some units QMI8658 @0x6A, on IIC_2 (SDA=20/SCL=21, the
  `P4_I2C1_AUDIO` route of Wire1, shared with the ES8311 codec and AW86224 haptic); INT on XL9535
  IO7 (unused, polled instead). Never probe 0x68 on I2C_1: that is the HI8561 touch. Axis mapping
  to the panel is not yet measured (see Auto-rotate below).

## Scaffold state (DONE)
- `tdisplay_p4/` created; `esp-idf`,`esp-idf-tools` + components `meshcore/ardlibs/lvgl/esp_hosted`
  + `sdkconfigs/{general,wadamesh}` symlinked to `../tanmatsu/`
- `build.sh` (DEVICE=tdisplay_p4, target esp32p4, standalone), `CMakeLists.txt`
- `main/CMakeLists.txt` — the full board WADA_DEFS (SX1262/LR2021, RM69A10, HI8561, XL9535 IOs)
- `components/wadamesh_app/CMakeLists.txt` — builds `src/` + `variants/tdisplay_p4/`, no badge-bsp
- `sdkconfigs/tdisplay_p4` (P4/PSRAM/DSI/esp-hosted-SDIO_2), `partition_tables/tdisplay_p4_16M.csv`

## Remaining Phase 1 — bring-up (empirical, needs the device; do in this order)
1. ✅ DONE `variants/tdisplay_p4/Xl9535.{h,cpp}` — I2C GPIO-expander driver + `powerOnSequence()` (rails →
   C6/SD enable → release screen/touch resets). Uses Arduino Wire on 7/8. Power-seq delays TUNE on-device.
2. `RM69A10Display.{h,cpp}` — MIPI-DSI panel. Recipe (from LilyGo t_display_p4_driver.cpp + config):
   - `esp_ldo_acquire_channel(chan_id=3, voltage_mv=2500)` powers the P4 DSI PHY (do BEFORE the DSI bus).
   - `esp_lcd_new_dsi_bus` (bus_id 0, **lanes=2**, lane_bit_rate ~**1000 Mbps** [confirm]) → `esp_lcd_new_panel_io_dbi`
     (8/8 cmd/param) → `esp_lcd_dpi_panel_config_t`: **dpi_clk=60MHz, RGB565(16bpp), 568×1232**,
     **HSYNC=50 HBP=150 HFP=50 / VSYNC=40 VBP=120 VFP=80**, num_fbs=1, use_dma2d=true.
   - RM69A10 vendor init: port LilyGo `rm69a10_driver.cpp` as an `esp_lcd_new_panel_rm69a10(io,&dev,&panel)`
     vendor driver (reset_gpio=-1 — reset is via XL9535 IO2, done in powerOnSequence). Then reset/init/disp_on.
   - Subclass `DisplayDriver(568,1232)`; `writePixelsRGB565(x,y,w,h,px)` → `esp_lcd_panel_draw_bitmap(panel,
     x,y,x+w,y+h,px)` (EXCLUSIVE end coords — see TanmatsuDisplay). This is UITask's lvglFlush target.
2b. ✅ DONE `esp_lcd_rm69a10.{cpp,h}` (LilyGo's vendor panel driver, ported verbatim) +
   `RM69A10Display.{h,cpp}` (the DSI bring-up recipe above → DisplayDriver + writePixelsRGB565).
3. ✅ DONE `target.{h,cpp}` — `TDisplayP4Board : ESP32Board` (antenna switch via XL9535),
   raw SX1262/LR2021 Module (RST/DIO1=RADIOLIB_NC), `radio_init()` = `xl9535.radioReset()` + `radio.std_init(&spi)`,
   RM69A10 `display`, PCF8563 RTC on Wire. `tdisplay_p4_compat.h` (adcAttachPin shim) copied.
4. ✅ DONE `src/ui-touch/device_caps.h` — `HAS_TDISPLAY_P4` block (CAP_TOUCH/SD/GPS/FILESYSTEM/LARGE=1;
   web browser via the 32MB/#else path).

### Build integration DONE (bring-up commit — decisions worth remembering)
- **RadioLib is a P4-local IDF component** (`tdisplay_p4/components/RadioLib/`, v7.7.1 copied from the
  S3 libdep). Its CMake keeps the Arduino HAL and forces `RADIOLIB_BUILD_ARDUINO` + `RADIOLIB_GODMODE=1`
  + `RADIOLIB_STATIC_ONLY=1` **PUBLIC** (matches the S3 platformio flags; GODMODE is what lets the core's
  radio wrappers reach protected RadioLib internals). NOT added to the shared `ardlibs` — the
  Tanmatsu stays RadioLib-free.
- **P4 has its OWN meshcore component** (no longer a symlink to the Tanmatsu's): `core/` is symlinked to
  share the vendored source, but the P4 CMakeLists does NOT exclude `helpers/radiolib/` (compiles
  `RadioLibWrappers.cpp` — the buffered-RX `radioAcquire/rxQueueEnable/rxQueueSuspend` that MyMesh calls
  unconditionally) and `REQUIRES RadioLib`. The Tanmatsu's vendored core was pre-beta_34 and missing those;
  synced `RadioLibWrappers.{h,cpp}` from the S3 core (only 2 files differed; safe — Tanmatsu uses the bridge).
- **`CAP_SD=0`** for the P4 (device_caps.h). CAP_SD means "Arduino `SD` on shared SPI" (T-Deck/M9/R8); the
  P4's SD_MMC is the DataStore backend + exposed via CAP_FILESYSTEM like the Tanmatsu's FFat. This compiles
  out the whole Arduino-`SD`/`CARD_NONE`/`fmSdTryMount` UI cluster. SD_MMC file-browser = later, via the FS path.
- **P4 folded into the Tanmatsu's P4/IDF special-cases**: MQTT no-op bridge (no PubSubClient over esp-hosted),
  `soc/rtc_cntl_reg.h` + RTC force-download guarded off (S3-only reg), `feedLoopWDT` no-op shim. Msg-LED
  settings row re-gated to HAS_TANMATSU (it lived under CAP_LARGE_SCREEN; P4 is the 1st other large board).
- **HI8561 touch (`Hi8561Touch.cpp`) = display-first**: full gesture state machine (shared w/ CHSC6x/FT5x06)
  but `hi8561ReadPoint()` returns no-touch until the report format is verified on-device (documented skeleton
  inside). Boots + renders; taps come after pixels are confirmed (avoids phantom-press UI lockups).

### 🎉 FIRST BOOT — 2026-07-14 (image built + flashed; app runs)
Build links (app 2.9 MB, 27% free in the 4 MB slot) and flashes over the right-side USB
(`./build.sh flash -p <port>`; MAC 30:ed:a0:e1:c2:a7 confirms the board vs the Tanmatsu). `app_main`
runs: 32 MB PSRAM found, ESP-IDF 5.5.1. Two HW-integration issues seen on the serial + their fixes:
- **MIPI-DSI underrun** (`lcd.dsi.dpi: can't fetch data from external memory fast enough`): PSRAM was
  running at **20 MHz** — HEX-PSRAM @ 200 MHz on the P4 needs `CONFIG_IDF_EXPERIMENTAL_FEATURES=y`
  alongside `SPIRAM_SPEED_200M` (without it Kconfig silently drops to 20 MHz, starving the DPI). FIXED
  in the sdkconfig fragment (matches the Tanmatsu). ⟶ re-flash to confirm pixels.
- **esp-hosted C6 reboot loop** (`transport: Init event not received within timeout, Resetting myself`
  → full reboot ~10 s): the C6 isn't answering over SDIO yet. Added
  `CONFIG_ESP_HOSTED_HOST_RESTART_NO_COMMUNICATION_WITH_SLAVE=n` so the host stays up (UI + LoRa work;
  Wi-Fi/BLE stay down) instead of rebooting. The C6 SDIO pins (CLK18/CMD19/D0-3=14-17) + XL9535 power/
  enable/reset timing still need on-device verification — that's the next hardware task after pixels.

### 🖥️ DISPLAY WORKING — 2026-07-14 (the RM69A10 AMOLED emits + the wadamesh UI renders)
The panel came up only after matching the **pelgraine/Meck-P4** `screen_lvgl` reference EXACTLY (my
config matched LilyGo's config.h — pin map, 568×1232, DSI timing, init array — but the *bring-up
sequence* was wrong). The non-obvious, must-keep recipe (all in Xl9535.cpp + RM69A10Display.cpp):
- **DSI-PHY LDO = channel 3 @ 1830 mV** (NOT the "standard" 2500 mV — 2500 left it dark).
- **Power rails are power-CYCLED, not just set high**: VCCA→LOW; 5V HIGH/LOW/HIGH; 3V3 LOW/HIGH/LOW;
  200 ms between each; final states VCCA=LOW, 5V=HIGH, 3V3=LOW.
- **SCREEN_RST = HIGH→LOW→HIGH, 200 ms each, AFTER the LDO but BEFORE the DSI bus** (reset_gpio_num=-1;
  driven via the XL9535 inside RM69A10Display::begin, not powerOnSequence).
- **Brightness is a runtime write**: the init array's `0x51` is a placeholder (=0); send DCS `0x51=0xFF`
  via `esp_lcd_panel_io_tx_param` after `disp_on` (Meck ramps set_rm69a10_brightness()).
- LVGL flush → writePixelsRGB565 → esp_lcd_panel_draw_bitmap works (UI text renders clean).
Reference (working): github.com/pelgraine/Meck-P4 `main/examples/screen_lvgl/main.cpp`. LilyGo source:
github.com/Xinyuan-LilyGO/T-Display-P4 `components/private_library/{t_display_p4_config.h,
rm69a10_driver.cpp,t_display_p4_driver.cpp}`.
- ⚠️ OPEN: the tall 568×1232 portrait UI needs layout work — the wizard (designed for other aspect
  ratios) fills only the top; the rest showed the stale framebuffer. Also re-verify LoRa still works
  after the rail-state change (3V3 ends LOW).

### STILL TODO (needs the device — write→build→flash→iterate)
5. `Hi8561Touch.{h,cpp}` — I2C touch → the touch-UI indev (mirror RakTapV2Touch); RST/INT via XL9535.
   Can stub first (display-only boot), add after pixels work. Pull LilyGo `hi8561_touch.cpp` for the read proto.
6. `tdisplay_p4/main/main.cpp` — standalone `app_main` (model on tanmatsu/main/main.cpp, strip AppFS/badge-bsp):
   Serial.begin → `xl9535.begin()` + `powerOnSequence()` → `display.begin()` → esp-hosted C6 connect →
   `radio_init()` → placement-new the_mesh in PSRAM → storage (SD_MMC/FFat) → `ui_task` + companion → LVGL loop.
7. UITask.cpp threading: the display extern (line ~139: add `#elif defined(HAS_TDISPLAY_P4) extern RM69A10Display display;`)
   + the SD/`fmSdTryMount`/touch guards get `|| defined(HAS_TDISPLAY_P4)` (mirror the R8 pass); touch indev wiring.
8. `./build.sh build` → fix (P4/IDF-specific) → flash → **first-boot-on-screen**. Then P2 radio, P3 Wi-Fi/SD/GPS,
   P4 the 568×1232 portrait UI layout.

## Build matrix

| Target | Panel | Radio | Command | Hardware status |
|---|---|---|---|---|
| `tdisplay_p4` | AMOLED | SX1262 | `./build.sh build` | Tested |
| `tdisplay_p4_lr2021` | AMOLED | LR2021 | `WADA_P4_LR2021=1 ./build.sh build` | Compile-tested only |
| `tdisplay_p4_lcd` | TFT-LCD | SX1262 | `WADA_P4_LCD=1 ./build.sh build` | Compile-tested only |
| `tdisplay_p4_lcd_lr2021` | TFT-LCD | LR2021 | `WADA_P4_LCD=1 WADA_P4_LR2021=1 ./build.sh build` | Compile-tested only |

Each combination has an isolated directory under `tdisplay_p4/build/`. Flash with the same selectors,
for example `WADA_P4_LR2021=1 ./build.sh flash -p /dev/cu.usbmodem<P4>`.

## TFT-LCD SKU (HI8561) — second panel variant (DONE, needs on-device verify)
The T-Display P4 ships in two panels; LilyGo branches its own firmware `[rm69a10]` (AMOLED) vs
`[hi8561]` (TFT-LCD). Each panel/radio combination has a separate build directory so the proven
AMOLED/SX1262 build is never reused. **Select the LCD at build time:** `WADA_P4_LCD=1 ./build.sh build`.
- **Display** `HI8561Display.{h,cpp}` — mirrors `RM69A10Display` line-for-line; only the vendor panel
  driver (`esp_lcd_new_panel_hi8561`), the resolution (**540×1168**) and the DPI timing (**48 MHz**,
  `hbp40/hpw20/hfp20 · vbp12/vpw2/vfp200`) differ. Same P4 DSI bring-up, same **1.83 V** DSI-PHY LDO
  (a deprecated LilyGo P4 bin notes "changed MIPI voltage domain to 1.8V"), same XL9535 IO2 reset.
  Backlight: the TFT-LCD has a **real LED backlight on GPIO 51**, driven by LEDC PWM
  (`kBacklightGpio`/`LEDC_CHANNEL_0` in `HI8561Display.cpp`, in the tree since ~beta_53) —
  **not** panel-internal. `setBrightness()` drives the PWM and additionally sends DCS 0x51
  (harmless where the panel ignores it). Only the AMOLED (RM69A10, self-emissive) uses DCS
  0x51 alone. (An earlier revision of this note claimed no-GPIO/DCS-only — that was wrong;
  flagged by bmorcelli in #242.)
- **Touch** the HI8561 is a TDDI (touch+display in one): its **integrated touch at I2C 0x68** (NOT the
  AMOLED's GT9895) — added as the `HAS_TDP4_LCD` path in `Hi8561Touch.cpp`. Indirect ERAM-pointer
  protocol ported from LilyGo `cpp_bus_driver/hi8561_touch.cpp` (GPL-3.0): read the touch-info start
  address out of ERAM once, then poll finger 1 (`{0xF3,addr(BE32),0x03}` → x/y big-endian).
- **Vendored** `esp_lcd_hi8561.{h,cpp}` = Espressif's Apache-2.0 driver (from Waveshare-ESP32-components),
  copied verbatim (`.c`→`.cpp` for our `variants/*.cpp` glob) — same provenance/pattern as `esp_lcd_rm69a10`.
- **Wiring** `main/CMakeLists.txt` `WADA_P4_LCD` block sets `DISPLAY_CLASS=HI8561Display`,
  `SCREEN_WIDTH/HEIGHT=540/1168`, `HAS_TDP4_LCD=1`; UITask picks the include/extern + LVGL res (270×584).
- **On-device verify (no LCD device in-house):** (1) screen lights + renders; (2) touch registers and
  is aligned — if offset, the HI8561 native touch grid ≠ 540×1168; read raw coords via the Map "Tile
  debug"/touch-debug overlay (`heltecV4CapTouchGetRaw`) and adjust `HI8561_NATIVE_W/H` + the /2 scale.

## Software restarts, landscape touch and the landscape Cmdr screen (needs on-device verify)
- **Every software restart is a full system reset.** `esp_restart()` on the P4 is a CPU reset that
  leaves the MIPI-DSI host half-configured, so the display came back dark after any setting that
  reboots (theme, rotation, language, remote mode, OTA) until a second, manual reboot.
  `tdisplayP4InstallFullRestart()` (`target.cpp`, called first thing in `app_main`) registers a
  shutdown handler that arms the RTC watchdog with `RESET_SYSTEM` instead — the same fix as
  camillia-mt's P4 port. Those restarts then report `ESP_RST_WDT`, so an `RTC_NOINIT` marker
  records that they were deliberate and `tdisplayP4ResetReason()` / `bootResetReason()` (UITask)
  report them as `ESP_RST_SW`: the "restarted after a crash" prompt and Settings > About do not
  call every reboot a crash.
- **Landscape touch.** Landscape is LVGL *software* rotation, and LVGL 8 rotates pointer input on a
  rotated display itself (`indev_pointer_proc`). The touch driver also maps points to landscape
  (its swipe detection and the direct readers need that), so `lvglTouchRead` hands LVGL the point
  back in the portrait panel frame. Without it every tap was rotated twice — (X, Y) arrived at
  (615 − Y, X) in ROT_90 — and nav-bar taps never reached a tab button while swipes still worked.
  Keyed on `s_ui_rotation`, so the chat keyboard's rotate trick on a portrait UI is unaffected.
- **Landscape Cmdr (home) screen** follows the Wio Tracker L2's layout: status lines and the TX/RX
  chart on the left, sized to the measured tab height and clear of a right-hand column of Advert /
  Terminal / Apps / Control (6-px gaps, each 22–46 px tall). The info card is portrait-only; its
  eight rows do not fit the 284-px-tall landscape screen.

## Accelerometer auto-rotate (#968, needs on-device verify)
- **Driver** `P4Imu.{h,cpp}`: probes ICM-20948 (WHO_AM_I 0xEA) then QMI8658 (0x05) on Wire1's
  20/21 route, accelerometer only (±2 g, gyro and magnetometer off). Every transaction goes through
  `p4I2c1Acquire(P4_I2C1_AUDIO, 8 ms)`; a busy bus skips the sample instead of blocking the UI.
  Probed once, 5 s after boot; asleep whenever auto-rotate is off or suspended.
- **Setting** Settings > Display > Layout > **Auto-rotate** (Off / Flip only / All sides), raw pref
  `auto_rot` (in backup/restore), default Off, shown only when an IMU answered. Picking an
  Orientation by hand turns it off.
- **Behaviour** (`p4AutoRotateTick`, UITask, 5 Hz): low-pass filter, skip samples more than 0.25 g
  off 1 g (moving) or lying flat (|out-of-screen| > 0.75 g); keep the current orientation until
  60° from its centre, accept a new one within 30°, held 0.6 s (half turn) / 1.5 s (aspect change),
  never within 1 s of a touch. A half turn is applied live (`p4ApplyUiRotationLive`: LVGL rotation,
  `s_lvgl_base_rot`, touch point map and swipe axes), not saved. In Full, portrait ↔ landscape shows
  a 5 s cancellable restart countdown; Cancel snoozes until the device is back in its aspect for 2 s.
  At boot the saved orientation's other half turn is used if the device is already held that way.
- **Suspended** with the screen off or locked, in remote mode, while the on-screen keyboard is up
  (its ROT key owns rotation) and while the keyboard expansion is attached.
- **Axis mapping** (#988): the first guess (+X right, +Y up) was a quarter turn out on a beta_112
  AMOLED unit (portrait read as landscape, so Full offered the wrong aspect and Flip only never
  fired). Now `P4_IMU_SWAP_XY 1` alone (panel right = +Y, up = +X): the part reads mirrored, as
  if mounted facing the back. Measured on the unit: up = −X left portrait upside down, right = −Y
  left landscape upside down. Every `[AUTOROT]` log line (boot pick, live turn, restart offer)
  carries the raw vector.
- **To verify:** which IMU production V1 units carry, and the sensor → panel axis mapping. Build with
  `-DP4_IMU_DEBUG=1` to log the raw vector each second, hold the device in all four orientations,
  then set `P4_IMU_SWAP_XY` / `P4_IMU_FLIP_X` / `P4_IMU_FLIP_Y` (UITask) so upright portrait reads
  panel up ≈ +1 g and the right edge on top reads right ≈ +1 g. Check on both panel SKUs.
