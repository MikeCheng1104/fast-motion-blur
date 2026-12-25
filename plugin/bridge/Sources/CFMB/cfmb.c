// Gives SwiftPM a C target: it exposes include/fmb_bridge.h (the types fmb_image, fmb_format and fmb_status)
// to the Swift code, and holds the one hot loop of the flow cache's frame fingerprint.
#include "fmb_bridge.h"
#include "fmb_hash.h"
#include <string.h>

#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define FMB_NO_TSAN __attribute__((no_sanitize("thread")))
#endif
#endif
#ifndef FMB_NO_TSAN
#define FMB_NO_TSAN
#endif

static inline uint64_t rotl64(uint64_t x, int k) { return (x << k) | (x >> (64 - k)); }

FMB_NO_TSAN
void fmb_hash_row(const void* row, uint64_t words, uint64_t y, uint64_t* h1Out, uint64_t* h2Out) {
    const unsigned char* p = (const unsigned char*)row;
    uint64_t h1 = 0x243F6A8885A308D3ULL ^ y;
    uint64_t h2 = 0x13198A2E03707344ULL ^ y;
    for (uint64_t i = 0; i < words; i++) {
        uint64_t w;
        memcpy(&w, p + i * 8, 8);
        h1 = rotl64(h1 ^ w, 31) * 0x9E3779B97F4A7C15ULL;
        h2 = rotl64(h2 + w, 27) * 0xC2B2AE3D27D4EB4FULL;
    }
    *h1Out = h1;
    *h2Out = h2;
}
