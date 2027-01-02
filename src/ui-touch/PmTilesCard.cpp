// SPDX-License-Identifier: GPL-3.0-or-later
#include "PmTilesCard.h"

#include "device_caps.h"

#include <cstring>

#if CAP_MAP_PMTILES && defined(WADA_WEB)

// The native web builds' card is a folder (web/compat/SD.h): the archive is a host
// file, read with pread (64-bit offsets, no shared file position, no stdio buffer
// to refill on every random-access tile read).
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cerrno>
#include <new>
#include <string>

#include "wada_host.h"

namespace PmTilesCard {

struct Archive {
  int fd;
  uint64_t size;
};

Archive* open(const char* fatfs_path) {
  if (!fatfs_path) return nullptr;
  const char* colon = strchr(fatfs_path, ':');   // "<drive>:<path on the card>"
  const char* rel = colon ? colon + 1 : fatfs_path;
  const std::string& root = wadaHostCardDir();
  if (root.empty() || rel[0] != '/') return nullptr;
  const int fd = ::open((root + rel).c_str(), O_RDONLY | O_CLOEXEC);
  if (fd < 0) return nullptr;
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) { ::close(fd); return nullptr; }
  Archive* archive = new (std::nothrow) Archive{ fd, static_cast<uint64_t>(st.st_size) };
  if (!archive) ::close(fd);
  return archive;
}

void close(Archive* archive) {
  if (!archive) return;
  ::close(archive->fd);
  delete archive;
}

uint64_t size(const Archive* archive) { return archive ? archive->size : 0; }

bool read(Archive* archive, uint64_t offset, uint8_t* dst, size_t length) {
  if (!archive || !dst) return false;
  if (offset > archive->size || length > archive->size - offset) return false;
  while (length > 0) {
    const ssize_t got = ::pread(archive->fd, dst, length, static_cast<off_t>(offset));
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) return false;
    dst += got;
    offset += static_cast<uint64_t>(got);
    length -= static_cast<size_t>(got);
  }
  return true;
}

}  // namespace PmTilesCard

#elif CAP_MAP_PMTILES

#include <new>

#include "ff.h"

namespace PmTilesCard {

struct Archive {
  FIL file;
};

// ff_memalloc: the board's FatFs allocator, so the FIL sector buffer lands
// where that board's sdkconfig wants FatFs buffers (some keep them out of PSRAM).
Archive* open(const char* fatfs_path) {
  if (!fatfs_path) return nullptr;
  void* memory = ff_memalloc(sizeof(Archive));
  if (!memory) return nullptr;
  Archive* archive = new (memory) Archive;
  if (f_open(&archive->file, fatfs_path, FA_READ) != FR_OK) {
    ff_memfree(memory);
    return nullptr;
  }
  return archive;
}

void close(Archive* archive) {
  if (!archive) return;
  f_close(&archive->file);
  ff_memfree(archive);
}

uint64_t size(const Archive* archive) {
  return archive ? static_cast<uint64_t>(f_size(&archive->file)) : 0;
}

bool read(Archive* archive, uint64_t offset, uint8_t* dst, size_t length) {
  if (!archive || !dst) return false;
  const uint64_t file_size = f_size(&archive->file);
  if (offset > file_size || length > file_size - offset) return false;
  if (f_lseek(&archive->file, static_cast<FSIZE_t>(offset)) != FR_OK) return false;
  while (length > 0) {
    UINT got = 0;
    if (f_read(&archive->file, dst, static_cast<UINT>(length), &got) != FR_OK || got == 0)
      return false;
    dst += got;
    length -= got;
  }
  return true;
}

}  // namespace PmTilesCard

#endif  // CAP_MAP_PMTILES (WADA_WEB: a folder; else FatFs)
