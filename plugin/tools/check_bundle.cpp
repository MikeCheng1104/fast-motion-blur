// Fast Motion Blur: host-free check, the "fake host" half.
//
// Loads a built bundle with dlopen, calls its entry points the way a host would
// and prints what happened as key=value lines. plugin/tools/check_bundle.sh runs
// it (one process per scenario) and compares the lines with the PiPL.
//
//   check_bundle_host <bundle> <PrMr|FXTC> [refuse9] [render options]
//
// The fake SPBasicSuite hands out stub Pixel Format and Utility suites and
// records every call. With "refuse9" the Utility suite is offered only as
// version 5 (the stand-in bridge is version 6). Nothing here touches Adobe software.
//
// Fake-render mode, switched on by --render. The plugin's settings come from the
// environment variable FMB_SETTINGS (they are read once per process); the fake host's
// behaviour comes from these options:
//   --neighbour=ok|error|null|smaller|larger   what a checkout of parameter 0 at another time returns
//                                       (smaller / larger: half / double the width and height)
//   --neighbour-until=<n>               smaller / larger only before frame n; from frame n on the size is right
//   --layer=<W>x<H>                     size of the untransformed layer (default 40x20: not the size of the worlds)
//   --native-from=<n>                   from frame n on the layer has the size of the worlds and the neighbours match
//                                       (the user moved the effect above Transform)
//   --only-next                         smaller / larger only for the next frame, the previous one has the right size
//   --no-panel                          the suite that changes the Effect Controls panel is refused
//   --expect-offset=<n>                 neighbour checkouts are expected at current time -/+ n (default:
//                                       the time step); any other time counts as a bad checkout
//   --null-prev / --null-next           only that neighbour is missing (NULL data), the other is served
//   --same-neighbours                   both neighbours are served with the very same flat picture as the current frame
//                                       (the real bridge then counts both as the same picture; flat colours only)
//   --abort=<0|1>                       what the host's abort callback (PF_ABORT) returns (default 0)
//   --time-step=<n> --time-scale=<n>    what the host reports (default 1001 and 24000)
//   --threads=<n> --frames=<n>          n threads, each rendering <frames> frames (default 1 and 1)
//   --format=8|32                       Premiere pixel format of every world (default 8)
//   --progname=<name>                   makes getprogname() return <name> for this process (setprogname),
//                                       so the "ignored inside Premiere hosts" rule can be tested without
//                                       ever starting a process that really carries an Adobe name
//   --amount=<x>                       gives the effect its slider (parameter 1) with this value; without it
//                                       the effect gets no slider and does not blur (amount 0)
//   --size=<W>x<H>                      size of every world (default 48x24)
//   --pan=<px>                          the clip is a textured picture that pans by <px> per source frame
//                                       (default: flat colours, see the neighbour colours below)
//   --negrb                             every world has negative row bytes (row 0 at the highest address)
//   --out-smaller                       the output world is one row and one column smaller than the input
//   --clip-speed=<x>                    what GetClipSpeed answers (default 1)
//   --instance-fail                     GetFilterInstanceID fails
//   --start-frame=<n>                   the first rendered frame number (default 0)
//   --main-frame                        after the threads have finished, render one more frame on the main thread
//                                       (the host then passes onMainThread = 1 to the bridge)
//   --setdown-after                     send GLOBAL_SETDOWN after the renders
//   --trace-checkouts                   prints "host: checkout" / "host: checkin" on stderr for every checkout and
//                                       check-in, and makes the stand-in bridge print "stub: admit" / "stub: leave"
//                                       (so a script can check the order of the calls of one frame)
//   --reference [--ref-steps=<n>] [--ref-amount=<x>]   the host calls the Swift bridge itself (its own copy)
//                                       for every frame and compares the effect's output with the result
//                                       (neighbours at +-ref-steps frames, absent when --neighbour=error|null)
// Every counter in the fake host is std::atomic.
//
// Built with -DFMB_STUB_BRIDGE_ONLY, this file is instead a stand-in for the Swift bridge (see the start of the
// file): check_bundle.sh links it with the effect's sources into a second bundle, to inject statuses and read
// back what the effect asked the bridge for. The real bridge cannot be made to hang or fail on demand.
#ifdef FMB_STUB_BRIDGE_ONLY
#include "fmb_bridge.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace
{
std::atomic<long long> g_calls{0}, g_withPrev{0}, g_withNext{0}, g_onMain{0}, g_passed{0}, g_shutdowns{0};
std::atomic<long long> g_noteCalls{0}, g_noteTime{-1}, g_noteStep{-1}, g_amountMilli{-1};
std::atomic<long long> g_admits{0}, g_admitRefused{0}, g_admitOnMain{0}, g_admitNoSlot{0}, g_leaves{0}, g_nextTicket{1};

bool StubTrace()
{
    const char* e = std::getenv("FMBSTUB_TRACE");
    return e != nullptr && e[0] != '\0' && e[0] != '0';
}

int32_t StatusFromEnv()
{
    const char* e = std::getenv("FMBSTUB_STATUS");
    return e != nullptr ? static_cast<int32_t>(std::atoi(e)) : 0;
}
} // namespace

