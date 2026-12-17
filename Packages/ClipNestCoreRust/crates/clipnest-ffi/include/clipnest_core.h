#ifndef CLIPNEST_CORE_H
#define CLIPNEST_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t *ptr;
    size_t len;
} CnByteBuf;

void cn_free_buf(CnByteBuf buf);

int32_t cn_pbkdf2_v1(
    const uint8_t *pass_ptr,
    size_t pass_len,
    uint8_t *out32
);

int32_t cn_argon2id_v2(
    const uint8_t *pass_ptr,
    size_t pass_len,
    const uint8_t *salt_ptr,
    size_t salt_len,
    uint32_t m_kib,
    uint32_t t_cost,
    uint32_t p_lanes,
    uint8_t *out32
);

int32_t cn_derive_subkeys(
    const uint8_t *master32,
    uint8_t *enc32,
    uint8_t *blob32,
    uint8_t *lan_psk32,
    uint8_t *room_auth_hex64,
    uint8_t *room_id_hex48,
    uint8_t *lan_tag_hex12,
    uint8_t *fingerprint8
);

int32_t cn_aes_gcm_seal(
    const uint8_t *key32,
    const uint8_t *nonce12_or_null,
    const uint8_t *pt,
    size_t pt_len,
    const uint8_t *aad,
    size_t aad_len,
    CnByteBuf *out_buf
);

int32_t cn_aes_gcm_open(
    const uint8_t *key32,
    const uint8_t *combined,
    size_t combined_len,
    const uint8_t *aad,
    size_t aad_len,
    CnByteBuf *out_buf
);

int32_t cn_compute_content_hash(
    const uint8_t *kind,
    size_t kind_len,
    const uint8_t *text_or_null,
    size_t text_len,
    const uint8_t *payload_or_null,
    size_t payload_len,
    uint8_t *out_hex64
);

int32_t cn_classify_text(
    const uint8_t *text,
    size_t text_len,
    CnByteBuf *out_json
);

uint32_t cn_classify_fast(
    const uint8_t *text,
    size_t text_len
);

int32_t cn_is_excluded_secret(
    const uint8_t *text,
    size_t text_len
);

int32_t cn_core_version(void);

#ifdef __cplusplus
}
#endif

#endif /* CLIPNEST_CORE_H */
