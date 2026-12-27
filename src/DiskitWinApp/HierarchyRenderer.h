#pragma once

#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <vector>

namespace diskit::renderer
{
    enum class Mode { Sunburst, Treemap };
    enum class Emphasis { Normal, Darkened };

    struct Item
    {
        uint32_t id{};
        uint32_t parent{};
        uint32_t depth{};
        int32_t branch{};
        uint64_t bytes{};
        bool hasParent{};
        bool aggregate{};
        std::wstring name;
        std::wstring kind;
        uint32_t hiddenDepth{};
        uint32_t aggregateMembers{};
        bool incomplete{};
        // A type-grouped file's folder relative to the folder in view.
        std::optional<std::wstring> relativeParentPath;
    };

    struct Rect
    {
        float x{};
        float y{};
        float width{};
        float height{};
    };

    struct Region
    {
        uint32_t id{};
        uint32_t itemIndex{};
        Rect bounds{};
        float startDegrees{};
        float sweepDegrees{};
        float innerRadius{};
        float outerRadius{};
        uint32_t color{};
        bool arc{};
    };

    // Native paint helpers. Geometry, colors and hits are shared product-core
    // output (ProductTreemap.h); the former C++ layout engine is retired here.
    class Layout
    {
    public:
        static uint32_t ColorForEmphasis(
            uint32_t color,
            Emphasis emphasis) noexcept;
        static bool RequiresSplitFullCircle(float sweepDegrees) noexcept;
    };
}