extern "C" {
int32_t fmb_bridge_version(void) { return 6; }

// The stand-in's turns and memory (FMBSTUB_SLOTS, FMBSTUB_MEM_GB), and same-picture counts and per-frame flags that
// a script sets with FMBSTUB_SAME="prev,next,both" and FMBSTUB_SAMEFLAG=<0..3> (the log lines print them as given).
int32_t fmb_admission_slots(void)
{
    const char* e = std::getenv("FMBSTUB_SLOTS");
    return e != nullptr ? static_cast<int32_t>(std::atoi(e)) : 4;
}

uint64_t fmb_physical_memory_bytes(void)
{
    const char* e = std::getenv("FMBSTUB_MEM_GB");
    return (e != nullptr ? static_cast<uint64_t>(std::atoll(e)) : 16ULL) << 30;
}

void fmb_same_picture_counts(uint64_t* prev, uint64_t* next, uint64_t* both)
{
    unsigned long long p = 0, n = 0, b = 0;
    const char* e = std::getenv("FMBSTUB_SAME");
    if (e != nullptr) std::sscanf(e, "%llu,%llu,%llu", &p, &n, &b);
    if (prev != nullptr) *prev = p;
    if (next != nullptr) *next = n;
    if (both != nullptr) *both = b;
}

uint64_t fmb_admitted_without_slot(void) { return static_cast<uint64_t>(g_admitNoSlot.load()); }

// FMBSTUB_ADMIT=0 refuses every admission (FMB_PASS_THROUGH, ticket 0); FMBSTUB_ADMIT=timeout is a wait that ran out
// the limit (FMB_OK, ticket 0, counted for fmb_admitted_without_slot); anything else admits.
int32_t fmb_admit(int32_t, int32_t, int32_t onMainThread, uint64_t* ticket)
{
    if (ticket != nullptr) *ticket = 0;
    if (StubTrace()) std::fprintf(stderr, "stub: admit\n");
    const char* e = std::getenv("FMBSTUB_ADMIT");
    if (e != nullptr && std::strcmp(e, "timeout") == 0)
    {
        ++g_admitNoSlot;
        return FMB_OK;
    }
    if (e != nullptr && std::atoi(e) == 0)
    {
        ++g_admitRefused;
        return FMB_PASS_THROUGH;
    }
    ++g_admits;
    if (onMainThread != 0) ++g_admitOnMain;
    if (ticket != nullptr) *ticket = static_cast<uint64_t>(g_nextTicket++);
    return FMB_OK;
}

void fmb_leave(uint64_t ticket)
{
    if (ticket == 0) return;
    ++g_leaves;
    if (StubTrace()) std::fprintf(stderr, "stub: leave\n");
}

void fmb_last_timing(fmb_timing* out)
{
    if (out == nullptr) return;
    std::memset(out, 0, sizeof(*out));
    const char* e = std::getenv("FMBSTUB_SAMEFLAG");
    if (e != nullptr) out->samePicture = static_cast<int32_t>(std::atoi(e));
}

int32_t fmb_blur(const fmb_image* current, const fmb_image* prev, const fmb_image* next, float amount,
                 const fmb_image* out, int32_t onMainThread)
{
    ++g_calls;
    if (prev != nullptr) ++g_withPrev;
    if (next != nullptr) ++g_withNext;
    if (onMainThread != 0) ++g_onMain;
    g_amountMilli = static_cast<long long>(amount * 1000.0f + 0.5f);
    const int32_t status = StatusFromEnv();
    if (status != FMB_OK)
    {
        ++g_passed;
        return status;
    }
    if (current == nullptr || out == nullptr || out->data == nullptr) return FMB_ERR_ARGS;
    // A recognisable picture: every pixel is 66/255 in every channel (alpha too).
    for (int y = 0; y < out->height; ++y)
    {
        unsigned char* row = static_cast<unsigned char*>(out->data) + static_cast<long long>(y) * out->rowBytes;
        if (out->format == FMB_FORMAT_BGRA8)
        {
            std::memset(row, 66, static_cast<size_t>(out->width) * 4);
        }
        else
        {
            const float v = 66.0f / 255.0f;
            for (int x = 0; x < out->width * 4; ++x) std::memcpy(row + static_cast<size_t>(x) * 4, &v, 4);
        }
    }
    return FMB_OK;
}

double fmb_note_time(uint64_t, int64_t clipTime, int64_t clipTimeStep)
{
    ++g_noteCalls;
    g_noteTime = clipTime;
    g_noteStep = clipTimeStep;
    const char* e = std::getenv("FMBSTUB_NOTE");
    return e != nullptr ? std::atof(e) : 0.0;
}

uint64_t fmb_passed_through(void) { return static_cast<uint64_t>(g_passed.load()); }

void fmb_shutdown(void) { ++g_shutdowns; }

__attribute__((visibility("default"))) const char* fmbstub_report(void)
{
    static char buf[1024];
    std::snprintf(buf, sizeof buf,
                  "stub_calls=%lld\nstub_with_prev=%lld\nstub_with_next=%lld\nstub_on_main=%lld\nstub_passed=%lld\n"
                  "stub_shutdowns=%lld\nstub_note_calls=%lld\nstub_note_time=%lld\nstub_note_step=%lld\n"
                  "stub_amount_milli=%lld\nstub_admits=%lld\nstub_admit_refused=%lld\nstub_admit_on_main=%lld\n"
                  "stub_leaves=%lld\nstub_admit_no_slot=%lld\n",
                  g_calls.load(), g_withPrev.load(), g_withNext.load(), g_onMain.load(), g_passed.load(),
                  g_shutdowns.load(), g_noteCalls.load(), g_noteTime.load(), g_noteStep.load(), g_amountMilli.load(), g_admits.load(),
                  g_admitRefused.load(), g_admitOnMain.load(), g_leaves.load(), g_admitNoSlot.load());
    return buf;
}
}
#else // the fake host

#include "AEConfig.h"
#include "AE_Effect.h"
#include "AE_EffectVers.h"
#include "AE_EffectSuites.h"
#include "AE_PluginData.h"
#include "SPBasic.h"
#include "PrSDKAESupport.h"
#include "PrSDKPixelFormat.h"
#include "fmb_bridge.h"

