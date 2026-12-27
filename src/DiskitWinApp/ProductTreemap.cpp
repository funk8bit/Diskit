#include "pch.h"
#include "ProductTreemap.h"

#include <algorithm>
#include <cmath>
#include <numbers>
#include <string>

namespace diskit::product
{
    namespace
    {
        int32_t KindCode(std::wstring const& kind)
        {
            if (kind == L"directory" || kind == L"fileTypeGroup") return 1;
            if (kind == L"package") return 2;
            if (kind == L"link") return 3;
            if (kind == L"other") return 4;
            return 0;
        }

        uint8_t Channel(double value)
        {
            if (!std::isfinite(value)) return 0;
            return static_cast<uint8_t>(std::lround(std::clamp(value, 0.0, 1.0) * 255.0));
        }

        // Into a held string, whose capacity the next build reuses.
        void Utf8(std::wstring const& value, std::string& result)
        {
            result.clear();
            if (value.empty()) return;
            int count = WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
                nullptr, 0, nullptr, nullptr);
            result.resize(static_cast<size_t>(count));
            WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
                result.data(), count, nullptr, nullptr);
        }

        uint32_t Argb(DUProductRegion const& region)
        {
            return (static_cast<uint32_t>(Channel(region.alpha)) << 24) |
                (static_cast<uint32_t>(Channel(region.red)) << 16) |
                (static_cast<uint32_t>(Channel(region.green)) << 8) |
                static_cast<uint32_t>(Channel(region.blue));
        }

        // Shared layout input; names must outlive the items. Both are held
        // by the caller and refilled, keeping their capacity.
        void ProductItems(
            std::span<renderer::Item const> items, std::vector<std::string>& names, std::vector<DUProductItem>& input)
        {
            if (names.size() < items.size()) names.resize(items.size());
            for (size_t index = 0; index < items.size(); ++index) Utf8(items[index].name, names[index]);
            input.clear();
            input.reserve(items.size());
            for (size_t index = 0; index < items.size(); ++index)
            {
                auto const& item = items[index];
                input.push_back({
                    item.id,
                    item.hasParent ? item.parent : item.id,
                    static_cast<int32_t>(item.depth),
                    item.branch,
                    KindCode(item.kind),
                    static_cast<int32_t>(item.hiddenDepth),
                    item.aggregate
                        ? static_cast<int32_t>(std::clamp<uint32_t>(item.aggregateMembers, 1, 100000))
                        : 0,
                    item.bytes,
                    names[index].c_str()
                });
            }
        }

        // The layout's regions into held storage, which only grows: the copy
        // overwrites what it returns, so only new capacity is zeroed.
        std::span<DUProductRegion const> CopyRegions(void const* layout, std::vector<DUProductRegion>& output)
        {
            size_t count = du_product_layout_count(layout);
            if (output.size() < count) output.resize(count);
            return { output.data(), du_product_layout_copy(layout, output.data(), count) };
        }
    }

    Treemap::~Treemap()
    {
        Clear();
    }

    void Treemap::Clear()
    {
        du_product_treemap_workspace_destroy(std::exchange(m_workspace, nullptr));
        du_product_layout_destroy(std::exchange(m_layout, nullptr));
        m_regions.clear();
        m_labels.clear();
    }

    void Treemap::Build(
        std::span<renderer::Item const> items,
        double width,
        double height,
        std::function<std::optional<LabelSize>(renderer::Item const&, TreemapRegion const&)> const& measure)
    {
        Clear();
        if (items.empty() || !(width > 0) || !(height > 0)) return;
        ProductItems(items, m_names, m_input);
        m_layout = du_product_layout_create(m_input.data(), m_input.size(), 1, width, height);
        if (!m_layout) return;
        auto output = CopyRegions(m_layout, m_output);
        m_regions.reserve(output.size());
        for (auto const& region : output)
        {
            uint32_t color = Argb(region);
            m_regions.push_back({
                region.id,
                region.item_index,
                {
                    static_cast<float>(region.x),
                    static_cast<float>(region.y),
                    static_cast<float>(region.width),
                    static_cast<float>(region.height)
                },
                color,
                region.container != 0,
                region.interactive != 0,
                region.hidden_depth
            });
        }

        // The root has no region of its own; its label spans the full viewport.
        auto& measurements = m_measurements;
        measurements.clear();
        // Each item once: the shared layout gives every region of an id that
        // id's item index (ProductLayoutBridge.swift), so the index marks it.
        m_measured.assign(items.size(), false);
        TreemapRegion rootRegion{ items[0].id, 0, { 0, 0, static_cast<float>(width), static_cast<float>(height) } };
        if (auto size = measure(items[0], rootRegion))
        {
            measurements.push_back({ items[0].id, size->width, size->height });
        }
        for (auto const& region : m_regions)
        {
            if (region.itemIndex == 0 || region.itemIndex >= items.size()) continue;
            if (m_measured[region.itemIndex]) continue;
            m_measured[region.itemIndex] = true;
            if (auto size = measure(items[region.itemIndex], region))
            {
                measurements.push_back({ region.id, size->width, size->height });
            }
        }
        m_workspace = du_product_treemap_workspace_create(
            m_layout, measurements.empty() ? nullptr : measurements.data(), measurements.size());
        if (!m_workspace) return;
        m_labels.resize(du_product_treemap_workspace_label_count(m_workspace));
        m_labels.resize(du_product_treemap_workspace_labels(m_workspace, m_labels.data(), m_labels.size()));
    }

    std::optional<uint32_t> Treemap::Hit(double x, double y) const
    {
        uint32_t id = 0;
        if (m_workspace && du_product_treemap_workspace_hit(m_workspace, x, y, &id)) return id;
        return std::nullopt;
    }

    DUProductSelectionOutline Treemap::Selection(uint32_t selected, std::span<uint32_t const> ancestry) const
    {
        DUProductSelectionOutline outline{};
        if (m_workspace)
        {
            du_product_treemap_workspace_selection(
                m_workspace, selected, ancestry.empty() ? nullptr : ancestry.data(), ancestry.size(), &outline);
        }
        return outline;
    }

    Sunburst::~Sunburst()
    {
        Clear();
    }

    void Sunburst::Clear()
    {
        du_product_layout_destroy(std::exchange(m_layout, nullptr));
        m_regions.clear();
        m_hiddenDepths.clear();
        m_center.reset();
    }

    void Sunburst::Build(std::span<renderer::Item const> items, double width, double height)
    {
        Clear();
        if (items.empty() || !(width > 0) || !(height > 0)) return;
        ProductItems(items, m_names, m_input);
        m_layout = du_product_layout_create(m_input.data(), m_input.size(), 0, width, height);
        if (!m_layout) return;
        auto output = CopyRegions(m_layout, m_output);
        m_regions.reserve(output.size());
        m_hiddenDepths.reserve(output.size());
        auto degrees = [](double radians) { return static_cast<float>(radians * 180.0 / std::numbers::pi); };
        for (auto const& region : output)
        {
            m_regions.push_back({
                region.id,
                static_cast<uint32_t>(region.item_index),
                {
                    static_cast<float>(region.x),
                    static_cast<float>(region.y),
                    static_cast<float>(region.width),
                    static_cast<float>(region.height)
                },
                degrees(region.start),
                degrees(region.sweep),
                static_cast<float>(region.inner),
                static_cast<float>(region.outer),
                Argb(region),
                region.radial != 0
            });
            m_hiddenDepths.push_back(std::max(0, region.hidden_depth));
        }
        DUProductCircle center{};
        if (du_product_layout_sunburst_center(m_layout, &center)) m_center = center;
    }

    std::optional<uint32_t> Sunburst::Hit(double x, double y) const
    {
        // The shared hit reports no region as 0; the centre is its own control.
        uint32_t id = m_layout ? du_product_layout_hit(m_layout, x, y) : 0;
        if (id == 0) return std::nullopt;
        return id;
    }
}
