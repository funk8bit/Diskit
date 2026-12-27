#pragma once

#include "DiskitProduct.h"
#include "HierarchyRenderer.h"

#include <cstdint>
#include <functional>
#include <optional>
#include <span>
#include <string>
#include <vector>

namespace diskit::product
{
    struct TreemapRegion
    {
        uint32_t id{};
        size_t itemIndex{};
        renderer::Rect bounds{};
        uint32_t color{};
        bool container{};
        bool interactive{};
        int32_t hiddenDepth{};
    };

    struct LabelSize
    {
        double width{};
        double height{};
    };

    // Native lifetime/cache adapter only. Geometry, colors, label placement,
    // hits and selection outlines are Swift product-core output.
    class Treemap final
    {
    public:
        Treemap() = default;
        ~Treemap();
        Treemap(Treemap const&) = delete;
        Treemap& operator=(Treemap const&) = delete;

        void Clear();
        // Measure returns the native size of the exact text that will be painted
        // for an item, or nothing to leave that item unlabeled.
        void Build(
            std::span<renderer::Item const> items,
            double width,
            double height,
            std::function<std::optional<LabelSize>(renderer::Item const&, TreemapRegion const&)> const& measure);
        bool Valid() const noexcept { return m_workspace != nullptr; }
        std::span<TreemapRegion const> Regions() const noexcept { return m_regions; }
        std::span<DUProductWorkspaceLabel const> Labels() const noexcept { return m_labels; }
        std::optional<uint32_t> Hit(double x, double y) const;
        // Exact, containing or unrepresented outline for the shared selection.
        DUProductSelectionOutline Selection(uint32_t selected, std::span<uint32_t const> ancestry) const;

    private:
        void* m_layout{ nullptr };
        void* m_workspace{ nullptr };
        std::vector<TreemapRegion> m_regions;
        std::vector<DUProductWorkspaceLabel> m_labels;
        // Build scratch, refilled by each build.
        std::vector<std::string> m_names;
        std::vector<DUProductItem> m_input;
        std::vector<DUProductRegion> m_output;
        std::vector<DUProductLabelMeasurement> m_measurements;
        std::vector<bool> m_measured;
    };

    // Native lifetime adapter for the shared Sunburst (layout mode 0), as on
    // Linux. Geometry, the shared depth projection, colors and hits are Swift
    // product-core output; regions use the renderer's degrees and ARGB.
    class Sunburst final
    {
    public:
        Sunburst() = default;
        ~Sunburst();
        Sunburst(Sunburst const&) = delete;
        Sunburst& operator=(Sunburst const&) = delete;

        void Clear();
        void Build(std::span<renderer::Item const> items, double width, double height);
        std::span<renderer::Region const> Regions() const noexcept { return m_regions; }
        // Levels below each region that the projection does not draw.
        std::span<int32_t const> HiddenDepths() const noexcept { return m_hiddenDepths; }
        std::optional<DUProductCircle> Center() const noexcept { return m_center; }
        std::optional<uint32_t> Hit(double x, double y) const;

    private:
        void* m_layout{ nullptr };
        std::vector<renderer::Region> m_regions;
        std::vector<int32_t> m_hiddenDepths;
        std::optional<DUProductCircle> m_center;
        // Build scratch, refilled by each build (a draw may build twice).
        std::vector<std::string> m_names;
        std::vector<DUProductItem> m_input;
        std::vector<DUProductRegion> m_output;
    };
}
