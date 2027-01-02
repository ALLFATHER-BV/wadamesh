// SPDX-License-Identifier: GPL-3.0-or-later
// mbedtls_gcm subset (compat/mbedtls/gcm.h): AES-256-GCM encrypt on rweather/Crypto.
#include "mbedtls/gcm.h"
// Crypto is compiled without ESP32 (web/CMakeLists.txt, wada_thirdparty: its portable
// classes); this file is compiled with the app, which defines it. AES.h swaps in the
// ESP32's hardware AES under it, so the headers must see what the objects were built with.
#undef ESP32
#include <AES.h>
#include <GCM.h>
#include <new>

using Gcm256 = GCM<AES256>;

extern "C" {
void mbedtls_gcm_init(mbedtls_gcm_context* ctx) { if (ctx) ctx->impl = nullptr; }

int mbedtls_gcm_setkey(mbedtls_gcm_context* ctx, mbedtls_cipher_id_t cipher,
                       const unsigned char* key, unsigned int keybits) {
  if (!ctx || !key || cipher != MBEDTLS_CIPHER_ID_AES || keybits != 256) return MBEDTLS_ERR_GCM_BAD_INPUT;
  if (!ctx->impl) ctx->impl = new (std::nothrow) Gcm256();
  Gcm256* g = (Gcm256*)ctx->impl;
  return g && g->setKey(key, 32) ? 0 : MBEDTLS_ERR_GCM_BAD_INPUT;
}

int mbedtls_gcm_crypt_and_tag(mbedtls_gcm_context* ctx, int mode, size_t length,
                              const unsigned char* iv, size_t iv_len,
                              const unsigned char* add, size_t add_len,
                              const unsigned char* input, unsigned char* output,
                              size_t tag_len, unsigned char* tag) {
  Gcm256* g = ctx ? (Gcm256*)ctx->impl : nullptr;
  if (!g || mode != MBEDTLS_GCM_ENCRYPT || !iv || !iv_len || (add_len && !add) ||
      (length && (!input || !output)) || tag_len < 4 || tag_len > 16 || !tag)
    return MBEDTLS_ERR_GCM_BAD_INPUT;
  if (!g->setIV(iv, iv_len)) return MBEDTLS_ERR_GCM_BAD_INPUT;
  if (add_len) g->addAuthData(add, add_len);
  if (length) g->encrypt(output, input, length);
  g->computeTag(tag, tag_len);
  return 0;
}

void mbedtls_gcm_free(mbedtls_gcm_context* ctx) {
  if (!ctx) return;
  if (ctx->impl) {
    ((Gcm256*)ctx->impl)->clear();   // the key schedule does not outlive the context
    delete (Gcm256*)ctx->impl;
  }
  ctx->impl = nullptr;
}
}
