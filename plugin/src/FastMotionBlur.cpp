// Fast Motion Blur: effect entry points and command handlers.
// The render blurs through the Swift bridge (fmb_blur). Whatever goes wrong, the picture
// of the current frame passes through untouched. Test mode (fetch=1 or a debug view) is a plain
// pass-through: no blur.
#include "FastMotionBlur.h"

#include "Log.h"
#include "Neighbours.h"
#include "PixelCopy.h"
#include "Settings.h"
#include "SizeRule.h"

#include "AE_Effect.h"
#include "AE_EffectCB.h"
#include "AE_EffectSuites.h"
#include "AE_EffectVers.h"
#include "AEFX_SuiteHandlerTemplate.h"
#include "Param_Utils.h"
#include "PrSDKAESupport.h"
#include "PrSDKPixelFormat.h"
#include "entry.h"
#include "fmb_bridge.h"

#include <pthread.h>
#include <unistd.h>
#include <stdlib.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <exception>
#include <new>
#include <optional>
#include <string>
#include <cstdio>

namespace
{
constexpr A_AppID kPremiereAppId = 'PrMr';
// The numbered test sequence runs at 120 fps: one sequence frame in Premiere ticks.
constexpr PrTime kSeqTicksPerFrame = 254016000000LL / 120;

bool IsPremiere(const PF_InData* in_data)
{
    return in_data->appl_id == kPremiereAppId;
}

// Build id and the active settings are logged once per process,
// on GLOBAL_SETUP and again on the first RENDER (Premiere may skip
// GLOBAL_SETUP when it restores the plugin from its cache).
std::atomic<bool> g_loggedAtSetup{false};
std::atomic<bool> g_loggedAtRender{false};

void LogBuildOnce(std::atomic<bool>& flag, const char* where)
{
    if (!flag.exchange(true))
    {
        fmb::LogInfo("Fast Motion Blur build %s (%s)", FMB_BUILD_ID, where);
        fmb::LogInfo("settings %s, from %s", fmb::describe(fmb::settings()).c_str(), fmb::settingsSource().c_str());
        fmb::LogInfo("swift bridge version %d", static_cast<int>(fmb_bridge_version()));
        // The turns per frame size follow the Mac's memory (4 / 8 / 16); the memory is rounded to whole GB.
        fmb::LogInfo("admission turns %d per frame size, chosen from %llu GB of memory",
                     static_cast<int>(fmb_admission_slots()),
                     static_cast<unsigned long long>((fmb_physical_memory_bytes() + (1ULL << 29)) >> 30));
    }
}

// Asks Premiere to hand us checked-out frames in the same pixel format as the
// render. Version 9 first; if refused, versions 8 down to 5 (never 4: its
// layout differs). Returns the granted version, or 0 if none, and logs it.
int WantCheckedOutFramesToMatchRenderFormat(PF_InData* in_data)
{
    SPBasicSuite* basic = in_data->pica_basicP;
    for (int version = kPFUtilitySuiteVersion9; version >= kPFUtilitySuiteVersion5; --version)
    {
        AEFX_SuiteScoper<PF_UtilitySuite, true> util(basic, kPFUtilitySuite, version);
        if (util.get() == nullptr)
        {
            continue;
        }
        fmb::LogInfo("PF Utility Suite version %d granted", version);
        if (util->EffectWantsCheckedOutFramesToMatchRenderPixelFormat == nullptr)
        {
            fmb::LogError("EffectWantsCheckedOutFramesToMatchRenderPixelFormat missing in version %d", version);
            return 0;
        }
        const PF_Err e = util->EffectWantsCheckedOutFramesToMatchRenderPixelFormat(in_data->effect_ref);
        if (e != PF_Err_NONE)
        {
            fmb::LogError("EffectWantsCheckedOutFramesToMatchRenderPixelFormat returned %d", static_cast<int>(e));
        }
        return version;
    }
    fmb::LogError("PF Utility Suite not available (versions 9..5 refused)");
    return 0;
}

void SetUpPremierePixelFormats(PF_InData* in_data)
{
    SPBasicSuite* basic = in_data->pica_basicP;
    if (basic == nullptr)
    {
        fmb::LogError("GLOBAL_SETUP under Premiere without pica_basicP");
        return;
    }
    {
        AEFX_SuiteScoper<PF_PixelFormatSuite, true> formats(basic, kPFPixelFormatSuite, kPFPixelFormatSuiteVersion);
        if (formats.get() == nullptr)
        {
            fmb::LogError("PF Pixel Format Suite not available");
        }
        else
        {
            PF_Err e = formats->ClearSupportedPixelFormats(in_data->effect_ref);
            if (e == PF_Err_NONE)
            {
                e = formats->AddSupportedPixelFormat(in_data->effect_ref, PrPixelFormat_BGRA_4444_32f);
            }
            if (e == PF_Err_NONE)
            {
                e = formats->AddSupportedPixelFormat(in_data->effect_ref, PrPixelFormat_BGRA_4444_8u);
            }
            if (e != PF_Err_NONE)
            {
                fmb::LogError("pixel format setup returned %d", static_cast<int>(e));
            }
        }
    }
    WantCheckedOutFramesToMatchRenderFormat(in_data);
}

PF_Err GlobalSetup(PF_InData* in_data, PF_OutData* out_data)
{
    out_data->my_version = FMB_VERSION;
    out_data->out_flags = FMB_OUT_FLAGS;
    out_data->out_flags2 = FMB_OUT_FLAGS2;

    LogBuildOnce(g_loggedAtSetup, "GLOBAL_SETUP");
    fmb::LogInfo("GLOBAL_SETUP host appl_id 0x%08x", static_cast<unsigned>(in_data->appl_id));

    if (IsPremiere(in_data))
    {
        SetUpPremierePixelFormats(in_data);
    }
    return PF_Err_NONE;
}

PF_Err ParamsSetup(PF_InData* in_data, PF_OutData* out_data)
{
    PF_ParamDef def;
    AEFX_CLR_STRUCT(def);
    PF_ADD_FLOAT_SLIDERX(
        FMB_BLUR_AMOUNT_NAME, 0.0, 2.0, 0.0, 2.0, 1.5, PF_Precision_HUNDREDTHS, 0, 0, FMB_BLUR_AMOUNT_DISK_ID);
    out_data->num_params = FMB_NUM_PARAMS;
    return PF_Err_NONE;
}

// Maps a Premiere pixel format (or, outside Premiere, the world's depth flag) to our Format.
fmb::Format FormatOf(PrPixelFormat f)
{
    switch (f)
    {
    case PrPixelFormat_BGRA_4444_8u: return fmb::Format::BGRA8;
    case PrPixelFormat_BGRA_4444_32f: return fmb::Format::BGRA32f;
    default: return fmb::Format::Unknown;
    }
}

fmb::Image ImageOf(PF_LayerDef* w, fmb::Format format)
{
    return fmb::Image{w->data, static_cast<int>(w->width), static_cast<int>(w->height),
                      static_cast<int>(w->rowbytes), format};
}

// Format of one world. Under Premiere: asked of the pixel format suite (Unknown if that fails).
// Elsewhere: ARGB8, or Unknown for 16-bit worlds (not handled).
fmb::Format FormatOfWorld(PF_InData* in_data, const PF_PixelFormatSuite* formats, bool premiere, PF_LayerDef* w)
{
    if (premiere && in_data->pica_basicP != nullptr)
    {
        PrPixelFormat pix = PrPixelFormat_Invalid;
        if (formats == nullptr || formats->GetPixelFormat == nullptr || formats->GetPixelFormat(w, &pix) != PF_Err_NONE)
        {
            return fmb::Format::Unknown;
        }
        return FormatOf(pix);
    }
    return PF_WORLD_IS_DEEP(w) ? fmb::Format::Unknown : fmb::Format::ARGB8;
}

// One checkout of the input layer at another time. The check-in happens in the destructor,
// on every path (a failed or empty checkout is checked in too). An error or null data means
// the neighbour is absent; it is never an error for the host.
class NeighbourCheckout
{
public:
    NeighbourCheckout(PF_InData* in_data, long long time, bool fetchIt) : in_data_(in_data)
    {
        AEFX_CLR_STRUCT(def_);
        if (!fetchIt)
        {
            return;
        }
        if (time < INT32_MIN || time > INT32_MAX)
        {
            return; // out of range for the host's 32-bit time: treat as absent, no call made
        }
        called_ = true;
        err_ = PF_CHECKOUT_PARAM(
            in_data_, FMB_PARAM_INPUT, static_cast<A_long>(time), in_data_->time_step, in_data_->time_scale, &def_);
    }
    ~NeighbourCheckout()
    {
        if (called_)
        {
            PF_CHECKIN_PARAM(in_data_, &def_);
        }
    }
    NeighbourCheckout(const NeighbourCheckout&) = delete;
    NeighbourCheckout& operator=(const NeighbourCheckout&) = delete;

