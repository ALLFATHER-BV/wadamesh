// SPDX-License-Identifier: GPL-3.0-or-later
// mbedtls_base64_encode / _decode (compat/mbedtls/base64.h), as mbedTLS's: standard alphabet, padded.
#include "mbedtls/base64.h"
#include <stdint.h>

extern "C" int mbedtls_base64_encode(unsigned char* dst, size_t dlen, size_t* olen,
                                     const unsigned char* src, size_t slen) {
  static const char kAlpha[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  if (slen == 0) { *olen = 0; return 0; }
  size_t n = slen / 3 + (slen % 3 != 0);
  if (n > (SIZE_MAX - 1) / 4) { *olen = SIZE_MAX; return MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL; }
  n *= 4;
  if (!dst || dlen < n + 1) { *olen = n + 1; return MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL; }
  unsigned char* p = dst;
  size_t i = 0;
  for (; i + 3 <= slen; i += 3) {
    const uint32_t v = (uint32_t)src[i] << 16 | (uint32_t)src[i + 1] << 8 | src[i + 2];
    *p++ = kAlpha[(v >> 18) & 63]; *p++ = kAlpha[(v >> 12) & 63];
    *p++ = kAlpha[(v >> 6) & 63];  *p++ = kAlpha[v & 63];
  }
  if (i < slen) {
    const uint32_t v = (uint32_t)src[i] << 16 | (i + 1 < slen ? (uint32_t)src[i + 1] << 8 : 0);
    *p++ = kAlpha[(v >> 18) & 63]; *p++ = kAlpha[(v >> 12) & 63];
    *p++ = i + 1 < slen ? kAlpha[(v >> 6) & 63] : '=';
    *p++ = '=';
  }
  *olen = (size_t)(p - dst);
  *p = 0;
  return 0;
}

static int b64Value(unsigned char c) {
  if (c >= 'A' && c <= 'Z') return c - 'A';
  if (c >= 'a' && c <= 'z') return c - 'a' + 26;
  if (c >= '0' && c <= '9') return c - '0' + 52;
  if (c == '+') return 62;
  if (c == '/') return 63;
  return -1;
}

extern "C" int mbedtls_base64_decode(unsigned char* dst, size_t dlen, size_t* olen,
                                     const unsigned char* src, size_t slen) {
  // First pass: validate, count the significant characters (line breaks are skipped,
  // '=' only as the last one or two).
  size_t n = 0, pad = 0;
  for (size_t i = 0; i < slen; i++) {
    const unsigned char c = src[i];
    if (c == '\r' || c == '\n' || c == ' ') continue;
    if (c == '=') {
      if (++pad > 2) return MBEDTLS_ERR_BASE64_INVALID_CHARACTER;
    } else {
      if (pad || b64Value(c) < 0) return MBEDTLS_ERR_BASE64_INVALID_CHARACTER;
    }
    n++;
  }
  if (n == 0) { *olen = 0; return 0; }
  if (n % 4) return MBEDTLS_ERR_BASE64_INVALID_CHARACTER;
  const size_t need = n / 4 * 3 - pad;
  if (!dst || dlen < need) { *olen = need; return MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL; }
  uint32_t acc = 0;
  int bits = 0;
  size_t out = 0;
  for (size_t i = 0; i < slen; i++) {
    const int v = b64Value(src[i]);
    if (v < 0) continue;
    acc = acc << 6 | (uint32_t)v;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      dst[out++] = (unsigned char)(acc >> bits);
    }
  }
  *olen = out;
  return 0;
}
