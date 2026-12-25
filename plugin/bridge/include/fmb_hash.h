#ifndef FMB_HASH_H
#define FMB_HASH_H

#include <stdint.h>

// Row hash of the flow cache's frame fingerprint (see FrameConvert.fingerprint in the Swift bridge).
// words 8-byte words at row (any alignment), seeds h1 = 0x243F6A8885A308D3 ^ y, h2 = 0x13198A2E03707344 ^ y;
// per word w: h1 = rotl(h1 ^ w, 31) * 0x9E3779B97F4A7C15, h2 = rotl(h2 + w, 27) * 0xC2B2AE3D27D4EB4F (mod 2^64).
// Not exported from the plugin bundle. It reads a private converted frame and shares nothing, so it is
// excluded from the thread sanitizer's instrumentation: with the loop written in Swift and instrumented, the
// sanitizer run's 40-thread burst test at 2560x1440 ran into lock timeouts (177 of 200 frames passed through).
void fmb_hash_row(const void* row, uint64_t words, uint64_t y, uint64_t* h1Out, uint64_t* h2Out);

#endif
