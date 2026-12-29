#pragma once

#include <stddef.h>
#include <stdint.h>
#include <string.h>

namespace WebFileTransferProtocol {

inline uint32_t crc32Update(uint32_t crc, const uint8_t* data, size_t len) {
  for (size_t i = 0; i < len; ++i) {
    crc ^= data[i];
    for (int bit = 0; bit < 8; ++bit)
      crc = (crc >> 1) ^ (0xEDB88320u & (0u - (crc & 1u)));
  }
  return crc;
}

inline uint32_t readLe32(const uint8_t* data) {
  return static_cast<uint32_t>(data[0]) |
         (static_cast<uint32_t>(data[1]) << 8) |
         (static_cast<uint32_t>(data[2]) << 16) |
         (static_cast<uint32_t>(data[3]) << 24);
}

inline bool parseHex32(const char* text, uint32_t* value) {
  if (!text || !value || strlen(text) != 8) return false;
  uint32_t out = 0;
  for (int i = 0; i < 8; ++i) {
    const char c = text[i];
    uint8_t nibble;
    if (c >= '0' && c <= '9') nibble = static_cast<uint8_t>(c - '0');
    else if (c >= 'a' && c <= 'f') nibble = static_cast<uint8_t>(c - 'a' + 10);
    else if (c >= 'A' && c <= 'F') nibble = static_cast<uint8_t>(c - 'A' + 10);
    else return false;
    out = (out << 4) | nibble;
  }
  *value = out;
  return true;
}

inline bool fileNameValid(const char* name) {
  if (!name || !name[0] || name[0] == '.' || strlen(name) > 64) return false;
  const size_t len = strlen(name);
  if (len >= 5 && strcmp(name + len - 5, ".part") == 0) return false;
  for (size_t i = 0; i < len; ++i) {
    const char c = name[i];
    const bool valid = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                       (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
    if (!valid) return false;
  }
  return true;
}

struct MapTilePath {
  uint8_t zoom;
  uint32_t x;
  uint32_t y;
};

inline bool parseDecimalSegment(const char* begin, const char* end, uint32_t* value) {
  if (!begin || !end || !value || begin >= end) return false;
  uint32_t out = 0;
  for (const char* cursor = begin; cursor < end; ++cursor) {
    if (*cursor < '0' || *cursor > '9') return false;
    const uint32_t digit = static_cast<uint32_t>(*cursor - '0');
    if (out > (UINT32_MAX - digit) / 10u) return false;
    out = out * 10u + digit;
  }
  *value = out;
  return true;
}

inline bool mapTilePathValid(const char* path, MapTilePath* parsed = nullptr) {
  if (!path || !path[0] || strlen(path) > 48) return false;
  const char* first_slash = strchr(path, '/');
  if (!first_slash) return false;
  const char* second_slash = strchr(first_slash + 1, '/');
  if (!second_slash || strchr(second_slash + 1, '/')) return false;
  const char* extension = strrchr(second_slash + 1, '.');
  if (!extension || (strcmp(extension, ".png") != 0 && strcmp(extension, ".PNG") != 0))
    return false;

  uint32_t zoom = 0, x = 0, y = 0;
  if (!parseDecimalSegment(path, first_slash, &zoom) ||
      !parseDecimalSegment(first_slash + 1, second_slash, &x) ||
      !parseDecimalSegment(second_slash + 1, extension, &y) ||
      zoom < 3 || zoom > 19) return false;
  const uint32_t span = 1u << zoom;
  if (x >= span || y >= span) return false;
  if (parsed) {
    parsed->zoom = static_cast<uint8_t>(zoom);
    parsed->x = x;
    parsed->y = y;
  }
  return true;
}

inline bool pngSignatureValid(const uint8_t* data, size_t len) {
  static const uint8_t signature[] = { 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };
  return data && len >= sizeof signature && memcmp(data, signature, sizeof signature) == 0;
}

inline bool firmwareExportName(const char* name) {
  if (!fileNameValid(name)) return false;
  if (strcmp(name, "wadamesh-crash.elf") == 0 ||
      strcmp(name, "wadamesh-crash.elf.txt") == 0 ||
      strcmp(name, "wadamesh-crash.elf.gz") == 0 ||
      strcmp(name, "wadamesh-crash.elf.gz.txt") == 0) return true;
  const size_t len = strlen(name);
  return len > 14 && strncmp(name, "meshcore-", 9) == 0 &&
         strcmp(name + len - 5, ".json") == 0;
}

inline bool readablePath(const char* path) {
  if (!path) return false;
  const char* leaf = nullptr;
  if (strncmp(path, "/screenshots/", 13) == 0) leaf = path + 13;
  else if (strncmp(path, "/transfer/", 10) == 0) leaf = path + 10;
  else if (path[0] == '/' && strchr(path + 1, '/') == nullptr &&
           firmwareExportName(path + 1)) leaf = path + 1;
  else return false;
  return fileNameValid(leaf) && strchr(leaf, '/') == nullptr;
}

}  // namespace WebFileTransferProtocol