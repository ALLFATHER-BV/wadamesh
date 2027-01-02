#pragma once
// microSD on the web board. In a browser there is no card (CAP_SD 0): begin() fails and
// every file operation finds nothing. Natively (host, wadamesh-zero, wadamesh-gtk) the
// card is a folder, wadaHostCardDir(): mounted on first use, never formatted or ejected
// (end() leaves it mounted, there is no raw sector access), sizes from its file system.
#include "arduino/FS.h"
typedef enum { CARD_NONE, CARD_MMC, CARD_SD, CARD_SDHC, CARD_UNKNOWN } sdcard_type_t;
class SPIClass;
namespace fs {
class SDFS : public FS {
public:
  SDFS();
  bool begin(uint8_t ssPin = 0, SPIClass* spi = nullptr, uint32_t frequency = 4000000,
             const char* mountpoint = "/sd", uint8_t max_files = 5, bool format_if_empty = false);
  bool begin(uint8_t ssPin, SPIClass& spi, uint32_t frequency = 4000000,
             const char* mountpoint = "/sd", uint8_t max_files = 5, bool format_if_empty = false) {
    return begin(ssPin, &spi, frequency, mountpoint, max_files, format_if_empty);   // arduino-esp32's signature
  }
  void end() {}
  sdcard_type_t cardType();
  uint64_t cardSize();
  size_t numSectors() { return (size_t)(cardSize() / 512); }
  size_t sectorSize() { return 512; }
  uint64_t totalBytes();
  uint64_t usedBytes();
  bool readRAW(uint8_t*, uint32_t) { return false; }
  bool writeRAW(uint8_t*, uint32_t) { return false; }
protected:
  uint8_t _pdrv = 0xFF;   // as arduino-esp32's SDFS (the UI reads it for f_mkfs/f_getfree); 0 once mounted
};
}
extern fs::SDFS SD;
