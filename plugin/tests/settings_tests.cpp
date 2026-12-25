// Host-free tests for the settings parser and the test-mode neighbour distance.
#include "Settings.h"

#include <cstdio>
#include <string>

using namespace fmb;

static int g_fail = 0, g_checks = 0;
#define CHECK(c)                                                                         \
    do {                                                                                 \
        ++g_checks;                                                                      \
        if (!(c)) { ++g_fail; std::printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #c); } \
    } while (0)

static void testDefaults()
{
    const Settings s = parseSettings("");
    CHECK(!s.fetch && s.debugView == DebugView::Off && !s.log);
    CHECK(s.blur);
    CHECK(s.speedAuto);
    CHECK(s.fetchStep == 1.0);
    CHECK(!s.resize);
}

static void testNewKeys()
{
    CHECK(parseSettings("fetchStep=2").fetchStep == 2.0);
    CHECK(parseSettings("fetchStep=0.25").fetchStep == 0.25);
    CHECK(parseSettings("fetchStep=8").fetchStep == 8.0);
    CHECK(parseSettings(" fetchStep = 1.5 ").fetchStep == 1.5);
    for (const char* bad : {"fetchStep=0.2", "fetchStep=8.01", "fetchStep=0", "fetchStep=-1", "fetchStep=abc",
                            "fetchStep=", "fetchStep=1e0", "fetchStep=0x2", "fetchStep=nan", "fetchStep=inf",
                            "fetchStep=1.2.3", "fetchStep=2x", "fetchStep=."})
    {
        CHECK(parseSettings(bad).fetchStep == 1.0);
    }
    // a bad value does not undo an earlier good one
    CHECK(parseSettings("fetchStep=3,fetchStep=zzz").fetchStep == 3.0);

    Settings s = parseSettings("speed=2");
    CHECK(!s.speedAuto && s.speed == 2.0);
    s = parseSettings("speed=0.05");
    CHECK(!s.speedAuto && s.speed == 0.05);
    s = parseSettings("speed=20");
    CHECK(!s.speedAuto && s.speed == 20.0);
    s = parseSettings("speed=auto");
    CHECK(s.speedAuto);
    s = parseSettings("speed=2,speed=auto");
    CHECK(s.speedAuto);
    for (const char* bad : {"speed=0.04", "speed=20.5", "speed=0", "speed=-2", "speed=fast", "speed=", "speed=nan"})
    {
        s = parseSettings(bad);
        CHECK(s.speedAuto);
    }

    CHECK(parseSettings("resize=1").resize);
    CHECK(!parseSettings("resize=0").resize);
    CHECK(!parseSettings("resize=yes").resize);
    CHECK(!parseSettings("blur=0").blur);
    CHECK(parseSettings("blur=1").blur);
    CHECK(parseSettings("blur=maybe").blur);
    CHECK(!parseSettings("blur=0,blur=maybe").blur);

    // debugView still implies fetch; the other keys are independent
    s = parseSettings("debugView=triptych\nlog=1\nfetchStep=2\nresize=1\nspeed=3\nblur=0");
    CHECK(s.fetch && s.debugView == DebugView::Triptych && s.log && s.fetchStep == 2.0 && s.resize &&
          !s.speedAuto && s.speed == 3.0 && !s.blur);
}

static void testDescribe()
{
    CHECK(describe(parseSettings("")) == "fetch=0 debugView=off log=0 blur=1 speed=auto fetchStep=1 resize=0");
    CHECK(describe(parseSettings("fetch=1,fetchStep=2,speed=2.5,resize=1,blur=0,log=1")) ==
          "fetch=1 debugView=off log=1 blur=0 speed=2.5 fetchStep=2 resize=1");
}

static void testDistance()
{
    Settings s = parseSettings("fetch=1");
    CHECK(testFetchDistance(s, 1000) == 1000);
    CHECK(testFetchDistance(s, 1001) == 1001);
    s = parseSettings("fetchStep=2");
    CHECK(testFetchDistance(s, 1000) == 2000);
    s = parseSettings("fetchStep=2,speed=2");
    CHECK(testFetchDistance(s, 1001) == 4004);
    s = parseSettings("fetchStep=0.5,speed=3");
    CHECK(testFetchDistance(s, 1001) == 1502); // 1501.5 rounds away from zero
    s = parseSettings("fetchStep=8,speed=20");
    CHECK(testFetchDistance(s, 2147483647LL) == 160LL * 2147483647LL);
    s = parseSettings("fetchStep=0.25,speed=0.05"); // 0.0125 step: never rounds to the same frame
    CHECK(testFetchDistance(s, 1) == 1);
    CHECK(testFetchDistance(s, 1000) == 13); // llround(12.5) = 13
    CHECK(testFetchDistance(s, 0) == 0);
    CHECK(testFetchDistance(s, -5) == 0);
}

int main()
{
    testDefaults();
    testNewKeys();
    testDescribe();
    testDistance();
    std::printf("%d checks, %d failed\n", g_checks, g_fail);
    return g_fail == 0 ? 0 : 1;
}