    bool present() const { return called_ && err_ == PF_Err_NONE && def_.u.ld.data != nullptr; }
    bool called() const { return called_; }
    bool dataIsNull() const { return def_.u.ld.data == nullptr; }
    PF_Err error() const { return err_; }
    PF_LayerDef* world() { return &def_.u.ld; }

private:
    PF_InData* in_data_;
    PF_ParamDef def_;
    bool called_ = false;
    PF_Err err_ = PF_Err_NONE;
};

std::string DescribeWorld(const char* name, const NeighbourCheckout* c, PF_LayerDef* w, fmb::Format f)
{
    char buf[128];
    if (c != nullptr && !c->called())
    {
        std::snprintf(buf, sizeof buf, "%s not fetched", name);
    }
    else if (c != nullptr && !c->present())
    {
        std::snprintf(buf, sizeof buf, "%s absent err %d", name, static_cast<int>(c->error()));
    }
    else
    {
        std::snprintf(buf, sizeof buf, "%s %dx%d rb %d fmt %d err %d", name, static_cast<int>(w->width),
                      static_cast<int>(w->height), static_cast<int>(w->rowbytes), static_cast<int>(f),
                      c != nullptr ? static_cast<int>(c->error()) : 0);
    }
    return buf;
}

// Per-frame line, only when the setting log=1 is on. Utility-suite functions are called only
// when version 9 was granted.
// askedPrev / askedNext: the two times asked for (when fetchOn), as the host sees them.
void LogFrameInfo(PF_InData* in_data, bool premiere, const std::string& worlds, long long micros, bool fetchOn,
                  long long askedPrev, long long askedNext)
{
    uint64_t tid = 0;
    pthread_threadid_np(nullptr, &tid);
    // PF_ABORT is asked only here (log=1): non-zero means the host wants this render to stop.
    // -1: the host gave no abort callback.
    const int aborted = in_data->inter.abort != nullptr ? static_cast<int>(PF_ABORT(in_data)) : -1;
    char asked[96];
    if (fetchOn)
    {
        std::snprintf(asked, sizeof asked, "ask prev %lld next %lld", askedPrev, askedNext);
    }
    else
    {
        std::snprintf(asked, sizeof asked, "ask none");
    }
    long instance = -1;
    PrTime seqTime = -1;
    PrTime ticksPerFrame = -1;
    double speed = 0.0;
    long tcNow = -1, tcPrev = -1, tcNext = -1;
    int granted = 0;
    if (premiere && in_data->pica_basicP != nullptr)
    {
        AEFX_SuiteScoper<PF_UtilitySuite, true> util(in_data->pica_basicP, kPFUtilitySuite, kPFUtilitySuiteVersion9);
        if (util.get() != nullptr)
        {
            granted = kPFUtilitySuiteVersion9;
            A_long id = -1;
            if (util->GetFilterInstanceID != nullptr && util->GetFilterInstanceID(in_data->effect_ref, &id) == PF_Err_NONE)
                instance = id;
            if (util->GetSequenceTime != nullptr) util->GetSequenceTime(in_data->effect_ref, &seqTime);
            if (util->GetClipSpeed != nullptr) util->GetClipSpeed(in_data->effect_ref, &speed);
            if (util->GetMediaFrameRate != nullptr) util->GetMediaFrameRate(in_data->effect_ref, &ticksPerFrame);
            if (util->GetSourceTrackMediaTimecode2 != nullptr && seqTime >= 0)
            {
                A_long v = -1;
                // Layer parameter 0, no transform, no start-time offset, at t and t +- one sequence frame.
                if (util->GetSourceTrackMediaTimecode2(in_data->effect_ref, 0, false, false, seqTime, &v) == PF_Err_NONE)
                    tcNow = v;
                v = -1;
                if (util->GetSourceTrackMediaTimecode2(
                        in_data->effect_ref, 0, false, false, seqTime - kSeqTicksPerFrame, &v) == PF_Err_NONE)
                    tcPrev = v;
                v = -1;
                if (util->GetSourceTrackMediaTimecode2(
                        in_data->effect_ref, 0, false, false, seqTime + kSeqTicksPerFrame, &v) == PF_Err_NONE)
                    tcNext = v;
            }
        }
    }
    fmb::LogFrame(
        "frame proc %s pid %d tid %llu util v%d instance %ld t %d step %d scale %u seq %lld speed %g mediaFps %lld "
        "tc %ld prev %ld next %ld layer %dx%d down %d/%d,%d/%d quality %d abort %d main %d %s | %s | %lld us",
        getprogname() != nullptr ? getprogname() : "?", static_cast<int>(getpid()),
        static_cast<unsigned long long>(tid), granted, instance, static_cast<int>(in_data->current_time),
        static_cast<int>(in_data->time_step), static_cast<unsigned>(in_data->time_scale),
        static_cast<long long>(seqTime), speed, static_cast<long long>(ticksPerFrame), tcNow, tcPrev, tcNext,
        static_cast<int>(in_data->width), static_cast<int>(in_data->height),
        static_cast<int>(in_data->downsample_x.num), static_cast<int>(in_data->downsample_x.den),
        static_cast<int>(in_data->downsample_y.num), static_cast<int>(in_data->downsample_y.den),
        static_cast<int>(in_data->quality), aborted, pthread_main_np(), asked, worlds.c_str(), micros);
}

// ---- Blur path ----

// Frames that took the blur path, and how many of them ended in the untouched picture. Logged every
// 1000 blur-path frames and at GLOBAL_SETDOWN.
std::atomic<unsigned long long> g_blurFrames{0};
std::atomic<unsigned long long> g_passedFrames{0};
// Blur-path frames whose neighbour checkout came back absent (an error or null data). The previous and next counts
// include the frames where both were absent. Counting only (diagnosis of a rare unblurred frame).
std::atomic<unsigned long long> g_prevAbsent{0}, g_nextAbsent{0}, g_bothAbsent{0};
std::atomic<int> g_lastPrevAbsentErr{0}, g_lastNextAbsentErr{0};
// Frames not blurred because a neighbour has another size (Transform above the effect): looked at, and skipped
// without asking the host for a neighbour. See SizeRule.h.
fmb::SizeRule g_sizeRule;
std::atomic<unsigned long long> g_otherSize{0}, g_otherSizeSkipped{0};
// Shown in the Effect Controls panel in place of the slider's name. The panel has room for about 22 letters.
constexpr char kWarningName[] = "Put above Transform!";
static_assert(sizeof kWarningName <= PF_MAX_EFFECT_PARAM_NAME_LEN + 1, "the host cuts longer parameter names");

// One log line per kind of failure per process.
enum class Kind
{
    Layout,
    Instance,
    NeighbourSize,
    Admission,
    NoTurn,
    AbsentPrev,
    AbsentNext,
    AbsentBoth,
    BridgeStatus, // + the status, see StatusKind
    Count
};
std::atomic<bool> g_loggedKind[16];
bool FirstTime(int kind)
{
    return !g_loggedKind[kind].exchange(true);
}
int StatusKind(int32_t status)
{
    switch (status)
    {
    case FMB_PASS_THROUGH: return static_cast<int>(Kind::BridgeStatus);
    case FMB_ERR_ARGS: return static_cast<int>(Kind::BridgeStatus) + 1;
    case FMB_ERR_ENGINE: return static_cast<int>(Kind::BridgeStatus) + 2;
    case FMB_ERR_TIMEOUT: return static_cast<int>(Kind::BridgeStatus) + 3;
    default: return static_cast<int>(Kind::BridgeStatus) + 4;
    }
}

int32_t BridgeFormat(fmb::Format f)
{
    return f == fmb::Format::BGRA8 ? FMB_FORMAT_BGRA8 : FMB_FORMAT_BGRA32F;
}

fmb_image BridgeImage(const fmb::Image& i)
{
    fmb_image r;
    r.data = i.data;
    r.width = i.width;
    r.height = i.height;
    r.rowBytes = i.rowBytes;
    r.format = BridgeFormat(i.format);
    return r;
}

bool IsBlurFormat(fmb::Format f)
{
    return f == fmb::Format::BGRA8 || f == fmb::Format::BGRA32f;
}

const char* AbsentWhy(const NeighbourCheckout& c)
{
    return !c.called() ? "no checkout made" : c.error() != PF_Err_NONE ? "error" : "null data";
}

// Counts the neighbours of a blur-path frame that came back absent and logs the first of each kind, always.
void NoteAbsentNeighbours(const NeighbourCheckout& prev, const NeighbourCheckout& next)
{
    const bool pa = !prev.present(), na = !next.present();
    if (!pa && !na)
    {
        return;
    }
    if (pa)
    {
        ++g_prevAbsent;
        g_lastPrevAbsentErr = static_cast<int>(prev.error());
        if (FirstTime(static_cast<int>(Kind::AbsentPrev)))
        {
            fmb::LogInfo("neighbour absent: previous frame (%s, PF_Err %d, data %s)", AbsentWhy(prev),
                         static_cast<int>(prev.error()), prev.dataIsNull() ? "null" : "set");
        }
    }
    if (na)
    {
        ++g_nextAbsent;
        g_lastNextAbsentErr = static_cast<int>(next.error());
        if (FirstTime(static_cast<int>(Kind::AbsentNext)))
        {
            fmb::LogInfo("neighbour absent: next frame (%s, PF_Err %d, data %s)", AbsentWhy(next),
                         static_cast<int>(next.error()), next.dataIsNull() ? "null" : "set");
        }
    }
    if (pa && na)
    {
        ++g_bothAbsent;
        if (FirstTime(static_cast<int>(Kind::AbsentBoth)))
        {
            fmb::LogInfo("neighbour absent: both frames (previous: %s, PF_Err %d, data %s; next: %s, PF_Err %d, "
                         "data %s)",
                         AbsentWhy(prev), static_cast<int>(prev.error()), prev.dataIsNull() ? "null" : "set",
                         AbsentWhy(next), static_cast<int>(next.error()), next.dataIsNull() ? "null" : "set");
        }
    }
}

// "absent prev 3, next 1, both 0; same picture as current prev 2, next 0, both 0", for the two summary lines.
std::string NeighbourCounts()
{
    uint64_t sp = 0, sn = 0, sb = 0;
    fmb_same_picture_counts(&sp, &sn, &sb);
    char buf[280];
    std::snprintf(buf, sizeof buf,
                  "neighbours absent: previous %llu, next %llu, both %llu; same picture as current: previous %llu, "
                  "next %llu, both %llu; neighbours of another size: %llu seen, %llu skipped",
                  g_prevAbsent.load(), g_nextAbsent.load(), g_bothAbsent.load(),
                  static_cast<unsigned long long>(sp), static_cast<unsigned long long>(sn),
                  static_cast<unsigned long long>(sb), g_otherSize.load(), g_otherSizeSkipped.load());
    return buf;
}

// The picture of this frame is the result: used for every failure.
void PassedThrough(const fmb::Image& cur, const fmb::Image& dst)
{
    fmb::passThrough(cur, dst);
    ++g_passedFrames;
}

// Counts a blur-path frame at its start and logs the tally after every 1000th frame, once that frame is
// finished (on every way out of RenderBlur).
struct FrameTally
{
    unsigned long long number;
    FrameTally() : number(++g_blurFrames) {}
    ~FrameTally()
    {
        if (number % 1000 == 0)
        {
            fmb::LogInfo("blur: %llu frames so far, %llu passed through (bridge counted %llu), %s", number,
                         g_passedFrames.load(), static_cast<unsigned long long>(fmb_passed_through()),
                         NeighbourCounts().c_str());
        }
    }
};

double Ratio(const PF_RationalScale& r)
{
    return r.den != 0 ? static_cast<double>(r.num) / static_cast<double>(r.den) : 1.0;
}

bool SameSize(const PF_LayerDef* a, const PF_LayerDef* b)
{
    return a->width == b->width && a->height == b->height;
}

fmb::Size SizeOf(const PF_LayerDef* w)
{
    return fmb::Size{static_cast<int>(w->width), static_cast<int>(w->height)};
}

struct Speed
{
    double value = 1.0;
    const char* source = "default";
};

// Forced speed, else the clip speed Premiere reports when it differs from 1, else the speed the bridge
// reads from the clip times, else 1.
Speed ChooseSpeed(PF_InData* in_data, const fmb::Settings& cfg, const PF_UtilitySuite* util, long instance)
{
    Speed sp;
    if (!cfg.speedAuto)
    {
        sp.value = cfg.speed;
        sp.source = "forced";
        return sp;
    }
    double clip = 0.0;
    if (util != nullptr && util->GetClipSpeed != nullptr && util->GetClipSpeed(in_data->effect_ref, &clip) == PF_Err_NONE &&
        std::isfinite(clip) && std::fabs(clip - 1.0) > 0.001)
    {
        sp.value = clip;
        sp.source = "clip";
        return sp;
    }
    const double noted = fmb_note_time(static_cast<uint64_t>(instance), static_cast<int64_t>(in_data->current_time),
                                       static_cast<int64_t>(in_data->time_step));
    if (std::isfinite(noted) && noted != 0.0)
    {
        sp.value = noted;
        sp.source = "times";
    }
    return sp;
}

// A place in the queue for the neighbour checkouts (fmb_admit): only a few render threads per frame size hold
// checked-out neighbours and converted frames at once. Declared before the checkouts, so its destructor (fmb_leave)
// runs after both check-ins, on every path out of RenderBlur. Ticket 0 (the main thread, a nested render) gives
// nothing back.
class AdmissionTicket
{
public:
    AdmissionTicket(int32_t width, int32_t height, bool onMainThread)
    {
        status_ = fmb_admit(width, height, onMainThread ? 1 : 0, &ticket_);
        if (status_ != FMB_OK)
        {
            ticket_ = 0;
        }
    }
    ~AdmissionTicket() { fmb_leave(ticket_); }
    AdmissionTicket(const AdmissionTicket&) = delete;
    AdmissionTicket& operator=(const AdmissionTicket&) = delete;

