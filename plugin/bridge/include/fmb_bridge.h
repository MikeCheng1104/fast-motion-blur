// C interface of the Swift bridge (plugin/bridge). The effect (C++) calls only these functions.
// Implemented in Swift with @_cdecl; none of them throws, traps or waits beyond its limits.
#ifndef FMB_BRIDGE_H
#define FMB_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum { FMB_FORMAT_BGRA8 = 1, FMB_FORMAT_BGRA32F = 2 } fmb_format;

// data is PF_LayerDef.data: row 0. Row y starts at data + y*rowBytes.
// rowBytes may be negative (later rows at lower addresses).
typedef struct {
    void* data;
    int32_t width;
    int32_t height;
    int32_t rowBytes;
    int32_t format;
} fmb_image;

typedef enum {
    FMB_OK = 0,
    FMB_PASS_THROUGH = 1,
    FMB_ERR_ARGS = -1,
    FMB_ERR_ENGINE = -2,
    FMB_ERR_TIMEOUT = -3
} fmb_status;

// Returns 6.
int32_t fmb_bridge_version(void);

// Blurs `current` into `out`. out must have current's width, height and format, else FMB_ERR_ARGS and
// out untouched. prev/next may be NULL (absent). A neighbour of another size or format than current is
// converted and resized to current's size.
// onMainThread != 0: try the engine lock once, FMB_PASS_THROUGH if it is taken or the engine does not
// exist yet.
// Only FMB_OK means that `out` was written; with any other status `out` is untouched.
int32_t fmb_blur(const fmb_image* current, const fmb_image* prev, const fmb_image* next,
                 float amount, const fmb_image* out, int32_t onMainThread);

// Admission before the neighbour checkouts, so only a few render threads per frame size hold converted frames.
// FMB_OK: go on; *ticket must be given to fmb_leave after the last check-in (0: nothing to give back).
// FMB_PASS_THROUGH: pass the picture through without any checkout (*ticket = 0).
// onMainThread != 0, or this thread already holds a slot of ANY size (a nested render, also one of another
// frame size): FMB_OK at once with *ticket = 0 (no slot, no wait).
// Otherwise waits for one of the slots (4, 8 or 16 by the Mac's memory, see fmb_admission_slots) for width x height, first come first served, at most 10 s. A wait that runs
// out the 10 s is FMB_OK with *ticket = 0 as well (the frame is blurred without a slot; see
// fmb_admitted_without_slot). FMB_PASS_THROUGH only at once, when the bridge has switched to pass-through
// (2 timeouts), a side is above 8192, or no gate is available (a 17th frame size).
// Sets the admission wait that the next fmb_blur call of this thread reports in fmb_timing (0 if no slot).
// A NULL ticket pointer is FMB_ERR_ARGS.
int32_t fmb_admit(int32_t width, int32_t height, int32_t onMainThread, uint64_t* ticket);
// How many fmb_admit calls so far waited the whole limit and went on without a slot (the memory limit was not
// applied to those frames). Lets the effect log this once.
uint64_t fmb_admitted_without_slot(void);
// Gives the slot back. A ticket of 0, an unknown one and one already given back do nothing.
void fmb_leave(uint64_t ticket);

// Records clipTime for the instance; returns the estimated speed in clip frames per shown frame, or 0 if
// unknown. Premiere asks for clip times spaced by speed x step, so the spacing of nearby clip times gives
// the speed. A clipTime that is an exact multiple of clipTimeStep (an ordinary clip) always gives 0.
double fmb_note_time(uint64_t instance, int64_t clipTime, int64_t clipTimeStep);

// Where the time of one fmb_blur call went, in milliseconds.
typedef struct {
    double admitWaitMs;   // the wait of this thread's fmb_admit before the call (0 if it took no slot)
    double lockWaitMs;    // waiting for the engine lock
    double lockHeldMs;    // from taking the engine lock to releasing it
    double convertInMs;   // host -> half, all inputs (fingerprints included)
    double flowPrevMs;    // flow work on the previous side (0 when reused or absent)
    double flowNextMs;
    double smearMs;
    double convertOutMs;
    double totalMs;       // the whole fmb_blur call
    int32_t flowsComputed; // flows computed by this call
    int32_t flowsReused;   // flows taken from the cache
    int32_t samePicture;   // bit 0: the previous neighbour had the same picture as the current frame, bit 1: the next one
} fmb_timing;

// Timing of the calling thread's last fmb_blur call (all zero if this thread made none). For log=1 and the
// bench only.
void fmb_last_timing(fmb_timing* out);

// Frames answered with anything but FMB_OK.
uint64_t fmb_passed_through(void);

// The turns (admission slots) per frame size this process uses, and the physical memory in bytes they were chosen
// from: 4 below 24 GiB, 8 from 24 GiB up to but not including 40 GiB, 16 from 40 GiB. For one log line at start.
int32_t fmb_admission_slots(void);
uint64_t fmb_physical_memory_bytes(void);

// Frames (so far, in this process) whose previous neighbour had the same picture (the same content fingerprint)
// as the current frame, whose next neighbour had, and whose two neighbours both had. The first two include the
// frames counted in the third. A frame with an absent neighbour is not counted for that side. Counting only: for the
// log, to diagnose a frame that came out unblurred. Any pointer may be NULL.
void fmb_same_picture_counts(uint64_t* prev, uint64_t* next, uint64_t* both);

// GLOBAL_SETDOWN. Never waits on an engine lock; may be called more than once; engines are created
// again lazily if a render comes later.
void fmb_shutdown(void);

#ifdef __cplusplus
}
#endif

#endif
