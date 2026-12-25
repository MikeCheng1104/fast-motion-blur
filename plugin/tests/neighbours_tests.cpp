// Host-free tests for the neighbour plan (how far the neighbours are and how strong the blur is).
#include "Neighbours.h"

#include <cmath>
#include <initializer_list>
#include <cstdio>
#include <limits>

using namespace fmb;

static int g_fail = 0, g_checks = 0;
#define CHECK(c)                                                                         \
    do {                                                                                 \
        ++g_checks;                                                                      \
        if (!(c)) { ++g_fail; std::printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #c); } \
    } while (0)

static bool near(double a, double b) { return std::fabs(a - b) < 1e-12; }

static void testPlan()
{
    NeighbourPlan p = planNeighbours(1.5, 1.0);
    CHECK(p.steps == 1 && near(p.effectiveAmount, 1.5));
    p = planNeighbours(1.5, 2.0);
    CHECK(p.steps == 2 && near(p.effectiveAmount, 1.5));
    p = planNeighbours(1.5, 1.5);
    CHECK(p.steps == 2 && near(p.effectiveAmount, 1.5 * 0.75));
    p = planNeighbours(1.5, 0.62);
    CHECK(p.steps == 1 && near(p.effectiveAmount, 1.5 * 0.62));
    p = planNeighbours(1.5, -2.0); // reverse: its magnitude
    CHECK(p.steps == 2 && near(p.effectiveAmount, 1.5));
    p = planNeighbours(1.5, -1.5);
    CHECK(p.steps == 2 && near(p.effectiveAmount, 1.5 * 0.75));
    const double nan = std::numeric_limits<double>::quiet_NaN();
    const double inf = std::numeric_limits<double>::infinity();
    for (double unknown : {0.0, -0.0, nan, inf, -inf})
    {
        p = planNeighbours(1.5, unknown);
        CHECK(p.steps == 1 && near(p.effectiveAmount, 1.5));
    }
    p = planNeighbours(1.5, 20.0);
    CHECK(p.steps == 8 && near(p.effectiveAmount, 1.5));
    p = planNeighbours(1.5, 8.0);
    CHECK(p.steps == 8 && near(p.effectiveAmount, 1.5));
    p = planNeighbours(1.5, 8.5);
    CHECK(p.steps == 8 && near(p.effectiveAmount, 1.5));
    p = planNeighbours(1.5, 1e300);
    CHECK(p.steps == 8 && near(p.effectiveAmount, 1.5));
}

static void testTolerance()
{
    // ceil(speed - 1e-3): a speed a hair above a whole number stays on that number.
    CHECK(planNeighbours(1.0, 2.0005).steps == 2);
    CHECK(near(planNeighbours(1.0, 2.0005).effectiveAmount, 1.0)   /* min(slider, ...) never goes above the slider */);
    CHECK(planNeighbours(1.0, 2.002).steps == 3);
    CHECK(planNeighbours(1.0, 1.001).steps == 1);
    CHECK(planNeighbours(1.0, 0.05).steps == 1);
}

static void testAmountRange()
{
    CHECK(near(planNeighbours(2.0, 1.0).effectiveAmount, 2.0));
    CHECK(near(planNeighbours(3.0, 1.0).effectiveAmount, 2.0)); // slider clamped to 2
    CHECK(near(planNeighbours(3.0, 1.5).effectiveAmount, 2.0 * 0.75));
    CHECK(near(planNeighbours(-1.0, 1.0).effectiveAmount, 0.0));
    CHECK(near(planNeighbours(std::numeric_limits<double>::quiet_NaN(), 1.0).effectiveAmount, 0.0));
    CHECK(near(planNeighbours(std::numeric_limits<double>::infinity(), 1.0).effectiveAmount, 2.0));
    // never above the slider, never above 2, for a sweep of speeds
    for (double a : {0.0, 0.005, 0.7, 1.5, 2.0})
    {
        for (double s = -30.0; s <= 30.0; s += 0.0371)
        {
            const NeighbourPlan p = planNeighbours(a, s);
            CHECK(p.steps >= 1 && p.steps <= 8);
            CHECK(p.effectiveAmount >= 0.0 && p.effectiveAmount <= a + 1e-12 && p.effectiveAmount <= 2.0);
        }
    }
}

int main()
{
    testPlan();
    testTolerance();
    testAmountRange();
    std::printf("neighbours_tests: %d checks, %d failed\n", g_checks, g_fail);
    return g_fail == 0 ? 0 : 1;
}
