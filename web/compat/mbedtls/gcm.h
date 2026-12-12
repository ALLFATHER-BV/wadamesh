// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// The mbedtls_gcm subset wada uses (the MQTT bridge seals its payloads: AES-256,
// one-shot encrypt), on rweather/Crypto's GCM<AES256> (web/compat/src/gcm_host.cpp).
// Same return codes; other key sizes, ciphers and decrypt are refused as bad input.
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef enum { MBEDTLS_CIPHER_ID_NONE = 0, MBEDTLS_CIPHER_ID_NULL, MBEDTLS_CIPHER_ID_AES } mbedtls_cipher_id_t;
#define MBEDTLS_GCM_DECRYPT 0
#define MBEDTLS_GCM_ENCRYPT 1
#define MBEDTLS_ERR_GCM_AUTH_FAILED -0x0012
#define MBEDTLS_ERR_GCM_BAD_INPUT   -0x0014
typedef struct mbedtls_gcm_context { void* impl; } mbedtls_gcm_context;
void mbedtls_gcm_init(mbedtls_gcm_context* ctx);
int mbedtls_gcm_setkey(mbedtls_gcm_context* ctx, mbedtls_cipher_id_t cipher,
                       const unsigned char* key, unsigned int keybits);
int mbedtls_gcm_crypt_and_tag(mbedtls_gcm_context* ctx, int mode, size_t length,
                              const unsigned char* iv, size_t iv_len,
                              const unsigned char* add, size_t add_len,
                              const unsigned char* input, unsigned char* output,
                              size_t tag_len, unsigned char* tag);
void mbedtls_gcm_free(mbedtls_gcm_context* ctx);
#ifdef __cplusplus
}
#endif
