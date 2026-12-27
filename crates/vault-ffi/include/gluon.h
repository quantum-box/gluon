#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint8_t *_Nullable ptr;
    size_t len;
} GlBuf;

/// Runs one operation; the numbers and messages are listed in vault-service.
/// The request is only read during the call. Returns 0, or an error number and an empty `out`.
int32_t gl_call(uint64_t handle, uint32_t op, const uint8_t *_Nullable request, size_t request_len, GlBuf *_Nonnull out);

/// Wipes and frees a reply. Exactly once per reply.
void gl_buf_free(GlBuf buf);