#include <dlfcn.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace
{
std::vector<std::string> g_calls;
std::vector<std::string> g_acquires;
std::atomic<int> g_acquired{0};
std::atomic<int> g_released{0};
std::mutex g_acquiresMutex; // the vector below is also appended to by render threads
bool g_refuse9 = false;

const char* FormatName(PrPixelFormat f)
{
    if (f == PrPixelFormat_BGRA_4444_32f) return "BGRA_4444_32f";
    if (f == PrPixelFormat_BGRA_4444_8u) return "BGRA_4444_8u";
    return "other";
}

PF_Err StubClear(PF_ProgPtr)
{
    g_calls.push_back("clear_formats");
    return PF_Err_NONE;
}
PF_Err StubAdd(PF_ProgPtr, PrPixelFormat f)
{
    g_calls.push_back(std::string("add_format ") + FormatName(f));
    return PF_Err_NONE;
}
std::atomic<int> g_utilVersionGranted{0};
PF_Err StubWant(PF_ProgPtr)
{
    g_calls.push_back("want_matching_checkouts via version " + std::to_string(g_utilVersionGranted.load()));
    return PF_Err_NONE;
}

bool g_format32 = false;
PF_Err StubGetPixelFormat(PF_EffectWorld*, PrPixelFormat* out)
{
    *out = g_format32 ? PrPixelFormat_BGRA_4444_32f : PrPixelFormat_BGRA_4444_8u;
    return PF_Err_NONE;
}

std::atomic<int> g_utilCalls{0};
bool g_instanceFail = false;
double g_clipSpeed = 1.0;
PF_Err StubInstanceId(PF_ProgPtr, A_long* out)
{
    ++g_utilCalls;
    if (g_instanceFail) return PF_Err_INTERNAL_STRUCT_DAMAGED;
    *out = 7;
    return PF_Err_NONE;
}
PF_Err StubSeqTime(PF_ProgPtr, PrTime* out)
{
    ++g_utilCalls;
    *out = 254016000000LL;
    return PF_Err_NONE;
}
PF_Err StubSpeed(PF_ProgPtr, double* out)
{
    ++g_utilCalls;
    *out = g_clipSpeed;
    return PF_Err_NONE;
}
PF_Err StubFrameRate(PF_ProgPtr, PrTime* out)
{
    ++g_utilCalls;
    *out = 254016000000LL / 120;
    return PF_Err_NONE;
}
PF_Err StubSourceTimecode2(PF_ProgPtr, csSDK_uint32, bool, bool, PrTime t, A_long* out)
{
    ++g_utilCalls;
    *out = static_cast<A_long>(t / (254016000000LL / 120));
    return PF_Err_NONE;
}

// The Effect Controls panel: the last name given to a parameter.
std::string g_panelName;
int g_panelUpdates = 0;
bool g_noPanel = false;
PF_Err StubUpdateParamUI(PF_ProgPtr, PF_ParamIndex index, const PF_ParamDef* def)
{
    ++g_panelUpdates;
    g_panelName = std::to_string(index) + ":" + def->PF_DEF_NAME;
    return PF_Err_NONE;
}
PF_ParamUtilsSuite3 g_panelSuite;

PF_PixelFormatSuite g_pixelSuite;
PF_UtilitySuite g_utilSuite;

// ---- Fake render ----
enum class Neighbour { Ok, Error, Null, Smaller, Larger };
long long g_expectOffset = -1; // -1: the time step
int g_abortAnswer = 0;
std::atomic<int> g_aborts{0};
PF_Err StubAbort(PF_ProgPtr)
{
    ++g_aborts;
    return static_cast<PF_Err>(g_abortAnswer);
}
Neighbour g_neighbour = Neighbour::Ok;
long long g_neighbourUntil = -1; // -1: always
bool g_onlyNext = false;
int g_layerW = 40, g_layerH = 20, g_nativeFrom = -1;
bool g_nullPrev = false, g_nullNext = false, g_sameNeighbours = false;

struct RenderCtx // one per thread; passed to the plugin as effect_ref
{
    A_long time = 0;
    A_long step = 0;
    A_u_long scale = 0;
};

std::atomic<int> g_checkouts{0}, g_checkins{0}, g_outstanding{0}, g_badCheckouts{0};
bool g_traceCheckouts = false; // set before any thread starts
std::atomic<int> g_nPrev{0}, g_nNext{0}, g_nSame{0};

int g_w = 48, g_h = 24;
constexpr int kPad = 16;
bool g_negRowBytes = false;
bool g_panOn = false;
int g_pan = 0;
const unsigned char kInColour[4] = {10, 20, 30, 255};
const unsigned char kPrevColour[4] = {100, 110, 120, 255};
const unsigned char kNextColour[4] = {200, 210, 220, 255};

int BytesPerPixel() { return g_format32 ? 16 : 4; }

void FillFlat(unsigned char* data, int w, int h, int rowbytes, const unsigned char c[4])
{
    for (int y = 0; y < h; ++y)
    {
        unsigned char* row = data + static_cast<size_t>(y) * rowbytes;
        for (int x = 0; x < w; ++x)
        {
            if (g_format32)
            {
                float v[4] = {c[0] / 255.0f, c[1] / 255.0f, c[2] / 255.0f, c[3] / 255.0f};
                std::memcpy(row + static_cast<size_t>(x) * 16, v, 16);
            }
            else
            {
                std::memcpy(row + static_cast<size_t>(x) * 4, c, 4);
            }
        }
    }
}

// A textured picture that moves by g_pan pixels (and a little vertically) per source frame: the same cells
// as the bridge tests' fillPan. Rows are at data + y * rowbytes (rowbytes may be negative).
void FillPan(unsigned char* data, int w, int h, int rowbytes, long long frame)
{
    for (int y = 0; y < h; ++y)
    {
        unsigned char* row = data + static_cast<long long>(y) * rowbytes;
        for (int x = 0; x < w; ++x)
        {
            const long long vx = x + frame * g_pan, vy = y + frame * 2;
            const long long cx = vx >= 0 ? vx / 8 : -((-vx + 7) / 8), cy = vy >= 0 ? vy / 8 : -((-vy + 7) / 8);
            uint32_t v = static_cast<uint32_t>(cx * 73856093LL) ^ static_cast<uint32_t>(cy * 19349663LL);
            v = (v ^ (v >> 13)) * 1274126177u;
            const unsigned char px[4] = {static_cast<unsigned char>(v >> 16), static_cast<unsigned char>(v >> 8),
                                         static_cast<unsigned char>(v), 255};
            if (g_format32)
            {
                float f[4] = {px[0] / 255.0f, px[1] / 255.0f, px[2] / 255.0f, 1.0f};
                std::memcpy(row + static_cast<size_t>(x) * 16, f, 16);
            }
            else
            {
                std::memcpy(row + static_cast<size_t>(x) * 4, px, 4);
            }
        }
    }
}

PF_Err StubCheckout(PF_ProgPtr ref, PF_ParamIndex index, A_long when, A_long step, A_u_long scale, PF_ParamDef* param)
{
    const RenderCtx* ctx = reinterpret_cast<const RenderCtx*>(ref);
    ++g_checkouts;
    ++g_outstanding;
    if (g_traceCheckouts) std::fprintf(stderr, "host: checkout\n");
    if (index != 0 || step != ctx->step || scale != ctx->scale) ++g_badCheckouts;
    const unsigned char* colour = kInColour;
    const long long offset = static_cast<long long>(when) - ctx->time;
    const long long expect = g_expectOffset >= 0 ? g_expectOffset : static_cast<long long>(ctx->step);
    if (offset == -expect) { ++g_nPrev; colour = g_sameNeighbours ? kInColour : kPrevColour; }
    else if (offset == expect) { ++g_nNext; colour = g_sameNeighbours ? kInColour : kNextColour; }
    else if (offset == 0) { ++g_nSame; }
    else ++g_badCheckouts;

    param->u.ld.data = nullptr;
    if (g_neighbour == Neighbour::Error) return PF_Err_INTERNAL_STRUCT_DAMAGED;
    if (g_neighbour == Neighbour::Null) return PF_Err_NONE;
    if ((g_nullPrev && offset < 0) || (g_nullNext && offset > 0)) return PF_Err_NONE;
    const bool rightSize = (g_neighbourUntil >= 0 && ctx->time >= g_neighbourUntil * ctx->step) || (g_onlyNext && offset < 0);
    const Neighbour size = rightSize ? Neighbour::Ok : g_neighbour;
    const int w = size == Neighbour::Smaller ? g_w / 2 : size == Neighbour::Larger ? g_w * 2 : g_w;
    const int h = size == Neighbour::Smaller ? g_h / 2 : size == Neighbour::Larger ? g_h * 2 : g_h;
    const int pitch = w * BytesPerPixel() + kPad;
    unsigned char* base = static_cast<unsigned char*>(std::calloc(static_cast<size_t>(pitch) * h, 1));
    // Premiere's rows can run downwards in memory: data is row 0, rowbytes is negative.
    unsigned char* row0 = g_negRowBytes ? base + static_cast<size_t>(pitch) * (h - 1) : base;
    const int rb = g_negRowBytes ? -pitch : pitch;
    if (g_panOn)
        FillPan(row0, w, h, rb, std::llround(static_cast<double>(when) / ctx->step));
    else
        FillFlat(row0, w, h, rb, colour);
    param->u.ld.data = reinterpret_cast<PF_PixelPtr>(row0);
    param->u.ld.width = w;
    param->u.ld.height = h;
    param->u.ld.rowbytes = rb;
    return PF_Err_NONE;
}
PF_Err StubCheckin(PF_ProgPtr, PF_ParamDef* param)
{
    ++g_checkins;
    --g_outstanding;
    if (g_traceCheckouts) std::fprintf(stderr, "host: checkin\n");
    // The block starts at the lowest address: row 0 for a positive pitch, the last row for a negative one.
    unsigned char* row0 = reinterpret_cast<unsigned char*>(param->u.ld.data);
    std::free(param->u.ld.rowbytes < 0 ? row0 + static_cast<long long>(param->u.ld.rowbytes) * (param->u.ld.height - 1) : row0);
    param->u.ld.data = nullptr;
    return PF_Err_NONE;
}

SPErr StubAcquire(const char* name, int32 version, const void** suite)
{
    bool granted = false;
    if (std::strcmp(name, kPFPixelFormatSuite) == 0 && version == kPFPixelFormatSuiteVersion)
    {
        *suite = &g_pixelSuite;
        granted = true;
    }
    else if (std::strcmp(name, kPFParamUtilsSuite) == 0 && version == kPFParamUtilsSuiteVersion3 && !g_noPanel)
    {
        *suite = &g_panelSuite;
        granted = true;
    }
    else if (std::strcmp(name, kPFUtilitySuite) == 0)
    {
        const int want = g_refuse9 ? 5 : 9;
        if (version == want)
        {
            g_utilVersionGranted = version;
            *suite = &g_utilSuite;
            granted = true;
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_acquiresMutex);
        g_acquires.push_back(std::string(name) + " v" + std::to_string(version) + (granted ? " granted" : " refused"));
    }
    if (granted)
    {
        ++g_acquired;
        return 0;
    }
    return 'S!Fd';
}
SPErr StubRelease(const char*, int32)
{
    ++g_released;
    return 0;
}

struct Registered
{
    std::string name, match, category, entry;
    int reserved = -1, major = 0, minor = 0;
    bool called = false;
};
Registered g_reg;

A_Err StubRegister(
    PF_PluginDataPtr,
    const A_u_char* name,
    const A_u_char* match,
    const A_u_char* category,
    const A_u_char* entry,
    A_long kind,
    A_long major,
    A_long minor,
    A_long reserved,
    const A_u_char*)
{
    g_reg.called = true;
    g_reg.name = reinterpret_cast<const char*>(name);
    g_reg.match = reinterpret_cast<const char*>(match);
    g_reg.category = reinterpret_cast<const char*>(category);
    g_reg.entry = reinterpret_cast<const char*>(entry);
    g_reg.major = major;
    g_reg.minor = minor;
    g_reg.reserved = reserved;
    if (kind != 'eFKT') return A_Err_GENERIC;
    return A_Err_NONE;
}

struct AddedParam
{
    std::string name;
    int type, id;
    double vmin, vmax, dflt;
};
std::vector<AddedParam> g_params;
PF_Err StubAddParam(PF_ProgPtr, PF_ParamIndex, PF_ParamDefPtr def)
{
    g_params.push_back({def->PF_DEF_NAME,
                        static_cast<int>(def->param_type),
                        static_cast<int>(def->uu.id),
                        def->u.fs_d.valid_min,
                        def->u.fs_d.valid_max,
                        def->u.fs_d.dephault});
    return PF_Err_NONE;
}
} // namespace

