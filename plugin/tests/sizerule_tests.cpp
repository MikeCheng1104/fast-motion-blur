// Host-free tests for the "put it above Transform" safety net.
#include "SizeRule.h"

#include <atomic>
#include <cstdio>
#include <thread>
#include <vector>

using namespace fmb;

static int g_fail = 0, g_checks = 0;
#define CHECK(c)                                                                         \
    do {                                                                                 \
        ++g_checks;                                                                      \
        if (!(c)) { ++g_fail; std::printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #c); } \
    } while (0)

// Measured in Premiere: 2560x1440 clip, Transform at scale 120 above the effect.
static const Size kNative{2560, 1440}, kScaled{3072, 1728};
static const Layer kLayer{kNative}, kHalf{kNative, 0.5, 0.5};

// Plays `frames` frames of a clip that always fails; returns how many were looked at.
static int play(SizeRule& r, int frames, Size size = kScaled, const Layer& layer = kLayer)
{
    int looked = 0;
    for (int i = 0; i < frames; ++i)
    {
        if (r.skip(7, size, layer)) continue;
        ++looked;
        r.failed(7, size);
    }
    return looked;
}

static void testSkipsAfterStreak()
{
    SizeRule r;
    CHECK(play(r, 8) == 8);
    for (int i = 1; i < SizeRule::kRecheckEvery; ++i) CHECK(r.skip(7, kScaled, kLayer));
    CHECK(!r.skip(7, kScaled, kLayer)); // looked at again
    CHECK(r.skip(7, kScaled, kLayer));
    CHECK(!r.skip(8, kScaled, kLayer)); // another clip
    SizeRule whole;
    CHECK(play(whole, 457) == 8 + (457 - 8) / 32); // the measured test clip
    SizeRule small;
    CHECK(play(small, 457, Size{2586, 1454}) == 8 + (457 - 8) / 32); // scale 101
}

// Whatever happened before: a frame of the layer's own size is looked at.
static void testLayerSizeIsNeverSkipped()
{
    SizeRule r;
    CHECK(play(r, 500, kNative) == 500);             // snaps in slow motion, shakes, a dragged slider
    CHECK(play(r, 500, Size{1280, 720}, kHalf) == 500);
    CHECK(play(r, 500, Size{1279, 721}, kHalf) == 500);
    CHECK(play(r, 500, kNative, kHalf) == 500);      // scale 200 at half resolution: the full size again
    play(r, 500);                                    // the effect is below Transform ...
    CHECK(!r.skip(7, kNative, kLayer));           // ... and was moved above it
    SizeRule unknown;
    CHECK(play(unknown, 500, kScaled, Layer{Size{0, 0}}) == 500); // the host does not tell the layer's size
}

static void testAMatchEndsSkippingForGood()
{
    SizeRule r;
    play(r, 100);
    CHECK(r.skip(7, kScaled, kLayer));
    r.matched(7, kScaled);
    CHECK(play(r, 500) == 500);
}

static void testWarning()
{
    SizeRule r;
    CHECK(!r.warns(7));
    r.matched(7, kNative);
    CHECK(!r.warns(7));
    r.failed(7, kScaled);
    CHECK(r.warns(7));
    CHECK(!r.warns(8)); // another clip
    r.matched(7, kNative);
    CHECK(!r.warns(7));
    play(r, 8);
    r.matched(7, kNative);
    CHECK(r.skip(7, kScaled, kLayer)); // a skipped frame is not blurred either
    CHECK(r.warns(7));
}

static void testTablesStayBounded()
{
    SizeRule r;
    r.failed(1, kScaled);
    for (int i = 0; i < 20000; ++i) r.failed(1000 + i, Size{3000 + i, 1000});
    CHECK(r.warns(1));
    CHECK(!r.warns(20000)); // a full table learns nothing new
    r.matched(1, kNative);
    CHECK(!r.warns(1)); // and forgets nothing
}

static void testThreads()
{
    SizeRule r;
    std::atomic<int> looked{0}, wrong{0};
    std::vector<std::thread> pool;
    for (int t = 0; t < 16; ++t)
        pool.emplace_back([&] {
            for (int i = 0; i < 2000; ++i)
            {
                if (r.skip(5, kNative, kLayer) || r.warns(5)) ++wrong; // a healthy clip next to the failing one
                r.matched(5, kNative);
                if (r.skip(7, kScaled, kLayer)) continue;
                ++looked;
                r.failed(7, kScaled);
                if (!r.warns(7)) ++wrong;
            }
        });
    for (auto& t : pool) t.join();
    CHECK(wrong == 0);
    CHECK(looked < 32000 / 32 + 8 + 16 + 16);
}

int main()
{
    testSkipsAfterStreak();
    testLayerSizeIsNeverSkipped();
    testAMatchEndsSkippingForGood();
    testWarning();
    testTablesStayBounded();
    testThreads();
    std::printf("sizerule_tests: %d checks, %d failed\n", g_checks, g_fail);
    return g_fail == 0 ? 0 : 1;
}