    bool admitted() const { return status_ == FMB_OK; }

private:
    int32_t status_ = FMB_PASS_THROUGH;
    uint64_t ticket_ = 0;
};

// Result of the blur path: PF_Err_NONE (the output is written, blurred or passed through), or the host's
// interrupt value (the output is not written).
PF_Err RenderBlur(PF_InData* in_data, const fmb::Settings& cfg, PF_LayerDef* input, PF_LayerDef* output,
                  fmb::Format inFormat, fmb::Format outFormat, double sliderAmount, bool premiere,
                  const PF_PixelFormatSuite* formats, std::chrono::steady_clock::time_point started)
{
    FrameTally tally;
    const fmb::Image cur = ImageOf(input, inFormat);
    const fmb::Image dst = ImageOf(output, outFormat);
    if (!IsBlurFormat(inFormat) || !fmb::sameLayout(cur, dst))
    {
        if (FirstTime(static_cast<int>(Kind::Layout)))
        {
            fmb::LogError("blur skipped: input %dx%d rb %d fmt %d, output %dx%d rb %d fmt %d differ or are unknown; "
                          "passing the picture through",
                          cur.width, cur.height, cur.rowBytes, static_cast<int>(inFormat), dst.width, dst.height,
                          dst.rowBytes, static_cast<int>(outFormat));
        }
        PassedThrough(cur, dst);
        return PF_Err_NONE;
    }

    // Instance id and speed: only the Utility Suite version 9 has them.
    long instance = -1;
    std::optional<AEFX_SuiteScoper<PF_UtilitySuite, true>> util;
    if (premiere && in_data->pica_basicP != nullptr)
    {
        util.emplace(in_data->pica_basicP, kPFUtilitySuite, kPFUtilitySuiteVersion9);
    }
    const PF_UtilitySuite* u = util.has_value() ? util->get() : nullptr;
    A_long id = -1;
    if (u == nullptr || u->GetFilterInstanceID == nullptr || u->GetFilterInstanceID(in_data->effect_ref, &id) != PF_Err_NONE)
    {
        if (FirstTime(static_cast<int>(Kind::Instance)))
        {
            fmb::LogError("blur skipped: the filter instance id is not available; passing the picture through");
        }
        PassedThrough(cur, dst);
        return PF_Err_NONE;
    }
    instance = id;
    const Speed speed = ChooseSpeed(in_data, cfg, u, instance);
    const fmb::NeighbourPlan plan = fmb::planNeighbours(sliderAmount, speed.value);

    // Transform above the effect: this clip's neighbours keep coming back in another size, so do not ask for them.
    const fmb::Layer layer{{static_cast<int>(in_data->width), static_cast<int>(in_data->height)},
                           Ratio(in_data->downsample_x), Ratio(in_data->downsample_y)};
    if (g_sizeRule.skip(instance, SizeOf(input), layer))
    {
        ++g_otherSizeSkipped;
        PassedThrough(cur, dst);
        if (fmb::logEnabled())
        {
            fmb::LogFrame("frame skipped instance %ld t %d in %dx%d", instance, static_cast<int>(in_data->current_time),
                          cur.width, cur.height);
        }
        return PF_Err_NONE;
    }

    // Neighbours: current time -/+ steps source frames (time_step is one source frame, checked > 0 by the caller).
    const long long distance = static_cast<long long>(plan.steps) * static_cast<long long>(in_data->time_step);
    const long long now = in_data->current_time;
    const AdmissionTicket admission(static_cast<int32_t>(input->width), static_cast<int32_t>(input->height),
                                    pthread_main_np() != 0);
    if (!admission.admitted())
    {
        // The bridge refused at once (pass-through after 2 timeouts, a side above 8192, no gate for this size):
        // no checkout, the picture goes through. (A wait that ran out the limit is FMB_OK: the frame is blurred.)
        if (FirstTime(static_cast<int>(Kind::Admission)))
        {
            fmb::LogError("blur skipped: waited too long for a turn; passing the picture through");
        }
        PassedThrough(cur, dst);
        return PF_Err_NONE;
    }
    // "Always blur": a call that waited the whole limit goes on without a slot.
    if (fmb_admitted_without_slot() > 0 && FirstTime(static_cast<int>(Kind::NoTurn)))
    {
        fmb::LogError("blur continues without a turn: waited too long; memory limit not applied to this frame");
    }
    NeighbourCheckout prev(in_data, now - distance, true);
    // One neighbour of another size settles the frame: the second is not asked for.
    const bool prevOtherSize = prev.present() && !SameSize(prev.world(), input);
    NeighbourCheckout next(in_data, now + distance, !prevOtherSize);

    // Interrupted: everything is checked in by the destructors; the output is not written.
    if (in_data->inter.abort != nullptr)
    {
        const PF_Err aborted = PF_ABORT(in_data);
        if (aborted != PF_Err_NONE)
        {
            return aborted;
        }
    }

    fmb::Format prevFmt = fmb::Format::Unknown, nextFmt = fmb::Format::Unknown;
    fmb_image curImg = BridgeImage(cur), outImg = BridgeImage(dst), prevImg{}, nextImg{};
    const bool nextOtherSize = next.present() && !SameSize(next.world(), input);
    if (prev.present())
    {
        prevFmt = FormatOfWorld(in_data, formats, premiere, prev.world());
    }
    if (next.present())
    {
        nextFmt = FormatOfWorld(in_data, formats, premiere, next.world());
    }
    int32_t status = FMB_PASS_THROUGH;
    long long bridgeMicros = 0;
    fmb_timing timing{}; // all zero unless this frame called fmb_blur (log=1 only)
    if (prevOtherSize || nextOtherSize)
    {
        // A neighbour of another size shows another picture area: no blur.
        ++g_otherSize;
        g_sizeRule.failed(instance, SizeOf(input));
        if (FirstTime(static_cast<int>(Kind::NeighbourSize)))
        {
            fmb::LogError("blur skipped: a neighbour frame has another size than the current frame; "
                          "put Fast Motion Blur above Transform");
        }
        PassedThrough(cur, dst);
    }
    else
    {
        NoteAbsentNeighbours(prev, next);
        if (prev.present() && next.present())
        {
            g_sizeRule.matched(instance, SizeOf(input));
        }
        const bool prevOk = prev.present() && IsBlurFormat(prevFmt);
        const bool nextOk = next.present() && IsBlurFormat(nextFmt);
        if (prevOk) prevImg = BridgeImage(ImageOf(prev.world(), prevFmt));
        if (nextOk) nextImg = BridgeImage(ImageOf(next.world(), nextFmt));
        const auto t0 = std::chrono::steady_clock::now();
        status = fmb_blur(&curImg, prevOk ? &prevImg : nullptr, nextOk ? &nextImg : nullptr,
                          static_cast<float>(plan.effectiveAmount), &outImg, pthread_main_np());
        bridgeMicros =
            std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - t0).count();
        if (fmb::logEnabled())
        {
            fmb_last_timing(&timing); // the record of this thread's call, read before anything else runs
        }
        if (status != FMB_OK)
        {
            if (FirstTime(StatusKind(status)))
            {
                fmb::LogError("blur not done, status %d (1 pass-through, -1 arguments, -2 engine, -3 timeout); "
                              "passing the picture through",
                              static_cast<int>(status));
            }
            PassedThrough(cur, dst);
        }
    }

