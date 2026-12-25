#include "SizeRule.h"

#include <algorithm>
#include <cmath>

namespace fmb
{
namespace
{
bool isLayerSize(Size s, const Layer& layer)
{
    const auto near = [](double a, double b) { return std::fabs(a - b) <= 2.0; }; // rounding of the host
    const bool full = near(s.width, layer.full.width) && near(s.height, layer.full.height);
    const bool reduced = near(s.width, layer.full.width * layer.scaleX) && near(s.height, layer.full.height * layer.scaleY);
    return full || reduced;
}
} // namespace

bool SizeRule::skip(std::int64_t instance, Size current, const Layer& layer)
{
    if (layer.full.width <= 0 || layer.full.height <= 0 || isLayerSize(current, layer))
    {
        return false;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    const auto it = streaks_.find({instance, current.width, current.height});
    if (it == streaks_.end() || it->second.matched || it->second.failures < kFailuresToSkip)
    {
        return false;
    }
    if (++it->second.skipped >= kRecheckEvery)
    {
        it->second.skipped = 0;
        return false;
    }
    const auto warning = warnings_.find(instance);
    if (warning != warnings_.end())
    {
        warning->second = true;
    }
    return true;
}

void SizeRule::failed(std::int64_t instance, Size current)
{
    std::lock_guard<std::mutex> lock(mutex_);
    const std::tuple<std::int64_t, int, int> key{instance, current.width, current.height};
    if (streaks_.size() < kMaxEntries || streaks_.count(key) != 0)
    {
        Streak& streak = streaks_[key];
        streak.failures = std::min(streak.failures + 1, kFailuresToSkip);
    }
    if (warnings_.size() < kMaxEntries || warnings_.count(instance) != 0)
    {
        warnings_[instance] = true;
    }
}

void SizeRule::matched(std::int64_t instance, Size current)
{
    std::lock_guard<std::mutex> lock(mutex_);
    const std::tuple<std::int64_t, int, int> key{instance, current.width, current.height};
    if (streaks_.size() < kMaxEntries || streaks_.count(key) != 0)
    {
        streaks_[key].matched = true;
    }
    const auto it = warnings_.find(instance);
    if (it != warnings_.end())
    {
        it->second = false;
    }
}

bool SizeRule::warns(std::int64_t instance)
{
    std::lock_guard<std::mutex> lock(mutex_);
    const auto it = warnings_.find(instance);
    return it != warnings_.end() && it->second;
}
} // namespace fmb
