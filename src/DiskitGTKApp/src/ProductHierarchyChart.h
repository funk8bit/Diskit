#ifndef DISKIT_PRODUCT_HIERARCHY_CHART_H
#define DISKIT_PRODUCT_HIERARCHY_CHART_H

#include "ProductLayout.h"
#include "ProductLifecycle.h"

#include <cairo.h>
#include <pango/pangocairo.h>
#include <algorithm>
#include <array>
#include <cstdint>
#include <string>
#include <map>
#include <unordered_map>
#include <vector>
#include <functional>

class DiskitHierarchyChart final {
public:
    enum class Mode { sunburst, treemap };
    enum class ColorMode { hierarchy, fileType };

    // Held sorted IDs: a snapshot refills them in place, and the lists they
    // replace, held for the comparison, are refilled by the next. The
    // coverage lists come in node order (the bridge's contract); only the
    // items' IDs, in the collection's order, are sorted here.
    void setGathered(const DiskitGatheredState &state) {
        previousGathered_.swap(gathered_); previousCovered_.swap(covered_); previousOperated_.swap(operated_);
        gathered_.clear();
        for (const auto &item : state.items) gathered_.push_back(item.id);
        covered_ = state.covered; operated_ = state.operated;
        std::sort(gathered_.begin(), gathered_.end());
        if (gathered_ != previousGathered_ || covered_ != previousCovered_ || operated_ != previousOperated_) changed_ = true;
    }
    // Whether an input set since the last frame changed what the chart
    // paints; taking it clears it, as each frame does.
    bool takeChanged() { return std::exchange(changed_, false); }
    // Whether the last frame painted this workspace selection, ancestry and
    // these type regions, which drawChart sets as it paints; only the
    // Treemap paints them.
    [[nodiscard]] bool paintedWorkspace(std::optional<std::uint32_t> selected, const std::vector<std::uint32_t> &ancestry,
        const std::map<std::uint32_t, std::string> &regions) const {
        return mode_ != Mode::treemap || (selected == workspaceSelected_ && ancestry == ancestry_ && regions == typeRegions_);
    }
    // The theme accent of the gathered items' band.
    void setAccent(double red, double green, double blue) { accentRed_ = red; accentGreen_ = green; accentBlue_ = blue; }
    ~DiskitHierarchyChart();
    DiskitHierarchyChart() = default;
    DiskitHierarchyChart(const DiskitHierarchyChart &) = delete;
    DiskitHierarchyChart &operator=(const DiskitHierarchyChart &) = delete;
    void enableResizePreview(std::function<void()> repaint);
    bool resizePending() const { return resizePending_; }
    // Hits answer nothing until the next frame, which the reset asks for.
    void resetProjection() { clearResizeFrame(); typeRegions_.clear(); invalidateWorkspace(); layout_.invalidate(); hovered_.reset(); centerHitEnabled_ = false; changed_ = true; }
    void setFont(const PangoFontDescription *font);
    void setWorkspaceSelection(std::optional<std::uint32_t> selected,
        const std::vector<std::uint32_t> &ancestry = {}) {
        if (selected && selected != workspaceSelected_) followSelection(*selected);
        workspaceSelected_ = selected; ancestry_ = ancestry;
    }
    [[nodiscard]] std::optional<std::uint32_t> hitNode(double x, double y) const;
    [[nodiscard]] DUProductSelectionOutline selectionOutline() const;
    [[nodiscard]] std::string selectionDisclosure() const;
    void setItems(std::vector<DiskitHierarchyItem> items);
    void setMode(Mode mode)
    {
        if (mode_ != mode) { clearResizeFrame(); invalidateWorkspace(); layout_.invalidate(); }
        mode_ = mode;
        centerHitEnabled_ = false;
    }
    // The size the chart needs to show its own label whole, in `context`'s
    // font: the Sunburst's centre with the widest size text the size format
    // gives, at the side the shared layout gives that centre; one Treemap
    // tile's size label. The need does not follow the folder in view.
    [[nodiscard]] std::pair<int, int> minimumSize(PangoContext *context) const;
    void setColorMode(ColorMode mode) { colorMode_ = mode; }
    void setCapacity(DiskitCapacity capacity) { if (capacity_ != capacity) { capacity_ = capacity; changed_ = true; } }
    void setSelected(std::uint32_t id) { if (selected_ != id) changed_ = true; selected_ = id; followSelection(id); }
    // Copies only regions that changed since the last frame.
    void setTypeRegions(const std::map<std::uint32_t, std::string> &regions) { if (typeRegions_ != regions) typeRegions_ = regions; }
    // The branch of the type group the Results File Types view selected: the
    // Sunburst darkens that group and its files (D12).
    void setTypeBranch(std::optional<int> branch) { if (typeBranch_ != branch) changed_ = true; typeBranch_ = branch; }
    [[nodiscard]] std::string typeMatch(std::uint32_t id) const {
        const auto found = typeRegions_.find(id);
        return mode_ == Mode::treemap && found != typeRegions_.end() ? found->second : "";
    }
    void setHovered(std::optional<std::uint32_t> id) { hovered_ = id; }
    [[nodiscard]] std::optional<std::uint32_t> hovered() const { return hovered_; }
    void setFocused(bool focused) { focused_ = focused; }
    void setForeground(double red, double green, double blue, double alpha);
    void render(cairo_t *context, double width, double height, PangoContext *textContext = nullptr);

