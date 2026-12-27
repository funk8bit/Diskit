#include "HierarchyRenderer.h"

#include <cmath>

namespace diskit::renderer
{
    uint32_t Layout::ColorForEmphasis(
        uint32_t color,
        Emphasis emphasis) noexcept
    {
        if (emphasis == Emphasis::Normal) return color;
        // Darkened: halfway to black.
        auto blend = [](uint8_t channel) { return static_cast<uint8_t>(channel / 2); };
        uint8_t alpha = static_cast<uint8_t>(color >> 24);
        uint8_t red = blend(static_cast<uint8_t>(color >> 16));
        uint8_t green = blend(static_cast<uint8_t>(color >> 8));
        uint8_t blue = blend(static_cast<uint8_t>(color));
        return (static_cast<uint32_t>(alpha) << 24) |
            (static_cast<uint32_t>(red) << 16) |
            (static_cast<uint32_t>(green) << 8) |
            static_cast<uint32_t>(blue);
    }

    bool Layout::RequiresSplitFullCircle(float sweepDegrees) noexcept
    {
        return std::isfinite(sweepDegrees) && sweepDegrees >= 359.999f;
    }
}
