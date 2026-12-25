// Fast Motion Blur: constants shared by the effect code and the PiPL resource.
//
// The first part is also read by Rez (the resource compiler), so it may only
// contain plain #defines with literal numbers and strings. The C++ part below
// is hidden from Rez with #ifndef Rez.
#ifndef FMB_FASTMOTIONBLUR_H
#define FMB_FASTMOTIONBLUR_H

// ---- Identity: never changes after the first install ----------------------
#define FMB_NAME "Fast Motion Blur"
#define FMB_CATEGORY "Fast Motion Blur"
#define FMB_MATCH_NAME "FMB Fast Motion Blur"
#define FMB_ENTRY_POINT "EffectMain"

// ---- Plain numbers (Rez-readable); the C++ part checks them against the SDK
#define FMB_VERSION_MAJOR 1
#define FMB_VERSION_MINOR 0
#define FMB_VERSION_BUG 0
#define FMB_VERSION_BUILD 1
#define FMB_VERSION_VALUE 524289      // PF_VERSION(1, 0, 0, PF_Stage_DEVELOP, 1)
#define FMB_OUT_FLAGS_VALUE 0x04000002  // PF_OutFlag_WIDE_TIME_INPUT | PF_OutFlag_SEND_UPDATE_PARAMS_UI
#define FMB_OUT_FLAGS2_VALUE 0x08000000 // PF_OutFlag2_SUPPORTS_THREADED_RENDERING
#define FMB_RESERVED_INFO_VALUE 8

#ifndef Rez

#include "AEConfig.h"
#include "AE_Effect.h"
#include "AE_EffectVers.h"

#define FMB_VERSION PF_VERSION(FMB_VERSION_MAJOR, FMB_VERSION_MINOR, FMB_VERSION_BUG, PF_Stage_DEVELOP, FMB_VERSION_BUILD)
#define FMB_OUT_FLAGS (PF_OutFlag_WIDE_TIME_INPUT | PF_OutFlag_SEND_UPDATE_PARAMS_UI)
#define FMB_OUT_FLAGS2 PF_OutFlag2_SUPPORTS_THREADED_RENDERING

static_assert(FMB_VERSION == FMB_VERSION_VALUE, "PiPL version number must equal the code's version");
static_assert(FMB_OUT_FLAGS == FMB_OUT_FLAGS_VALUE, "PiPL Global_OutFlags must equal the code's flags");
static_assert(FMB_OUT_FLAGS2 == FMB_OUT_FLAGS2_VALUE, "PiPL Global_OutFlags_2 must equal the code's flags");

// Parameter list: index 0 is always the input layer.
enum
{
    FMB_PARAM_INPUT = 0,
    FMB_PARAM_BLUR_AMOUNT = 1,
    FMB_NUM_PARAMS = 2
};

// Id stored in project files for the slider. Never change.
#define FMB_BLUR_AMOUNT_DISK_ID 1
#define FMB_BLUR_AMOUNT_NAME "Blur Amount"

#ifndef FMB_BUILD_ID
#define FMB_BUILD_ID "unknown"
#endif

#endif // Rez
#endif // FMB_FASTMOTIONBLUR_H