    if (fmb::logEnabled())
    {
        const long long micros = std::chrono::duration_cast<std::chrono::microseconds>(
                                     std::chrono::steady_clock::now() - started)
                                     .count();
        const std::string worlds = DescribeWorld("in", nullptr, input, inFormat) + "; " +
                                   DescribeWorld("out", nullptr, output, outFormat) + "; " +
                                   DescribeWorld("prev", &prev, prev.world(), prevFmt) + "; " +
                                   DescribeWorld("next", &next, next.world(), nextFmt) + "; same not fetched";
        LogFrameInfo(in_data, premiere, worlds, micros, true, now - distance, now + distance);
        fmb::LogFrame("frame blur speed %g (%s) steps %d amount %g -> %g status %d bridge %.3f ms"
                      " | admit %.3f lock %.3f held %.3f in %.3f flowP %.3f flowN %.3f smear %.3f out %.3f flows %d+%d"
                      " | absent %s same %s",
                      speed.value, speed.source, plan.steps, sliderAmount, plan.effectiveAmount,
                      static_cast<int>(status), static_cast<double>(bridgeMicros) / 1000.0, timing.admitWaitMs,
                      timing.lockWaitMs, timing.lockHeldMs, timing.convertInMs, timing.flowPrevMs,
                      timing.flowNextMs, timing.smearMs, timing.convertOutMs,
                      static_cast<int>(timing.flowsComputed), static_cast<int>(timing.flowsReused),
                      prevOtherSize                ? "none"
                      : prev.present() ? (next.present() ? "none" : "next") : (next.present() ? "prev" : "both"),
                      (timing.samePicture & 3) == 3 ? "both" : (timing.samePicture & 1) ? "prev"
                                                                 : (timing.samePicture & 2) ? "next" : "none");
    }
    return PF_Err_NONE;
}