    [[nodiscard]] bool hitsSunburstCenter(double x, double y) const;
    [[nodiscard]] std::uint32_t moveCurrent(int delta, bool fromEdge = false);
    [[nodiscard]] std::uint32_t current() const;
    [[nodiscard]] const DiskitHierarchyItem *item(std::uint32_t id) const;
    // The first place of the ID in the items, or the size_t maximum.
    [[nodiscard]] std::size_t indexFor(std::uint32_t id) const;

private:
    void renderContent(cairo_t *context, double width, double height, PangoContext *textContext);
    void clearResizeFrame();
    void releaseResizeFrame();
    // Held at the last frame's pixel size and scale; valid while it shows the
    // current projection.
    cairo_surface_t *resizeFrame_ = nullptr;
    bool frameValid_ = false;
    double frameWidth_ = 0, frameHeight_ = 0, requestedWidth_ = 0, requestedHeight_ = 0;
    unsigned resizeSource_ = 0;
    bool resizePending_ = false;
    std::function<void()> repaint_;
    void invalidateWorkspace();
    void buildWorkspace(cairo_t *context, double width, double height, PangoContext *textContext);
    void paintWorkspace(cairo_t *context, PangoContext *textContext);
    void drawText(std::size_t slot, cairo_t *context, const char *text, double size, bool bold,
        double x, double y, double width, PangoAlignment alignment);
    void *workspace_ = nullptr;
    std::vector<DUProductWorkspaceLabel> labels_;
    // Each label's layout, shaped on its first paint and kept until the
    // workspace is rebuilt.
    std::vector<PangoLayout *> labelLayouts_;
    // The centre's and the legend's text, one held layout per place it is drawn.
    struct TextSlot { PangoLayout *layout = nullptr; double size = 0; bool bold = false; };
    std::array<TextSlot, 9> textSlots_{};
    // The widest size text at each pixel size the centre draws, measured once.
    mutable std::map<double, int> widestSizeText_;
    mutable int sideNeed_ = -1, side_ = 0; // The Sunburst side for the last need.
    int widestSizeText(PangoContext *context, double size) const;
    // paintWorkspace's shaded and gathered blocks, refilled per frame.
    std::vector<diskit::product::Rect> shadeRects_, gatheredRects_;
    std::map<std::uint32_t, std::string> typeRegions_;
    std::unordered_map<std::uint32_t, std::string> labelText_;
    std::optional<std::uint32_t> workspaceSelected_;
    std::vector<std::uint32_t> ancestry_;
    std::string font_ = "Sans 11";
    unsigned textContextSerial_ = 0;
    double workspaceWidth_ = 0, workspaceHeight_ = 0;
    std::vector<std::uint32_t> gathered_;
    std::vector<std::uint32_t> covered_;
    std::vector<std::uint32_t> operated_;
    std::vector<std::uint32_t> previousGathered_, previousCovered_, previousOperated_;
    bool changed_ = false;
    [[nodiscard]] static bool has(const std::vector<std::uint32_t> &ids, std::uint32_t id) { return std::binary_search(ids.begin(), ids.end(), id); }
    // Directly gathered items no run has changed take the accent band.
    [[nodiscard]] bool outlined(std::uint32_t id) const { return has(gathered_, id) && !has(operated_, id); }
    // Everything drawn under a gathered folder, a Smaller Objects group in one
    // included (the shared coverage), takes the gathered shade.
    [[nodiscard]] bool shaded(std::uint32_t id) const {
        return has(covered_, id) && !has(gathered_, id) && !has(operated_, id);
    }
    double accentRed_ = 1.0, accentGreen_ = 1.0, accentBlue_ = 1.0;
    void followSelection(std::uint32_t id);

    std::vector<DiskitHierarchyItem> items_;
    // Each item's ID with its place, sorted: refilled in place whenever setItems
    // changes the items, so indexFor is a binary search.
    std::vector<std::pair<std::uint32_t, std::size_t>> itemIndex_;
    diskit::product::HierarchyLayout layout_;
    Mode mode_ = Mode::sunburst;
    ColorMode colorMode_ = ColorMode::hierarchy;
    std::uint32_t selected_ = 0;
    std::optional<std::uint32_t> hovered_;
    DiskitCapacity capacity_;
    std::size_t currentIndex_ = 0;
    bool focused_ = false;
    double foregroundRed_ = 1.0;
    double foregroundGreen_ = 1.0;
    double foregroundBlue_ = 1.0;
    double foregroundAlpha_ = 1.0;
    double centerHitX_ = 0.0;
    double centerHitY_ = 0.0;
    double centerHitRadius_ = 0.0;
    bool centerHitEnabled_ = false;
    std::optional<int> typeBranch_;
};

#endif
