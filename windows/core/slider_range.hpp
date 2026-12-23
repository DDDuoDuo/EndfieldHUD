#pragma once

#include <algorithm>
#include <cmath>
#include <optional>

namespace endfield::core {
// HUDSlider.Range is also used by the meters on the source ring.
struct SliderRange {
    double minimum{}, maximum{1}, step{};
    std::optional<double> zero;
    static constexpr SliderRange percent() noexcept { return {0, 100, 1, std::nullopt}; }
    double clamp(double v) const noexcept {
        const double snapped = step > 0 ? std::round((v - minimum) / step) * step + minimum : v;
        return std::clamp(snapped, minimum, maximum);
    }
    double fraction(double v) const noexcept {
        return maximum > minimum ? (std::clamp(v, minimum, maximum) - minimum) / (maximum - minimum) : 0;
    }
    bool operator==(const SliderRange&) const = default;
};
}