// The picture passes through; with fetch on, the neighbours are checked out first (and always
// checked in), and a debug view may be drawn. Each world is read with its own width, height,
// rowbytes and format; any mismatch is handled inside fmb (never out of bounds).
PF_Err Render(PF_InData* in_data, PF_ParamDef* params[], PF_LayerDef* output)
{
    LogBuildOnce(g_loggedAtRender, "first RENDER");
    if (params == nullptr || params[FMB_PARAM_INPUT] == nullptr || output == nullptr)
    {
        return PF_Err_NONE;
    }
    const auto started = std::chrono::steady_clock::now();
    const fmb::Settings& cfg = fmb::settings();
    const bool premiere = IsPremiere(in_data);
    PF_LayerDef* input = &params[FMB_PARAM_INPUT]->u.ld;

    std::optional<AEFX_SuiteScoper<PF_PixelFormatSuite, true>> formatSuite;
    if (premiere && in_data->pica_basicP != nullptr)
    {
        formatSuite.emplace(in_data->pica_basicP, kPFPixelFormatSuite, kPFPixelFormatSuiteVersion);
    }
    const PF_PixelFormatSuite* formats = formatSuite.has_value() ? formatSuite->get() : nullptr;

    const fmb::Format inFormat = FormatOfWorld(in_data, formats, premiere, input);
    const fmb::Format outFormat = FormatOfWorld(in_data, formats, premiere, output);

    // Blur path: the slider is read from parameter 1 (a missing parameter counts as 0). Test mode
    // (fetch=1 or a debug view), blur=0, an amount below 0.005 and an unusable time step all keep the
    // test-mode path: no checkout, no bridge call, plain pass-through.
    double slider = 0.0;
    if (params[FMB_PARAM_BLUR_AMOUNT] != nullptr)
    {
        slider = params[FMB_PARAM_BLUR_AMOUNT]->u.fs_d.value;
        slider = std::isnan(slider) ? 0.0 : std::min(std::max(slider, 0.0), 2.0);
    }
    const bool testMode = cfg.fetch || cfg.debugView != fmb::DebugView::Off;
    if (cfg.blur && !testMode && slider >= 0.005 && in_data->time_step > 0 && in_data->time_scale > 0)
    {
        return RenderBlur(in_data, cfg, input, output, inFormat, outFormat, slider, premiere, formats, started);
    }

    // Neighbours: only when fetch is on and the time step is usable (no divide, no checkout otherwise).
    const bool stepOk = in_data->time_step > 0 && in_data->time_scale > 0;
    const bool fetch = cfg.fetch && stepOk;
    // Test mode: the neighbours are fetchStep x speed (forced, else 1) source frames away.
    const long long now = in_data->current_time;
    const long long distance = fmb::testFetchDistance(cfg, in_data->time_step);
    const long long prevTime = now - distance;
    const long long nextTime = now + distance;
    NeighbourCheckout prev(in_data, prevTime, fetch);
    NeighbourCheckout next(in_data, nextTime, fetch);
    NeighbourCheckout same(in_data, now, fetch && cfg.debugView == fmb::DebugView::Diff);

    const fmb::Image cur = ImageOf(input, inFormat);
    const fmb::Image dst = ImageOf(output, outFormat);
    fmb::Image prevImg{}, nextImg{}, sameImg{};
    fmb::Format prevFmt = fmb::Format::Unknown, nextFmt = fmb::Format::Unknown, sameFmt = fmb::Format::Unknown;
    if (prev.present())
    {
        prevFmt = FormatOfWorld(in_data, formats, premiere, prev.world());
        prevImg = ImageOf(prev.world(), prevFmt);
    }
    if (next.present())
    {
        nextFmt = FormatOfWorld(in_data, formats, premiere, next.world());
        nextImg = ImageOf(next.world(), nextFmt);
    }
    if (same.present())
    {
        sameFmt = FormatOfWorld(in_data, formats, premiere, same.world());
        sameImg = ImageOf(same.world(), sameFmt);
    }

    bool exact;
    if (fetch && cfg.debugView != fmb::DebugView::Off)
    {
        exact = fmb::drawDebug(cfg.debugView, cur, prev.present() ? &prevImg : nullptr,
                               next.present() ? &nextImg : nullptr, same.present() ? &sameImg : nullptr, dst,
                               cfg.resize);
    }
    else
    {
        exact = fmb::passThrough(cur, dst);
    }
    if (!exact && cfg.debugView == fmb::DebugView::Off)
    {
        static std::atomic<bool> loggedOnce{false};
        if (!loggedOnce.exchange(true))
        {
            fmb::LogError("pass-through could not copy exactly (in %dx%d rb %d fmt %d, out %dx%d rb %d fmt %d)",
                          static_cast<int>(input->width), static_cast<int>(input->height),
                          static_cast<int>(input->rowbytes), static_cast<int>(inFormat),
                          static_cast<int>(output->width), static_cast<int>(output->height),
                          static_cast<int>(output->rowbytes), static_cast<int>(outFormat));
        }
    }

    // A debug view that could not be drawn shows the plain picture, which looks like "nothing
    // happened". Say so once per process (log=0 included) so a test run can tell the cases apart.
    if (cfg.debugView != fmb::DebugView::Off && (!fetch || !exact))
    {
        static std::atomic<bool> loggedDebugOnce{false};
        if (!loggedDebugOnce.exchange(true))
        {
            fmb::LogError("debug view not drawn, showing the plain picture (%s; fetch %s; prev %s, next %s, same %s; "
                          "in %dx%d fmt %d, out %dx%d fmt %d)",
                          fmb::describe(cfg).c_str(), fetch ? "on" : "off (time step unusable)",
                          prev.present() ? "present" : "absent", next.present() ? "present" : "absent",
                          same.present() ? "present" : "absent", static_cast<int>(input->width),
                          static_cast<int>(input->height), static_cast<int>(inFormat),
                          static_cast<int>(output->width), static_cast<int>(output->height),
                          static_cast<int>(outFormat));
        }
    }

    if (fmb::logEnabled())
    {
        const long long micros = std::chrono::duration_cast<std::chrono::microseconds>(
                                     std::chrono::steady_clock::now() - started)
                                     .count();
        const std::string worlds = DescribeWorld("in", nullptr, input, inFormat) + "; " +
                                   DescribeWorld("out", nullptr, output, outFormat) + "; " +
                                   DescribeWorld("prev", &prev, prev.world(), prevFmt) + "; " +
                                   DescribeWorld("next", &next, next.world(), nextFmt) + "; " +
                                   DescribeWorld("same", &same, same.world(), sameFmt);
        LogFrameInfo(in_data, premiere, worlds, micros, fetch, prevTime, nextTime);
    }
    return PF_Err_NONE;
}

