#pragma once
#include "DiskitProduct.h"
#include "ProductLifecycle.h"
#include <algorithm>
#include <cstdint>
#include <optional>
#include <span>
#include <vector>

namespace diskit::product {
enum class Mode { sunburst, treemap };
struct Rect { double x, y, width, height; };
struct Region {
    std::uint32_t id;
    std::size_t itemIndex;
    Rect bounds;
    double startRadians, sweepRadians, innerRadius, outerRadius;
    bool radial, container, interactive;
    int hiddenDepth;
    double red, green, blue, alpha, typeRed, typeGreen, typeBlue, typeAlpha;
};
// Native lifetime/cache adapter only. Geometry, colors and hit decisions are Swift product-core output.
class HierarchyLayout final {
public:
    ~HierarchyLayout() { du_product_layout_destroy(handle_); }
    HierarchyLayout() = default;
    HierarchyLayout(const HierarchyLayout &) = delete;
    HierarchyLayout &operator=(const HierarchyLayout &) = delete;
    void invalidate() { valid_ = false; }
    void build(const std::vector<DiskitHierarchyItem> &items, Mode mode, double width, double height) {
        if (valid_ && mode == mode_ && width == width_ && height == height_) return;
        du_product_layout_destroy(handle_); handle_ = nullptr;
        regions_.clear();
        mode_ = mode; width_ = width; height_ = height; valid_ = true;
        // The input and output buffers are held from build to build; the output
        // grows only past its largest count, and the copy overwrites what it reads.
        input_.clear();
        input_.reserve(items.size());
        for (const auto &item : items) {
            const int kind = (item.kind == "directory" || item.kind == "fileTypeGroup") ? 1 : item.kind == "package" ? 2
                : item.kind == "link" ? 3 : item.kind == "other" ? 4 : 0;
            input_.push_back({item.id, item.parent, item.depth, item.branch, kind,
                item.hiddenDepth, item.aggregate ? static_cast<int>(std::clamp<std::size_t>(item.aggregateMembers, 1, 100000)) : 0, item.bytes, item.name.c_str()});
        }
        handle_ = du_product_layout_create(input_.data(), input_.size(), mode == Mode::treemap ? 1 : 0, width, height);
        const auto available = du_product_layout_count(handle_);
        if (output_.size() < available) output_.resize(available);
        const auto count = du_product_layout_copy(handle_, output_.data(), available);
        regions_.reserve(count);
        for (std::size_t i = 0; i < count; ++i) {
            const auto &r = output_[i];
            regions_.push_back({r.id, r.item_index, {r.x, r.y, r.width, r.height},
                r.start, r.sweep, r.inner, r.outer, r.radial != 0, r.container != 0,
                r.interactive != 0, r.hidden_depth, r.red, r.green, r.blue, r.alpha,
                r.type_red, r.type_green, r.type_blue, r.type_alpha});
        }
    }
    // After invalidation, rebuilds at the last size so a caller between an
    // update and the next frame never reads the previous items' regions.
    void refresh(const std::vector<DiskitHierarchyItem> &items, Mode mode) {
        if (valid_) return;
        if (width_ > 0 && height_ > 0) build(items, mode, width_, height_);
        else regions_.clear();
    }
    const void *handle() const { return handle_; }
    std::span<const Region> regions() const { return regions_; }
    std::optional<std::uint32_t> hitTest(double x, double y) const {
        // Invalidated regions belong to previous items or mode; answer nothing until rebuilt.
        if (!valid_) return std::nullopt;
        const auto id = du_product_layout_hit(handle_, x, y);
        return id == 0 ? std::nullopt : std::optional(id);
    }
private:
    void *handle_ = nullptr;
    std::vector<Region> regions_;
    std::vector<DUProductItem> input_; // Names point into the built items; read only while building.
    std::vector<DUProductRegion> output_;
    bool valid_ = false;
    Mode mode_ = Mode::sunburst;
    double width_ = 0, height_ = 0;
};
}
