# SD library (vendored)

This is the Arduino-ESP32 2.0.17 `SD` library, copied unchanged from the framework
except for `src/sd_diskio.cpp`, where every change is marked `wadamesh`:

- `sdReadMany()` (#822): some cards fail multi-block reads (CMD18) on this bus while
  single-block reads (CMD17) work, so every file of two or more whole sectors read back
  as empty. A failed multi-block read is retried one sector at a time, and after three
  rescued reads in a row CMD18 is skipped until the card is mounted again. Found and
  patched by PaulTimmins.

PlatformIO takes a library in the project's `lib/` over the framework's library of the
same name, so every Arduino-ESP32 env picks this copy up. The ESP-IDF builds
(tanmatsu/, tdisplay_p4/, crowpanel_p4_101/) do not use it.
