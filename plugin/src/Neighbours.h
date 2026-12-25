// Fast Motion Blur: how far away the neighbour frames are and how strong the blur is.
// No SDK types here, so it compiles and tests without a host.
#ifndef FMB_NEIGHBOURS_H
#define FMB_NEIGHBOURS_H

namespace fmb
{
struct NeighbourPlan
{
    int steps;              // how many source frames away the neighbours are (1...8)
    double effectiveAmount; // blur amount handed to the engine, 0...2, never above the slider
};

// speed: shown source frames per sequence frame. Negative = reverse: its magnitude is used.
// 0, NaN or infinite = unknown: 1.
// steps = clamp(ceil(speed - 1e-3), 1, 8).
// effectiveAmount = min(slider, slider * min(speed, 8) / steps), with the slider first clamped to 0...2
// (NaN counts as 0).
NeighbourPlan planNeighbours(double sliderAmount, double speed);
} // namespace fmb

#endif
