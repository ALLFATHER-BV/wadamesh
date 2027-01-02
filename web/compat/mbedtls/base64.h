// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// mbedtls_base64_encode / _decode (web/compat/src/base64_host.cpp): same output, NUL and return codes.
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
#define MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL -0x002A
#define MBEDTLS_ERR_BASE64_INVALID_CHARACTER -0x002C
// dst gets the text and a NUL; *olen its length without the NUL. A dst too small writes
// nothing and sets *olen to the size needed, NUL included.
int mbedtls_base64_encode(unsigned char* dst, size_t dlen, size_t* olen,
                          const unsigned char* src, size_t slen);
// dst gets the bytes; *olen their count. A dst too small writes nothing and sets *olen to
// the size needed.
int mbedtls_base64_decode(unsigned char* dst, size_t dlen, size_t* olen,
                          const unsigned char* src, size_t slen);
#ifdef __cplusplus
}
#endif