// The Effect Controls panel is about to be drawn: names the slider after what the last rendered frame of this effect
// instance showed. Cosmetic: the host neither saves the name nor makes an undo step for it. Premiere sends this when a
// clip is selected or its effects are edited, before it renders the edited clip, so a change shows on the next selection.
PF_Err UpdateParamsUI(PF_InData* in_data, PF_ParamDef* params[])
{
    if (!IsPremiere(in_data) || in_data->pica_basicP == nullptr || params == nullptr ||
        params[FMB_PARAM_BLUR_AMOUNT] == nullptr)
    {
        return PF_Err_NONE;
    }
    A_long id = -1;
    {
        AEFX_SuiteScoper<PF_UtilitySuite, true> util(in_data->pica_basicP, kPFUtilitySuite, kPFUtilitySuiteVersion9);
        if (util.get() == nullptr || util->GetFilterInstanceID == nullptr ||
            util->GetFilterInstanceID(in_data->effect_ref, &id) != PF_Err_NONE)
        {
            return PF_Err_NONE;
        }
    }
    AEFX_SuiteScoper<PF_ParamUtilsSuite3, true> ui(in_data->pica_basicP, kPFParamUtilsSuite, kPFParamUtilsSuiteVersion3);
    if (ui.get() == nullptr || ui->PF_UpdateParamUI == nullptr)
    {
        return PF_Err_NONE;
    }
    const bool warn = g_sizeRule.warns(id);
    PF_ParamDef def = *params[FMB_PARAM_BLUR_AMOUNT]; // the host's own copy is read-only
    std::snprintf(def.PF_DEF_NAME, sizeof def.PF_DEF_NAME, "%s", warn ? kWarningName : FMB_BLUR_AMOUNT_NAME);
    const PF_Err e = ui->PF_UpdateParamUI(in_data->effect_ref, FMB_PARAM_BLUR_AMOUNT, &def);
    if (fmb::logEnabled())
    {
        fmb::LogFrame("panel instance %ld warning %s main %d was '%s' err %d", static_cast<long>(id), warn ? "on" : "off",
                      pthread_main_np(), params[FMB_PARAM_BLUR_AMOUNT]->PF_DEF_NAME, static_cast<int>(e));
    }
    return PF_Err_NONE;
}