typedef PF_Err (*EffectMainFn)(PF_Cmd, PF_InData*, PF_OutData*, PF_ParamDef**, PF_LayerDef*, void*);
typedef A_Err (*EntryFn)(PF_PluginDataPtr, PF_PluginDataCB2, SPBasicSuite*, const char*, const char*);

int main(int argc, char** argv)
{
    if (argc < 3)
    {
        std::fprintf(stderr, "usage: check_bundle_host <bundle> <PrMr|FXTC> [refuse9]\n");
        return 2;
    }
    const std::string bundle = argv[1];
    const std::string appl = argv[2];
    bool render = false;
    int threads = 1, frames = 1, startFrame = 0;
    bool hasAmount = false, outSmaller = false, reference = false, setdownAfter = false, mainFrame = false;
    double amount = 0.0, refAmount = -1.0;
    int refSteps = 1;
    A_long timeStep = 1001;
    A_u_long timeScale = 24000;
    for (int i = 3; i < argc; ++i)
    {
        const std::string a = argv[i];
        auto num = [&](const char* key, long long& out) {
            const std::string k = std::string("--") + key + "=";
            if (a.rfind(k, 0) != 0) return false;
            out = std::atoll(a.c_str() + k.size());
            return true;
        };
        long long n = 0;
        if (a == "refuse9") g_refuse9 = true;
        else if (a == "--render") render = true;
        else if (a == "--same-neighbours") g_sameNeighbours = true;
        else if (a == "--null-prev") g_nullPrev = true;
        else if (a == "--null-next") g_nullNext = true;
        else if (a == "--neighbour=ok") g_neighbour = Neighbour::Ok;
        else if (a == "--neighbour=error") g_neighbour = Neighbour::Error;
        else if (a == "--neighbour=null") g_neighbour = Neighbour::Null;
        else if (a == "--neighbour=smaller") g_neighbour = Neighbour::Smaller;
        else if (a == "--neighbour=larger") g_neighbour = Neighbour::Larger;
        else if (num("neighbour-until", n)) g_neighbourUntil = n;
        else if (a == "--only-next") g_onlyNext = true;
        else if (a.rfind("--layer=", 0) == 0) std::sscanf(a.c_str() + 8, "%dx%d", &g_layerW, &g_layerH);
        else if (num("native-from", n)) { g_nativeFrom = static_cast<int>(n); g_neighbourUntil = n; }
        else if (a == "--no-panel") g_noPanel = true;
        else if (num("expect-offset", n)) g_expectOffset = n;
        else if (num("abort", n)) g_abortAnswer = static_cast<int>(n);
        else if (a.rfind("--progname=", 0) == 0) setprogname(strdup(a.c_str() + 11));
        else if (a == "--format=8") g_format32 = false;
        else if (a == "--format=32") g_format32 = true;
        else if (num("threads", n)) threads = static_cast<int>(n);
        else if (num("frames", n)) frames = static_cast<int>(n);
        else if (a.rfind("--amount=", 0) == 0) { hasAmount = true; amount = std::atof(a.c_str() + 9); }
        else if (a.rfind("--ref-amount=", 0) == 0) refAmount = std::atof(a.c_str() + 13);
        else if (a.rfind("--clip-speed=", 0) == 0) g_clipSpeed = std::atof(a.c_str() + 13);
        else if (a.rfind("--size=", 0) == 0)
        {
            int w = 0, h = 0;
            if (std::sscanf(a.c_str() + 7, "%dx%d", &w, &h) != 2 || w < 2 || h < 2) { std::fprintf(stderr, "bad --size\n"); return 2; }
            g_w = w;
            g_h = h;
        }
        else if (a == "--negrb") g_negRowBytes = true;
        else if (a == "--out-smaller") outSmaller = true;
        else if (a == "--instance-fail") g_instanceFail = true;
        else if (a == "--setdown-after") setdownAfter = true;
        else if (a == "--main-frame") mainFrame = true;
        else if (a == "--reference") reference = true;
        else if (a == "--trace-checkouts") { g_traceCheckouts = true; setenv("FMBSTUB_TRACE", "1", 1); }
        else if (num("pan", n)) { g_panOn = true; g_pan = static_cast<int>(n); }
        else if (num("ref-steps", n)) refSteps = static_cast<int>(n);
        else if (num("start-frame", n)) startFrame = static_cast<int>(n);
        else if (num("time-step", n)) timeStep = static_cast<A_long>(n);
        else if (num("time-scale", n)) timeScale = static_cast<A_u_long>(n);
        else
        {
            std::fprintf(stderr, "check_bundle_host: unknown option %s\n", a.c_str());
            return 2;
        }
    }
    const A_AppID applId = appl == "PrMr" ? 'PrMr' : 'FXTC';

    std::string exe = bundle + "/Contents/MacOS/FastMotionBlur";
    void* h = dlopen(exe.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!h)
    {
        std::printf("error=dlopen failed: %s\n", dlerror());
        return 1;
    }
    auto effectMain = reinterpret_cast<EffectMainFn>(dlsym(h, "EffectMain"));
    auto entry = reinterpret_cast<EntryFn>(dlsym(h, "PluginDataEntryFunction2"));
    if (!effectMain || !entry)
    {
        std::printf("error=entry point missing\n");
        return 1;
    }

    std::memset(&g_pixelSuite, 0, sizeof g_pixelSuite);
    std::memset(&g_utilSuite, 0, sizeof g_utilSuite);
    g_pixelSuite.ClearSupportedPixelFormats = StubClear;
    g_pixelSuite.AddSupportedPixelFormat = StubAdd;
    g_pixelSuite.GetPixelFormat = StubGetPixelFormat;
    g_utilSuite.EffectWantsCheckedOutFramesToMatchRenderPixelFormat = StubWant;
    g_utilSuite.GetFilterInstanceID = StubInstanceId;
    std::memset(&g_panelSuite, 0, sizeof g_panelSuite);
    g_panelSuite.PF_UpdateParamUI = StubUpdateParamUI;
    g_utilSuite.GetSequenceTime = StubSeqTime;
    g_utilSuite.GetClipSpeed = StubSpeed;
    g_utilSuite.GetMediaFrameRate = StubFrameRate;
    g_utilSuite.GetSourceTrackMediaTimecode2 = StubSourceTimecode2;

    SPBasicSuite basic;
    std::memset(&basic, 0, sizeof basic);
    basic.AcquireSuite = StubAcquire;
    basic.ReleaseSuite = StubRelease;

    // Registration (code-based entry point).
    A_Err regErr = entry(nullptr, StubRegister, &basic, "check_bundle", "0");
    std::printf("register_err=%d\n", static_cast<int>(regErr));
    std::printf("name=%s\nmatch_name=%s\ncategory=%s\nentry=%s\nreserved=%d\napi=%d.%d\n",
                g_reg.name.c_str(), g_reg.match.c_str(), g_reg.category.c_str(), g_reg.entry.c_str(),
                g_reg.reserved, g_reg.major, g_reg.minor);

    PF_InData in;
    PF_OutData out;
    std::memset(&in, 0, sizeof in);
    std::memset(&out, 0, sizeof out);
    in.appl_id = applId;
    in.version.major = PF_PLUG_IN_VERSION;
    in.version.minor = PF_PLUG_IN_SUBVERS;
    in.pica_basicP = &basic;
    in.inter.add_param = StubAddParam;
    in.inter.checkout_param = StubCheckout;
    in.inter.checkin_param = StubCheckin;
    in.inter.abort = StubAbort;

    PF_Err e = effectMain(PF_Cmd_GLOBAL_SETUP, &in, &out, nullptr, nullptr, nullptr);
    std::printf("global_setup_err=%d\nmy_version=%u\nout_flags=%u\nout_flags2=%u\n", static_cast<int>(e),
                static_cast<unsigned>(out.my_version), static_cast<unsigned>(out.out_flags),
                static_cast<unsigned>(out.out_flags2));
    for (const auto& c : g_calls) std::printf("call=%s\n", c.c_str());
    for (const auto& a : g_acquires) std::printf("acquire=%s\n", a.c_str());
    std::printf("suites_acquired=%d\nsuites_released=%d\n", g_acquired.load(), g_released.load());

    // Parameters.
    out.num_params = 0;
    e = effectMain(PF_Cmd_PARAMS_SETUP, &in, &out, nullptr, nullptr, nullptr);
    std::printf("params_setup_err=%d\nnum_params=%d\nadded_params=%zu\n", static_cast<int>(e),
                static_cast<int>(out.num_params), g_params.size());
    for (const auto& p : g_params)
        std::printf("param=%s|type=%d|id=%d|min=%g|max=%g|default=%g\n", p.name.c_str(), p.type, p.id, p.vmin,
                    p.vmax, p.dflt);

    // Commands the host may send that we do not handle must not be errors,
    // and a render with nothing to render must not crash.
    const PF_Cmd others[] = {PF_Cmd_ABOUT, PF_Cmd_SEQUENCE_SETUP, PF_Cmd_SEQUENCE_SETDOWN, PF_Cmd_GLOBAL_SETDOWN,
                             static_cast<PF_Cmd>(9999)};
    int otherErrs = 0;
    for (PF_Cmd c : others)
        if (effectMain(c, &in, &out, nullptr, nullptr, nullptr) != PF_Err_NONE) ++otherErrs;
    std::printf("unknown_cmd_errors=%d\n", otherErrs);
    std::printf("render_null_err=%d\n",
                static_cast<int>(effectMain(PF_Cmd_RENDER, &in, &out, nullptr, nullptr, nullptr)));

    if (render)
    {
        // Each thread renders its own frames: own worlds, own in_data, own context.
        const PF_InData in_data_template = in;
        std::atomic<int> renderErrs{0}, equalFrames{0}, rendered{0};
        std::atomic<bool> sampled{false};
        std::string samples;
        // One picture with guard bytes around it; rows are at data + y * rowBytes (negative with --negrb).
        struct World
        {
            enum { kGuard = 256 };
            std::vector<unsigned char> mem;
            unsigned char* data = nullptr;
            int w = 0, h = 0, pitch = 0, rowBytes = 0;
            void init(int width, int height)
            {
                w = width;
                h = height;
                pitch = width * BytesPerPixel() + kPad;
                mem.assign(static_cast<size_t>(pitch) * height + 2 * kGuard, 0xEE);
                std::memset(mem.data(), 0xA5, kGuard);
                std::memset(mem.data() + kGuard + static_cast<size_t>(pitch) * height, 0xA5, kGuard);
                rowBytes = g_negRowBytes ? -pitch : pitch;
                data = mem.data() + kGuard + (g_negRowBytes ? static_cast<size_t>(pitch) * (height - 1) : 0);
            }
            unsigned char* row(int y) const { return data + static_cast<long long>(y) * rowBytes; }
            void clearBody() { std::memset(mem.data() + kGuard, 0xEE, static_cast<size_t>(pitch) * h); }
            bool guardsOk() const
            {
                for (int i = 0; i < kGuard; ++i)
                    if (mem[i] != 0xA5 || mem[kGuard + static_cast<size_t>(pitch) * h + i] != 0xA5) return false;
                return true;
            }
            // The padding after each row (kPad bytes beyond the picture's width) must still hold its fill: a
            // one-column overrun of the effect's output would show here, where the guard bytes cannot see it.
            bool paddingOk() const
            {
                const int used = w * BytesPerPixel();
                for (int y = 0; y < h; ++y)
                    for (int i = used; i < pitch; ++i)
                        if (row(y)[i] != 0xEE) return false;
                return true;
            }
            bool bodyUntouched() const
            {
                for (size_t i = 0; i < static_cast<size_t>(pitch) * h; ++i)
                    if (mem[kGuard + i] != 0xEE) return false;
                return true;
            }
        };
        std::atomic<int> guardBad{0}, paddingBad{0}, differing{0}, matchingRef{0}, untouched{0}, firstErr{0};
        auto worker = [&](int threadIndex, int frameCount) {
            const int bpp = BytesPerPixel();
            World in, outW;
            in.init(g_w, g_h);
            outW.init(outSmaller ? g_w - 1 : g_w, outSmaller ? g_h - 1 : g_h);
            World refIn[3], refOut;
            refOut.init(g_w, g_h);
            for (auto& r : refIn) r.init(g_w, g_h);
            RenderCtx ctx;
            ctx.step = timeStep;
            ctx.scale = timeScale;
            PF_InData rin = in_data_template;
            PF_OutData rout;
            std::memset(&rout, 0, sizeof rout);
            rin.effect_ref = reinterpret_cast<PF_ProgPtr>(&ctx);
            rin.time_step = timeStep;
            rin.time_scale = timeScale;
            rin.downsample_x.num = rin.downsample_x.den = rin.downsample_y.num = rin.downsample_y.den = 1;
            PF_ParamDef p0, p1;
            std::memset(&p0, 0, sizeof p0);
            std::memset(&p1, 0, sizeof p1);
            p0.u.ld.data = reinterpret_cast<PF_PixelPtr>(in.data);
            p0.u.ld.width = in.w;
            p0.u.ld.height = in.h;
            p0.u.ld.rowbytes = in.rowBytes;
            p1.u.fs_d.value = amount;
            PF_ParamDef* params[2] = {&p0, hasAmount ? &p1 : nullptr};
            PF_LayerDef outWorld;
            std::memset(&outWorld, 0, sizeof outWorld);
            outWorld.data = reinterpret_cast<PF_PixelPtr>(outW.data);
            outWorld.width = outW.w;
            outWorld.height = outW.h;
            outWorld.rowbytes = outW.rowBytes;
            const int cmpW = std::min(in.w, outW.w), cmpH = std::min(in.h, outW.h);
            for (int f = startFrame; f < startFrame + frameCount; ++f)
            {
                ctx.time = static_cast<A_long>(f) * (timeStep > 0 ? timeStep : 1001);
                rin.current_time = ctx.time;
                const bool native = g_nativeFrom >= 0 && f >= g_nativeFrom;
                rin.width = native ? g_w : g_layerW;
                rin.height = native ? g_h : g_layerH;
                if (g_panOn)
                    FillPan(in.data, in.w, in.h, in.rowBytes, f);
                else
                    FillFlat(in.data, in.w, in.h, in.rowBytes, kInColour);
                outW.clearBody();
                const PF_Err re = effectMain(PF_Cmd_RENDER, &rin, &rout, params, &outWorld, nullptr);
                if (re != PF_Err_NONE)
                {
                    ++renderErrs;
                    int none = 0;
                    firstErr.compare_exchange_strong(none, static_cast<int>(re));
                }
                ++rendered;
                if (!outW.guardsOk() || !in.guardsOk()) ++guardBad;
                if (!outW.paddingOk()) ++paddingBad;
                if (outW.bodyUntouched()) ++untouched;
                bool equal = true;
                for (int y = 0; y < cmpH && equal; ++y)
                    equal = std::memcmp(in.row(y), outW.row(y), static_cast<size_t>(cmpW) * bpp) == 0;
                if (equal) ++equalFrames;
                if (!equal) ++differing;
                if (reference)
                {
                    // The same blur, asked of the bridge directly (the host's own copy of it).
                    const bool absent = g_neighbour == Neighbour::Error || g_neighbour == Neighbour::Null;
                    for (int k = 0; k < 3; ++k)
                    {
                        const int fr = f + (k - 1) * refSteps;
                        if (g_panOn)
                            FillPan(refIn[k].data, g_w, g_h, refIn[k].rowBytes, fr);
                        else
                            FillFlat(refIn[k].data, g_w, g_h, refIn[k].rowBytes, kInColour);
                    }
                    fmb_image im[3], ro;
                    for (int k = 0; k < 3; ++k)
                        im[k] = fmb_image{refIn[k].data, g_w, g_h, refIn[k].rowBytes,
                                          g_format32 ? FMB_FORMAT_BGRA32F : FMB_FORMAT_BGRA8};
                    ro = fmb_image{refOut.data, g_w, g_h, refOut.rowBytes, im[0].format};
                    refOut.clearBody();
                    const double a = refAmount >= 0 ? refAmount : amount;
                    const int32_t st = fmb_blur(&im[1], absent || g_nullPrev ? nullptr : &im[0], absent || g_nullNext ? nullptr : &im[2],
                                                static_cast<float>(a), &ro, 0);
                    bool same = st == FMB_OK && cmpW == g_w && cmpH == g_h;
                    for (int y = 0; y < cmpH && same; ++y)
                        same = std::memcmp(refOut.row(y), outW.row(y), static_cast<size_t>(cmpW) * bpp) == 0;
                    if (same) ++matchingRef;
                }
                if (threadIndex == 0 && f == startFrame && !sampled.exchange(true))
                {
                    // One pixel in the middle of each third of the picture, as 8-bit values.
                    for (int strip = 0; strip < 3; ++strip)
                    {
                        const unsigned char* px = outW.row(cmpH / 2) + static_cast<size_t>(cmpW * (2 * strip + 1) / 6) * bpp;
                        for (int c = 0; c < 4; ++c)
                        {
                            float v = g_format32 ? reinterpret_cast<const float*>(px)[c] * 255.0f + 0.5f : px[c];
                            samples += std::to_string(static_cast<int>(v)) + (c < 3 ? "," : "");
                        }
                        samples += strip < 2 ? ";" : "";
                    }
                }
            }
        };
        std::vector<std::thread> pool;
        for (int t = 0; t < threads; ++t) pool.emplace_back(worker, t, frames);
        for (auto& th : pool) th.join();
        if (mainFrame) worker(-1, 1);       // one frame on this (the main) thread
        std::printf("render_frames=%d\nrender_errors=%d\noutput_equals_input_frames=%d\n", rendered.load(),
                    renderErrs.load(), equalFrames.load());
        std::printf("checkouts=%d\ncheckins=%d\noutstanding=%d\ncheckout_prev=%d\ncheckout_next=%d\ncheckout_same=%d\n"
                    "bad_checkouts=%d\n",
                    g_checkouts.load(), g_checkins.load(), g_outstanding.load(), g_nPrev.load(), g_nNext.load(),
                    g_nSame.load(), g_badCheckouts.load());
        std::printf("util_calls=%d\nabort_calls=%d\nfirst_frame_samples=%s\n", g_utilCalls.load(), g_aborts.load(),
                    samples.c_str());
        std::printf("padding_violations=%d\n", paddingBad.load());
        // The panel is drawn after the last frame.
        PF_ParamDef layerParam, slider;
        std::memset(&layerParam, 0, sizeof layerParam);
        std::memset(&slider, 0, sizeof slider);
        std::snprintf(slider.PF_DEF_NAME, sizeof slider.PF_DEF_NAME, "as the host had it");
        PF_ParamDef* panelParams[] = {&layerParam, &slider};
        int panelErrs = effectMain(PF_Cmd_UPDATE_PARAMS_UI, &in, &out, nullptr, nullptr, nullptr) != PF_Err_NONE;
        panelErrs += effectMain(PF_Cmd_UPDATE_PARAMS_UI, &in, &out, panelParams, nullptr, nullptr) != PF_Err_NONE;
        std::printf("panel_errors=%d\npanel_updates=%d\npanel_name=%s\nhost_param_untouched=%d\nsuites_live=%d\n",
                    panelErrs, g_panelUpdates, g_panelName.c_str(),
                    std::strcmp(slider.PF_DEF_NAME, "as the host had it") == 0, g_acquired.load() - g_released.load());
        std::printf("guard_violations=%d\nblur_differs_from_input_frames=%d\nblur_equals_reference_frames=%d\n"
                    "output_untouched_frames=%d\nfirst_render_err=%d\n",
                    guardBad.load(), differing.load(), matchingRef.load(), untouched.load(), firstErr.load());
        if (setdownAfter)
            std::printf("setdown_after_err=%d\n",
                        static_cast<int>(effectMain(PF_Cmd_GLOBAL_SETDOWN, &in, &out, nullptr, nullptr, nullptr)));
        using ReportFn = const char* (*)();
        if (auto report = reinterpret_cast<ReportFn>(dlsym(h, "fmbstub_report"))) std::printf("%s", report());
    }
    std::printf("done=1\n");
    return 0;
}

#endif // FMB_STUB_BRIDGE_ONLY
