// esp_rom_crc32_le for the web/host builds: the crash-report export (#99) writes a gzip
// trailer with it. Same polynomial and chaining as the chip ROM (zlib's crc32()).
#pragma once
#include <stdint.h>
static inline uint32_t esp_rom_crc32_le(uint32_t crc, const uint8_t* buf, uint32_t len) {
  crc = ~crc;
  while (len--) {
    crc ^= *buf++;
    for (int k = 0; k < 8; k++) crc = (crc >> 1) ^ (0xEDB88320u & (0u - (crc & 1u)));
  }
  return ~crc;
}