PF_Err Dispatch(
    PF_Cmd cmd, PF_InData* in_data, PF_OutData* out_data, PF_ParamDef* params[], PF_LayerDef* output)
{
    switch (cmd)
    {
    case PF_Cmd_GLOBAL_SETUP:
        return GlobalSetup(in_data, out_data);
    case PF_Cmd_PARAMS_SETUP:
        return ParamsSetup(in_data, out_data);
    case PF_Cmd_RENDER:
        return Render(in_data, params, output);
    case PF_Cmd_UPDATE_PARAMS_UI:
        return UpdateParamsUI(in_data, params);
    case PF_Cmd_GLOBAL_SETDOWN:
    {
        uint64_t tid = 0;
        pthread_threadid_np(nullptr, &tid);
        fmb::LogInfo("GLOBAL_SETDOWN tid %llu main %d", static_cast<unsigned long long>(tid), pthread_main_np());
        fmb::LogInfo("blur frames passed through: effect %llu of %llu, bridge %llu, %s; last absent error: previous "
                     "%d, next %d",
                     g_passedFrames.load(), g_blurFrames.load(), static_cast<unsigned long long>(fmb_passed_through()),
                     NeighbourCounts().c_str(), g_lastPrevAbsentErr.load(), g_lastNextAbsentErr.load());
        fmb_shutdown();
        return PF_Err_NONE;
    }
    default:
        return PF_Err_NONE; // unknown commands are not an error
    }
}
} // namespace

