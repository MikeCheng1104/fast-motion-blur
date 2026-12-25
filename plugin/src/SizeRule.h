// Fast Motion Blur: the "put it above Transform" safety net.
//
// When an effect that moves, scales or rotates the picture (Transform) sits above ours, Premiere hands over
// neighbour frames of another size than the current frame. Such a frame is never blurred. SizeRule remembers
// which clips are in that state, so that
//   1. most of their later frames ask the host for no neighbour at all (each request makes the host render), and
//   2. the Effect Controls panel can show a warning until the order of the effects is right again.
//
// A skipped frame stays sharp, so a frame is skipped only if all of this holds:
//   - its size is not the size of the untransformed layer. A clip whose effects are in the right order, and the
//     still part of an animated Transform, have the layer's own size: they are always looked at;
//   - frames of the same effect instance and the same size failed kFailuresToSkip times;
//   - no frame of that instance and size ever had matching neighbours in this process.
// No SDK types here, so it compiles and tests without a host. Thread-safe.
#ifndef FMB_SIZERULE_H
#define FMB_SIZERULE_H

#include <cstddef>
#include <cstdint>
#include <map>
#include <mutex>
#include <tuple>

namespace fmb
{
struct Size
{
    int width;
    int height;
};

// The size of the untransformed layer in this render: its full size and the host's downsampling (num / den).
struct Layer
{
    Size full;
    double scaleX = 1.0;
    double scaleY = 1.0;
};

class SizeRule
{
public:
    static constexpr int kFailuresToSkip = 8;         // failures before frames are skipped
    static constexpr int kRecheckEvery = 32;          // while skipping, every 32nd frame is looked at anyway
    static constexpr std::size_t kMaxEntries = 4096;  // per table; a full table learns nothing new

    // Asked before any neighbour checkout. True: pass the picture through, ask the host for nothing.
    bool skip(std::int64_t instance, Size current, const Layer& layer);

    // A neighbour came back with another size than the current frame.
    void failed(std::int64_t instance, Size current);

    // Both neighbours came back and have the current frame's size.
    void matched(std::int64_t instance, Size current);

    // True if the last frame of this instance was not blurred for this reason.
    bool warns(std::int64_t instance);

private:
    struct Streak
    {
        int failures = 0;
        int skipped = 0; // since the last look
        bool matched = false;
    };
    std::mutex mutex_;
    std::map<std::tuple<std::int64_t, int, int>, Streak> streaks_;
    std::map<std::int64_t, bool> warnings_; // only instances that failed at least once
};
} // namespace fmb

#endif
