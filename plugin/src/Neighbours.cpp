#include "Neighbours.h"

#include <algorithm>
#include <cmath>

namespace fmb
{
NeighbourPlan planNeighbours(double sliderAmount, double speed)
{
    double slider = std::isnan(sliderAmount) ? 0.0 : std::min(std::max(sliderAmount, 0.0), 2.0);
    double s = std::fabs(speed);
    if (!std::isfinite(s) || s == 0.0)
    {
        s = 1.0;
    }
    // s is finite and positive: the ceil of anything up to 8 + 1e-3 is small, larger values clamp to 8.
    const double wanted = std::ceil(std::min(s, 1e6) - 1e-3);
    const int steps = static_cast<int>(std::min(std::max(wanted, 1.0), 8.0));
    double amount = std::min(slider, slider * std::min(s, 8.0) / steps);
    amount = std::min(std::max(amount, 0.0), 2.0);
    return NeighbourPlan{steps, amount};
}
} // namespace fmb