extern "C" DllExport PF_Err PluginDataEntryFunction2(
    PF_PluginDataPtr inPtr,
    PF_PluginDataCB2 inPluginDataCallBackPtr,
    SPBasicSuite* inSPBasicSuitePtr,
    const char* inHostName,
    const char* inHostVersion) noexcept
{
    (void)inSPBasicSuitePtr;
    (void)inHostName;
    (void)inHostVersion;
    PF_Err result = PF_Err_INVALID_CALLBACK;
    try
    {
        PF_REGISTER_EFFECT_EXT2(
            inPtr,
            inPluginDataCallBackPtr,
            FMB_NAME,
            FMB_MATCH_NAME,
            FMB_CATEGORY,
            FMB_RESERVED_INFO_VALUE,
            FMB_ENTRY_POINT,
            "");
    }
    catch (...)
    {
        result = PF_Err_INTERNAL_STRUCT_DAMAGED;
    }
    return result;
}

extern "C" DllExport PF_Err EffectMain(
    PF_Cmd cmd, PF_InData* in_data, PF_OutData* out_data, PF_ParamDef* params[], PF_LayerDef* output, void* extra) noexcept
{
    (void)extra;
    PF_Err err = PF_Err_NONE;
    try
    {
        err = Dispatch(cmd, in_data, out_data, params, output);
    }
    catch (PF_Err& thrown)
    {
        err = thrown;
        fmb::LogError("command %d threw PF_Err %d", static_cast<int>(cmd), static_cast<int>(thrown));
    }
    catch (std::bad_alloc&)
    {
        err = PF_Err_OUT_OF_MEMORY;
        fmb::LogError("command %d: out of memory", static_cast<int>(cmd));
    }
    catch (std::exception& e)
    {
        err = PF_Err_INTERNAL_STRUCT_DAMAGED;
        fmb::LogError("command %d threw std::exception: %s", static_cast<int>(cmd), e.what());
    }
    catch (...)
    {
        err = PF_Err_INTERNAL_STRUCT_DAMAGED;
        fmb::LogError("command %d threw an unknown exception", static_cast<int>(cmd));
    }
    return err;
}
