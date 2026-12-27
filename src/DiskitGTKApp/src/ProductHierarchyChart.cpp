#include "ProductHierarchyChart.h"
#include "ProductStrings.h"

#include <glib.h>
#include <pango/pangocairo.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <limits>
#include <string>
#include <utility>

namespace {

constexpr double pi = 3.14159265358979323846;
// The capacity ring's legend row below a volume's Sunburst, at a 10 pt font.
constexpr double capacityLegendHeight = 42.0;

// The Sunburst's own text sizes (its centre and legend) are its look at a
// 10 pt font; they grow and shrink with the widget's font. With
// no text context the chart keeps that look.
double textScale(PangoContext *context)
{
    const auto *font = context ? pango_context_get_font_description(context) : nullptr;
    double size = font ? pango_font_description_get_size(font) / double(PANGO_SCALE) : 0;
    if (size <= 0) return 1;
    if (pango_font_description_get_size_is_absolute(font)) { // In pixels, as GTK gives a widget's font.
        const double dpi = pango_cairo_context_get_resolution(context);
        size = size * 72 / (dpi > 0 ? dpi : 96);
    }
    // GTK holds the pixel size in 1/1024 px, so 10 pt reads 9.9998 pt;
    // hundredths of a point give the chosen size back.
    return std::round(size * 100) / 1000;
}

void setItemColor(cairo_t *context, const diskit::product::Region &region,
    DiskitHierarchyChart::ColorMode mode, bool emphasized, bool darkened)
{
    const bool types = mode == DiskitHierarchyChart::ColorMode::fileType;
    const auto channel = [=](double value) {
        if (emphasized) value += 0.12;
        if (darkened) value *= 0.5;
        return std::clamp(value, 0.0, 1.0);
    };
    cairo_set_source_rgba(context, channel(types ? region.typeRed : region.red),
        channel(types ? region.typeGreen : region.green), channel(types ? region.typeBlue : region.blue),
        types ? region.typeAlpha : region.alpha);
}

void addRegionPath(cairo_t *context, const diskit::product::Region &region)
{
    if (region.radial) {
        const double centerX = region.bounds.x + region.bounds.width * 0.5;
        const double centerY = region.bounds.y + region.bounds.height * 0.5;
        cairo_new_path(context);
        cairo_arc(
            context,
            centerX,
            centerY,
            region.outerRadius,
            region.startRadians,
            region.startRadians + region.sweepRadians
        );
        cairo_arc_negative(
            context,
            centerX,
            centerY,
            region.innerRadius,
            region.startRadians + region.sweepRadians,
            region.startRadians
        );
        cairo_close_path(context);
    } else {
        cairo_rectangle(
            context,
            region.bounds.x,
            region.bounds.y,
            region.bounds.width,
            region.bounds.height
        );
    }
}

// Strokes the current path as the gathered band: the black edges keep the
// accent visible on chart colours of the accent's own hue.
void strokeGatheredBand(cairo_t *context, double red, double green, double blue)
{
    cairo_set_source_rgb(context, 0, 0, 0);
    cairo_set_line_width(context, 4.5);
    cairo_stroke_preserve(context);
    cairo_set_source_rgb(context, red, green, blue);
    cairo_set_line_width(context, 2.5);
    cairo_stroke(context);
}

// Shades the current path, everything drawn under a gathered folder:
// the accent at 40%, then a hatch of thin diagonal accent lines,
// top-left to bottom-right, each edged in white,
// 7 px apart on one grid across the chart, so the shade reads
// where every file shares one colour, as on Windows.
// Consumes the path.
void shadeGathered(cairo_t *context, double red, double green, double blue)
{
    constexpr double spacing = 7;
    cairo_save(context);
    cairo_set_source_rgba(context, red, green, blue, 0.4);
    cairo_fill_preserve(context);
    cairo_clip(context);
    double left = 0, top = 0, right = 0, bottom = 0;
    cairo_clip_extents(context, &left, &top, &right, &bottom);
    // Each line keeps x - y at a multiple of the spacing.
    const auto lines = [&](double shift) {
        for (double offset = std::floor((left - bottom) / spacing) * spacing; offset <= right - top; offset += spacing) {
            cairo_move_to(context, offset + shift + top, top);
            cairo_line_to(context, offset + shift + bottom, bottom);
        }
    };
    lines(0);
    cairo_set_source_rgb(context, red, green, blue);
    cairo_set_line_width(context, 1.5);
    cairo_stroke(context);
    lines(2);
    cairo_set_source_rgb(context, 1, 1, 1);
    cairo_set_line_width(context, 1);
    cairo_stroke(context);
    cairo_restore(context);
}

} // namespace

// The slot's layout follows this frame's cairo context; its font, text and
// width change only when they differ from the slot's last draw, so unchanged
// text is not shaped again.
void DiskitHierarchyChart::drawText(
    std::size_t slot,
    cairo_t *context,
    const char *text,
    double size,
    bool bold,
    double x,
    double y,
    double width,
    PangoAlignment alignment
)
{
    auto &held = textSlots_[slot];
    if (held.layout) pango_cairo_update_layout(context, held.layout);
    else {
        held.layout = pango_cairo_create_layout(context);
        pango_layout_set_ellipsize(held.layout, PANGO_ELLIPSIZE_MIDDLE);
    }
    PangoLayout *layout = held.layout;
    if (held.size != size || held.bold != bold || !pango_layout_get_font_description(layout)) {
        PangoFontDescription *font = pango_font_description_new();
        pango_font_description_set_family(font, "sans-serif");
        pango_font_description_set_absolute_size(font, size * PANGO_SCALE);
        pango_font_description_set_weight(
            font,
            bold ? PANGO_WEIGHT_SEMIBOLD : PANGO_WEIGHT_NORMAL
        );
        pango_layout_set_font_description(layout, font);
        pango_font_description_free(font);
        held.size = size; held.bold = bold;
    }
    if (g_strcmp0(pango_layout_get_text(layout), text) != 0) pango_layout_set_text(layout, text, -1);
    pango_layout_set_width(layout, static_cast<int>(width * PANGO_SCALE));
    // Pango swaps left and right for a paragraph whose own direction is not
    // its context's, left to right here; the alignment asked for is on
    // screen, so a right-to-left legend label stays beside its swatch.
    if (alignment != PANGO_ALIGN_CENTER
        && pango_layout_line_get_resolved_direction(pango_layout_get_line_readonly(layout, 0)) == PANGO_DIRECTION_RTL)
        alignment = alignment == PANGO_ALIGN_LEFT ? PANGO_ALIGN_RIGHT : PANGO_ALIGN_LEFT;
    pango_layout_set_alignment(layout, alignment);
    cairo_move_to(context, x, y);
    pango_cairo_show_layout(context, layout);
}

DiskitHierarchyChart::~DiskitHierarchyChart() {
    if (resizeSource_) g_source_remove(resizeSource_);
    releaseResizeFrame();
    invalidateWorkspace();
    for (auto &slot : textSlots_) if (slot.layout) g_object_unref(slot.layout);
}
void DiskitHierarchyChart::enableResizePreview(std::function<void()> repaint) {
    if (resizeSource_) g_source_remove(resizeSource_);
    resizeSource_ = 0; resizePending_ = false;
    requestedWidth_ = 0; requestedHeight_ = 0;
    releaseResizeFrame(); repaint_ = std::move(repaint);
}
// The frame no longer shows the projection; its surface stays for the next.
void DiskitHierarchyChart::clearResizeFrame() { frameValid_ = false; }
void DiskitHierarchyChart::releaseResizeFrame() {
    if (resizeFrame_) cairo_surface_destroy(resizeFrame_);
    resizeFrame_ = nullptr; frameValid_ = false;
}
void DiskitHierarchyChart::setForeground(
    double red,
    double green,
    double blue,
    double alpha
)
{
    foregroundRed_ = red;
    foregroundGreen_ = green;
    foregroundBlue_ = blue;
    foregroundAlpha_ = alpha;
}

void DiskitHierarchyChart::setItems(std::vector<DiskitHierarchyItem> items)
{
    if (items_ == items) return;
    changed_ = true;
    clearResizeFrame();
    invalidateWorkspace();
    centerHitEnabled_ = false;
    const std::uint32_t previousCurrent = current();
    items_ = std::move(items);
    itemIndex_.clear();
    for (std::size_t index = 0; index < items_.size(); ++index) itemIndex_.emplace_back(items_[index].id, index);
    std::sort(itemIndex_.begin(), itemIndex_.end());
    layout_.invalidate();
    const std::size_t retained = indexFor(previousCurrent);
    currentIndex_ = retained != std::numeric_limits<std::size_t>::max()
        ? retained : (items_.size() > 1 ? 1 : 0);
}

std::size_t DiskitHierarchyChart::indexFor(std::uint32_t id) const
{
    // Sorted by ID, then place: the first entry for the ID is its first place.
    const auto found = std::lower_bound(itemIndex_.begin(), itemIndex_.end(), std::pair<std::uint32_t, std::size_t>{id, 0});
    return found == itemIndex_.end() || found->first != id
        ? std::numeric_limits<std::size_t>::max() : found->second;
}

const DiskitHierarchyItem *DiskitHierarchyChart::item(std::uint32_t id) const
{
    const std::size_t index = indexFor(id);
    return index == std::numeric_limits<std::size_t>::max()
        ? nullptr : &items_[index];
}

void DiskitHierarchyChart::render(cairo_t *context, double width, double height, PangoContext *textContext)
{
    changed_ = false; // The frame shows every input set so far.
    if (!repaint_) { renderContent(context, width, height, textContext); return; }
    if (width != requestedWidth_ || height != requestedHeight_) {
        if (requestedWidth_ > 0 && requestedHeight_ > 0) {
            resizePending_ = true;
            if (resizeSource_) g_source_remove(resizeSource_);
            resizeSource_ = g_timeout_add(180, +[](gpointer data) -> gboolean {
                auto *self = static_cast<DiskitHierarchyChart *>(data);
                self->resizeSource_ = 0;
                self->resizePending_ = false;
                self->repaint_();
                return G_SOURCE_REMOVE;
            }, this);
        }
        requestedWidth_ = width; requestedHeight_ = height;
    }
    if (resizePending_) {
        if (resizeFrame_ && frameValid_ && width > 0 && height > 0) {
            cairo_save(context);
            const double scale = std::min(width / frameWidth_, height / frameHeight_);
            cairo_translate(context, (width - frameWidth_ * scale) / 2, (height - frameHeight_ * scale) / 2);
            cairo_scale(context, scale, scale);
            cairo_set_source_surface(context, resizeFrame_, 0, 0);
            cairo_pattern_set_filter(cairo_get_source(context), CAIRO_FILTER_FAST);
            cairo_paint(context);
            cairo_restore(context);
        }
        return;
    }
    double sx = 1, sy = 1;
    cairo_surface_get_device_scale(cairo_get_target(context), &sx, &sy);
    const double pw = std::ceil(width * sx), ph = std::ceil(height * sy);
    if (pw <= 0 || ph <= 0 || pw * ph > 16 * 1024 * 1024) {
        releaseResizeFrame(); renderContent(context, width, height, textContext); return;
    }
    // The held frame is reused at the same pixel size and scale, cleared
    // first, since the content does not cover every pixel; another size or
    // scale replaces it, as KDE's does.
    double fx = 0, fy = 0;
    if (resizeFrame_) cairo_surface_get_device_scale(resizeFrame_, &fx, &fy);
    if (!resizeFrame_ || cairo_image_surface_get_width(resizeFrame_) != static_cast<int>(pw)
        || cairo_image_surface_get_height(resizeFrame_) != static_cast<int>(ph) || fx != sx || fy != sy) {
        releaseResizeFrame();
        auto *frame = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, static_cast<int>(pw), static_cast<int>(ph));
        if (cairo_surface_status(frame) != CAIRO_STATUS_SUCCESS) {
            cairo_surface_destroy(frame);
            renderContent(context, width, height, textContext); return;
        }
        cairo_surface_set_device_scale(frame, sx, sy);
        resizeFrame_ = frame;
    }
    auto *paint = cairo_create(resizeFrame_);
    cairo_set_operator(paint, CAIRO_OPERATOR_CLEAR);
    cairo_paint(paint);
    cairo_set_operator(paint, CAIRO_OPERATOR_OVER);
    renderContent(paint, width, height, textContext);
    cairo_destroy(paint);
    frameValid_ = true;
    frameWidth_ = width; frameHeight_ = height;
    cairo_save(context);
    cairo_set_source_surface(context, resizeFrame_, 0, 0); cairo_paint(context);
    cairo_restore(context);
}
void DiskitHierarchyChart::renderContent(cairo_t *context, double width, double height, PangoContext *textContext)
{
    centerHitEnabled_ = false;
    const bool showsCapacity = mode_ == Mode::sunburst && capacity_.capacityBytes > 0;
    const double scale = textScale(textContext);
    const double contentHeight = showsCapacity ? std::max(1.0, height - capacityLegendHeight * scale) : height;
    layout_.build(
        items_,
        mode_ == Mode::sunburst
            ? diskit::product::Mode::sunburst
            : diskit::product::Mode::treemap,
        width,
        contentHeight
    );
    if (mode_ == Mode::treemap) buildWorkspace(context, width, contentHeight, textContext);
    for (const auto &region : layout_.regions()) {
        if (region.itemIndex >= items_.size()) continue;
        const bool emphasized = mode_ == Mode::sunburst && (region.id == selected_ || region.id == hovered_);
        addRegionPath(context, region);
        const auto &item = items_[region.itemIndex];
        const bool typeBranch = mode_ == Mode::sunburst && typeBranch_ && item.depth > 0 && item.branch == *typeBranch_;
        setItemColor(
            context,
            region,
            colorMode_,
            emphasized,
            typeBranch
        );
        if (!region.container) cairo_fill_preserve(context);
        if (!region.radial && !region.container) {
            cairo_pattern_t *cushion = cairo_pattern_create_radial(
                region.bounds.x + region.bounds.width * 0.38,
                region.bounds.y + region.bounds.height * 0.34,
                0,
                region.bounds.x + region.bounds.width * 0.5,
                region.bounds.y + region.bounds.height * 0.5,
                std::max(1.0, std::hypot(region.bounds.width, region.bounds.height) * 0.72)
            );
            cairo_pattern_add_color_stop_rgba(cushion, 0, 1, 1, 1, 0.24);
            cairo_pattern_add_color_stop_rgba(cushion, 0.45, 1, 1, 1, 0.0);
            cairo_pattern_add_color_stop_rgba(cushion, 1, 0, 0, 0, 0.48);
            cairo_set_source(context, cushion);
            cairo_fill_preserve(context);
            cairo_pattern_destroy(cushion);
        }
        // Gathered items keep their colour; items a run changed are filled black.
        if (!region.container && has(operated_, region.id)) {
            cairo_set_source_rgba(context, 0, 0, 0, 0.96);
            cairo_fill_preserve(context);
        }
        // A Sunburst segment under a gathered folder takes the shade before its
        // outline; the map shades the shaded blocks' union in paintWorkspace.
        if (mode_ == Mode::sunburst && shaded(region.id)) {
            shadeGathered(context, accentRed_, accentGreen_, accentBlue_);
            addRegionPath(context, region);
        }
        if (mode_ == Mode::sunburst && region.id == selected_) cairo_set_source_rgb(context, 0.12, 0.42, 0.90);
        else if (region.container) cairo_set_source_rgba(context, 0, 0, 0, 0.85);
        else cairo_set_source_rgba(
            context,
            foregroundRed_,
            foregroundGreen_,
            foregroundBlue_,
            0.46
        );
        cairo_set_line_width(context, mode_ == Mode::sunburst && region.id == selected_ ? 2.5 : region.container ? 2.0 : 1.0);
        cairo_stroke(context);
        const auto match = !region.container && !has(covered_, region.id) && !has(operated_, region.id)
            ? typeMatch(region.id) : std::string{};
        if (!match.empty()) {
            cairo_save(context);
            const auto &r = region.bounds;
            cairo_rectangle(context, r.x, r.y, r.width, r.height); cairo_clip(context);
            if (match == "none" || match == "partial" || match == "unknown") {
                // Neutral dimming preserves hierarchy colors and geometry.
                cairo_set_source_rgba(context, .5, .5, .5, .82); cairo_paint(context);
            }
            cairo_set_source_rgba(context, foregroundRed_, foregroundGreen_, foregroundBlue_, .9);
            if (match == "match") {
                cairo_set_line_width(context, 2);
                cairo_rectangle(context, r.x + 1, r.y + 1, std::max(0., r.width - 2), std::max(0., r.height - 2));
                cairo_stroke(context);
            } else if (match == "partial" || match == "unknown") {
                // Shared mixed/unknown classifications never get a solid match fill.
                cairo_set_line_width(context, 1);
                if (match == "unknown") { const double dash[] = {1, 5}; cairo_set_dash(context, dash, 2, 0); }
                for (double x = r.x - r.height; x < r.x + r.width; x += 9) {
                    cairo_move_to(context, x, r.y + r.height); cairo_line_to(context, x + r.height, r.y);
                }
                cairo_stroke(context);
            }
            cairo_restore(context);
        }
        if (region.radial && region.hiddenDepth > 0) {
            const double centerX = region.bounds.x + region.bounds.width * 0.5;
            const double centerY = region.bounds.y + region.bounds.height * 0.5;
            const double dash[] = {2.0, 3.0};
            cairo_set_dash(context, dash, 2, 0);
            cairo_set_source_rgba(
                context,
                foregroundRed_,
                foregroundGreen_,
                foregroundBlue_,
                0.74
            );
            cairo_set_line_width(context, 2.0 + std::min(region.hiddenDepth, 4) * 0.45);
            cairo_arc(
                context,
                centerX,
                centerY,
                region.outerRadius + 2.5,
                region.startRadians,
                region.startRadians + region.sweepRadians
            );
            cairo_stroke(context);
            cairo_set_dash(context, nullptr, 0, 0);
        }
    }
    // Gathered segments take the Treemap's band, drawn after every segment so
    // a later neighbour never covers it.
    if (mode_ == Mode::sunburst) for (const auto &region : layout_.regions()) {
        if (region.itemIndex >= items_.size() || !region.radial || region.sweepRadians <= 0 || !outlined(region.id)) continue;
        addRegionPath(context, region);
        strokeGatheredBand(context, accentRed_, accentGreen_, accentBlue_);
    }
    if (mode_ == Mode::treemap) paintWorkspace(context, textContext);

    DUProductCircle center{};
    if (mode_ == Mode::sunburst && du_product_layout_sunburst_center(layout_.handle(), &center)) {
        const double centerX = center.x;
        const double centerY = center.y;
        const double radius = center.radius;
        centerHitX_ = centerX;
        centerHitY_ = centerY;
        centerHitRadius_ = radius;
        centerHitEnabled_ = true;
        cairo_set_source_rgba(
            context,
            foregroundRed_,
            foregroundGreen_,
            foregroundBlue_,
            0.09
        );
        cairo_arc(context, centerX, centerY, radius, 0, 2 * pi);
        cairo_fill(context);
        cairo_set_source_rgba(
            context,
            foregroundRed_,
            foregroundGreen_,
            foregroundBlue_,
            foregroundAlpha_
        );
        // The smaller text wherever the larger size text would not show whole.
        PangoLayout *probe = textContext || widestSizeText_.contains(16.0) ? nullptr : pango_cairo_create_layout(context);
        const bool compactCenter = radius * 1.64 < widestSizeText(probe ? pango_layout_get_context(probe) : textContext, 16 * scale);
        if (probe) g_object_unref(probe);
        drawText(
            0,
            context,
            items_.front().name.c_str(),
            (compactCenter ? 9 : 13) * scale,
            true,
            centerX - radius * 0.82,
            centerY - (compactCenter ? 13 : 23) * scale,
            radius * 1.64,
            PANGO_ALIGN_CENTER
        );
        char *formatted = g_format_size(items_.front().bytes);
        drawText(
            1,
            context,
            formatted,
            (compactCenter ? 10 : 16) * scale,
            false,
            centerX - radius * 0.82,
            centerY + (compactCenter ? 1 : -2) * scale,
            radius * 1.64,
            PANGO_ALIGN_CENTER
        );
        g_free(formatted);
        if (!compactCenter) {
            drawText(
                2,
                context,
                T_("metric.allocated"),
                10 * scale,
                false,
                centerX - radius * 0.82,
                centerY + 23 * scale,
                radius * 1.64,
                PANGO_ALIGN_CENTER
            );
        }

        if (showsCapacity) {
            double outerRadius = radius;
            for (const auto &region : layout_.regions()) outerRadius = std::max(outerRadius, region.outerRadius);
            const double ringRadius = outerRadius + 8.0;
            const double total = static_cast<double>(capacity_.capacityBytes);
            double cursor = -pi * 0.5;
            const auto segment = [&](double amount, double red, double green, double blue) {
                if (amount <= 0.0) return;
                const double sweep = 2.0 * pi * amount / total;
                cairo_new_path(context);
                cairo_set_source_rgb(context, red, green, blue);
                cairo_set_line_width(context, 8.0);
                cairo_arc(context, centerX, centerY, ringRadius, cursor, cursor + sweep);
                cairo_stroke(context);
                cursor += sweep;
            };
            segment(static_cast<double>(capacity_.accountedBytes), 0.20, 0.58, 0.96);
            segment(static_cast<double>(capacity_.unfinishedBytes), 0.86, 0.66, 0.28);
            segment(static_cast<double>(capacity_.unaccountedBytes), 0.55, 0.59, 0.66);
            segment(static_cast<double>(capacity_.freeBytes), 0.25, 0.28, 0.34);

            const double legendY = height - 22.0 * scale;
            const char *labels[] = {
                T_("capacity.accounted"), T_("capacity.unfinished"), T_("capacity.unaccounted"), T_("capacity.free"), T_("capacity.aggregate"), T_("capacity.hidden-depth")
            };
            const double colors[][3] = {
                {0.20, 0.58, 0.96}, {0.86, 0.66, 0.28}, {0.55, 0.59, 0.66}, {0.25, 0.28, 0.34},
                {0.58, 0.43, 0.78}, {0.42, 0.72, 0.96}
            };
            // Right to left the legend mirrors: its first entry at the right,
            // each label left of its swatch and aligned to it, as KDE's
            // mirrored Flow and Windows's right-to-left Grid place theirs.
            // GTK gives the widget's text context its direction.
            const bool rightToLeft = textContext && pango_context_get_base_dir(textContext) == PANGO_DIRECTION_RTL;
            const double slot = width / 6.0;
            for (int index = 0; index < 6; ++index) {
                const double x = index * slot + 8.0;
                cairo_set_source_rgb(
                    context,
                    colors[index][0],
                    colors[index][1],
                    colors[index][2]
                );
                cairo_set_line_width(context, index == 5 ? 4.0 : 2.0);
                if (index == 5) {
                    const double dash[] = {3.0, 3.0};
                    cairo_set_dash(context, dash, 2, 0);
                }
                // From the entry's start, so a dashed swatch mirrors too.
                cairo_move_to(context, rightToLeft ? width - x : x, legendY + 5.0 * scale);
                cairo_line_to(context, rightToLeft ? width - x - 20.0 : x + 20.0, legendY + 5.0 * scale);
                cairo_stroke(context);
                cairo_set_dash(context, nullptr, 0, 0);
                cairo_set_source_rgba(
                    context,
                    foregroundRed_,
                    foregroundGreen_,
                    foregroundBlue_,
                    foregroundAlpha_
                );
                drawText(
                    3 + static_cast<std::size_t>(index),
                    context,
                    labels[index],
                    9 * scale,
                    false,
                    rightToLeft ? width - x - slot + 6.0 : x + 25.0,
                    legendY,
                    slot - 31.0,
                    rightToLeft ? PANGO_ALIGN_RIGHT : PANGO_ALIGN_LEFT
                );
            }
        }
    }

    if (focused_) {
        cairo_set_source_rgb(context, 0.12, 0.42, 0.90);
        cairo_set_line_width(context, 2.0);
        cairo_rectangle(
            context,
            mode_ == Mode::treemap ? 6 : 2,
            mode_ == Mode::treemap ? 6 : 2,
            std::max(0.0, width - (mode_ == Mode::treemap ? 12 : 4)),
            std::max(0.0, height - (mode_ == Mode::treemap ? 12 : 4))
        );
        cairo_stroke(context);
    }
}

int DiskitHierarchyChart::widestSizeText(PangoContext *context, double size) const
{
    if (const auto found = widestSizeText_.find(size); found != widestSizeText_.end()) return found->second;
    auto *layout = pango_layout_new(context);
    auto *font = pango_font_description_new();
    pango_font_description_set_family(font, "sans-serif");
    pango_font_description_set_absolute_size(font, size * PANGO_SCALE);
    pango_layout_set_font_description(layout, font);
    pango_font_description_free(font);
    // The most digits of each unit the size format gives, from bytes up.
    int widest = 0;
    for (const std::uint64_t bytes : {std::uint64_t(999), std::uint64_t(999949), std::uint64_t(999949) * 1000,
             std::uint64_t(999949) * 1000000, std::uint64_t(999949) * 1000000000, std::uint64_t(999949) * 1000000000000,
             std::numeric_limits<std::uint64_t>::max()}) {
        char *text = g_format_size(bytes);
        pango_layout_set_text(layout, text, -1);
        g_free(text);
        int width = 0;
        pango_layout_get_pixel_size(layout, &width, nullptr);
        widest = std::max(widest, width);
    }
    g_object_unref(layout);
    return widestSizeText_[size] = widest;
}

std::pair<int, int> DiskitHierarchyChart::minimumSize(PangoContext *context) const
{
    if (mode_ == Mode::treemap) {
        // One tile with its size label, in the labels' own font.
        auto *layout = pango_layout_new(context);
        auto *font = pango_font_description_from_string(font_.c_str());
        pango_layout_set_font_description(layout, font);
        pango_font_description_free(font);
        int widest = 0, line = 0;
        for (const std::uint64_t bytes : {std::uint64_t(999), std::uint64_t(999949) * 1000000000000,
                 std::numeric_limits<std::uint64_t>::max()}) {
            char *text = g_format_size(bytes);
            pango_layout_set_text(layout, text, -1);
            g_free(text);
            int width = 0;
            pango_layout_get_pixel_size(layout, &width, &line);
            widest = std::max(widest, width);
        }
        g_object_unref(layout);
        return {widest, line};
    }
    // The centre shows its size whole at its smaller text (renderContent's
    // box, 1.64 radii wide); the shared layout gives the centre's radius for a
    // side. The smallest side whose centre holds it, by bisection.
    const double scale = textScale(context);
    const int need = widestSizeText(context, 10 * scale);
    const int legend = capacity_.capacityBytes > 0 ? static_cast<int>(std::ceil(capacityLegendHeight * scale)) : 0;
    if (need == sideNeed_) return {side_, side_ + legend};
    const std::vector<DiskitHierarchyItem> root{{.id = 1, .name = "", .kind = "directory", .bytes = 1}};
    diskit::product::HierarchyLayout probe;
    auto holds = [&](int side) {
        probe.build(root, diskit::product::Mode::sunburst, side, side);
        DUProductCircle center{};
        return du_product_layout_sunburst_center(probe.handle(), &center) && center.radius * 1.64 >= need;
    };
    int low = 1, high = 1;
    while (!holds(high) && high < (1 << 16)) high *= 2;
    while (low < high) {
        const int middle = low + (high - low) / 2;
        if (holds(middle)) high = middle; else low = middle + 1;
    }
    sideNeed_ = need; side_ = high;
    // A volume's capacity legend sits below the rings (renderContent).
    return {high, high + legend};
}

bool DiskitHierarchyChart::hitsSunburstCenter(double x, double y) const
{
    return !resizePending_ && centerHitEnabled_ && std::isfinite(x) && std::isfinite(y)
        && std::hypot(x - centerHitX_, y - centerHitY_) <= centerHitRadius_;
}

// From an edge, a step forward reaches the first stop and a step back the
// last: Home and End (D11).
std::uint32_t DiskitHierarchyChart::moveCurrent(int delta, bool fromEdge)
{
    // Keys can arrive after new items and before the frame that lays them out.
    layout_.refresh(items_, mode_ == Mode::sunburst
        ? diskit::product::Mode::sunburst : diskit::product::Mode::treemap);
    std::vector<std::size_t> visible;
    for (const auto &region : layout_.regions()) {
        if (region.interactive && region.itemIndex < items_.size()) visible.push_back(region.itemIndex);
    }
    if (mode_ == Mode::treemap && !items_.empty()
        && std::find(visible.begin(), visible.end(), 0) == visible.end()) visible.insert(visible.begin(), 0);
    if (visible.empty()) return 0;
    const auto found = fromEdge ? visible.end() : std::find(visible.begin(), visible.end(), currentIndex_);
    const long long current = found == visible.end() ? (delta > 0 ? -1 : 0)
        : std::distance(visible.begin(), found);
    const long long size = static_cast<long long>(visible.size());
    currentIndex_ = visible[static_cast<std::size_t>(((current + delta) % size + size) % size)];
    return items_[currentIndex_].id;
}

// Return, Space and Gather-Space act on the cursor, so an accepted selection
// moves it when the node is in the current projection. Root zero is an
// ordinary item ID here, which is also how the chart draws selection 0.
// Otherwise the cursor stays where it is, and setItems keeps or resets it.
void DiskitHierarchyChart::followSelection(std::uint32_t id)
{
    const std::size_t index = indexFor(id);
    if (index != std::numeric_limits<std::size_t>::max()) currentIndex_ = index;
}

std::uint32_t DiskitHierarchyChart::current() const
{
    return currentIndex_ < items_.size() ? items_[currentIndex_].id : 0;
}

void DiskitHierarchyChart::invalidateWorkspace()
{
    du_product_treemap_workspace_destroy(workspace_); workspace_ = nullptr;
    labels_.clear(); labelText_.clear();
    for (auto *layout : labelLayouts_) if (layout) g_object_unref(layout);
    labelLayouts_.clear();
}
void DiskitHierarchyChart::setFont(const PangoFontDescription *font)
{
    if (!font) return;
    char *description = pango_font_description_to_string(font);
    if (font_ != description) { font_ = description; invalidateWorkspace(); }
    g_free(description);
}
void DiskitHierarchyChart::buildWorkspace(cairo_t *context, double width, double height, PangoContext *textContext)
{
    const auto serial = textContext ? pango_context_get_serial(textContext) : 0;
    if (workspace_ && width == workspaceWidth_ && height == workspaceHeight_ && serial == textContextSerial_) return;
    textContextSerial_ = serial;
    invalidateWorkspace(); workspaceWidth_ = width; workspaceHeight_ = height;
    auto *layout = textContext ? pango_layout_new(textContext) : pango_cairo_create_layout(context);
    auto *font = pango_font_description_from_string(font_.c_str());
    const auto weight = pango_font_description_get_weight(font);
    pango_layout_set_single_paragraph_mode(layout, TRUE);
    std::vector<DUProductLabelMeasurement> measurements;
    for (const auto &entry : items_) {
        char *size = g_format_size(entry.bytes);
        auto text = F_("chart.item-size-help", {{"name", entry.name}, {"bytes", size}}); g_free(size);
        pango_font_description_set_weight(font, entry.depth == 0 || entry.kind == "directory" || entry.kind == "fileTypeGroup" ? PANGO_WEIGHT_SEMIBOLD : weight);
        pango_layout_set_font_description(layout, font);
        pango_layout_set_text(layout, text.c_str(), -1);
        int w, h; pango_layout_get_pixel_size(layout, &w, &h);
        measurements.push_back({entry.id, static_cast<double>(w), static_cast<double>(h)});
        labelText_.emplace(entry.id, std::move(text));
    }
    pango_font_description_free(font); g_object_unref(layout);
    workspace_ = du_product_treemap_workspace_create(layout_.handle(), measurements.data(), measurements.size());
    labels_.resize(du_product_treemap_workspace_label_count(workspace_));
    labels_.resize(du_product_treemap_workspace_labels(workspace_, labels_.data(), labels_.size()));
}
std::optional<std::uint32_t> DiskitHierarchyChart::hitNode(double x, double y) const
{
    if (resizePending_) return {};
    if (mode_ != Mode::treemap) return layout_.hitTest(x, y);
    std::uint32_t id = 0;
    return du_product_treemap_workspace_hit(workspace_, x, y, &id) ? std::optional(id) : std::nullopt;
}
DUProductSelectionOutline DiskitHierarchyChart::selectionOutline() const
{
    DUProductSelectionOutline outline{};
    if (workspace_ && mode_ == Mode::treemap && workspaceSelected_)
        du_product_treemap_workspace_selection(workspace_, *workspaceSelected_, ancestry_.data(), ancestry_.size(), &outline);
    return outline;
}
std::string DiskitHierarchyChart::selectionDisclosure() const
{
    if (mode_ != Mode::treemap || !workspaceSelected_) return {};
    const auto outline = selectionOutline();
    if (outline.representation == 0) return T_("workspace.unrepresented");
    if (outline.representation != 2) return {};
    const auto *represented = item(outline.represented_id);
    return F_("workspace.containing-outline", {{"name", represented ? represented->name : T_("tree.current-folder")}});
}
void DiskitHierarchyChart::paintWorkspace(cairo_t *context, PangoContext *textContext)
{
    // Everything drawn under a gathered folder: one shade over the shaded
    // blocks' union, which is the outermost ones', or the whole view inside a
    // gathered folder, before the labels, which cover it, and left out of the
    // selection dim.
    auto &shades = shadeRects_;
    shades.clear();
    if (!items_.empty() && shaded(items_.front().id)) shades.push_back({0, 0, workspaceWidth_, workspaceHeight_});
    else if (!covered_.empty()) for (const auto &region : layout_.regions())
        if (region.itemIndex < items_.size() && shaded(region.id)
                && region.bounds.width > 0 && region.bounds.height > 0) shades.push_back(region.bounds);
    if (!shades.empty()) {
        // Same-direction rectangles under the nonzero rule fill their union once.
        cairo_new_path(context);
        for (const auto &r : shades) cairo_rectangle(context, r.x, r.y, r.width, r.height);
        shadeGathered(context, accentRed_, accentGreen_, accentBlue_);
    }
    // Each label is shaped once, on the first paint after the workspace is
    // built; without the widget's text context, its layout follows each
    // frame's cairo context, as a layout created from it would.
    if (labelLayouts_.size() != labels_.size()) {
        for (auto *layout : labelLayouts_) if (layout) g_object_unref(layout);
        labelLayouts_.assign(labels_.size(), nullptr);
    }
    PangoFontDescription *font = nullptr;
    auto weight = PANGO_WEIGHT_NORMAL;
    for (std::size_t index = 0; index < labels_.size(); ++index) {
        const auto &label = labels_[index];
        auto *&layout = labelLayouts_[index];
        if (!layout) {
            if (!font) { font = pango_font_description_from_string(font_.c_str()); weight = pango_font_description_get_weight(font); }
            layout = textContext ? pango_layout_new(textContext) : pango_cairo_create_layout(context);
            pango_layout_set_single_paragraph_mode(layout, TRUE);
            const auto *entry = item(label.id);
            pango_font_description_set_weight(font, label.depth == 0 || (entry && (entry->kind == "directory" || entry->kind == "fileTypeGroup")) ? PANGO_WEIGHT_SEMIBOLD : weight);
            pango_layout_set_font_description(layout, font);
            pango_layout_set_text(layout, labelText_.at(label.id).c_str(), -1);
        } else if (!textContext) pango_cairo_update_layout(context, layout);
        cairo_save(context);
        cairo_rectangle(context, label.x, label.y, label.width, label.height); cairo_clip(context);
        cairo_set_source_rgb(context, .10, .12, .15); cairo_paint(context);
        cairo_set_source_rgb(context, 1, 1, 1);
        cairo_move_to(context, label.x, label.y); pango_cairo_show_layout(context, layout);
        cairo_restore(context);
    }
    if (font) pango_font_description_free(font);
    // Shared exact/containing bounds drive the same selection dimming for
    // tree and map input. Include labels; leave hit targets and layout intact.
    const auto outline = selectionOutline();
    // Gathered blocks, leaf or folder, and the viewport for a gathered folder
    // in view stay undimmed under an accent band.
    auto &gathered = gatheredRects_;
    gathered.clear();
    for (const auto &region : layout_.regions())
        if (region.itemIndex < items_.size() && outlined(region.id)
                && region.bounds.width > 0 && region.bounds.height > 0) gathered.push_back(region.bounds);
    if (!items_.empty() && outlined(items_.front().id)) gathered.push_back({0, 0, workspaceWidth_, workspaceHeight_});
    if (outline.representation) {
        // Clearing the union of the selected, gathered and shaded blocks from
        // one dimmed layer leaves nested blocks undimmed.
        cairo_save(context);
        cairo_push_group(context);
        cairo_rectangle(context, 0, 0, workspaceWidth_, workspaceHeight_);
        cairo_set_source_rgba(context, 0, 0, 0, 180.0 / 255.0);
        cairo_fill(context);
        cairo_set_operator(context, CAIRO_OPERATOR_CLEAR);
        cairo_rectangle(context, outline.x, outline.y, outline.width, outline.height);
        for (const auto &r : gathered) cairo_rectangle(context, r.x, r.y, r.width, r.height);
        for (const auto &r : shades) cairo_rectangle(context, r.x, r.y, r.width, r.height);
        cairo_fill(context);
        cairo_pop_group_to_source(context);
        cairo_paint(context);
        cairo_restore(context);
    }
    // Over the dim and under the selection outline, inset within each block.
    for (const auto &r : gathered) {
        const double dx = std::min(2.25, r.width / 2), dy = std::min(2.25, r.height / 2);
        cairo_save(context);
        cairo_rectangle(context, r.x, r.y, r.width, r.height); cairo_clip(context);
        cairo_rectangle(context, r.x + dx, r.y + dy, r.width - 2 * dx, r.height - 2 * dy);
        strokeGatheredBand(context, accentRed_, accentGreen_, accentBlue_);
        cairo_restore(context);
    }
    // Hover and persistent selection are distinct overlays; neither changes geometry.
    if (hovered_) {
        DUProductSelectionOutline hover{};
        if (du_product_treemap_workspace_selection(workspace_, *hovered_, nullptr, 0, &hover) && hover.representation == 1) {
            cairo_save(context);
            cairo_rectangle(context, hover.x, hover.y, hover.width, hover.height); cairo_clip(context);
            const double dash[] = {2, 3}; cairo_set_dash(context, dash, 2, 0);
            cairo_set_source_rgb(context, 1, 1, 1); cairo_set_line_width(context, 1.5);
            cairo_rectangle(context, hover.x + 4, hover.y + 4, std::max(0.0, hover.width - 8), std::max(0.0, hover.height - 8)); cairo_stroke(context);
            cairo_restore(context);
        }
    }
    if (outline.representation) {
        cairo_save(context);
        cairo_rectangle(context, outline.x, outline.y, outline.width, outline.height); cairo_clip(context);
        cairo_rectangle(context, outline.x + 2, outline.y + 2, std::max(0.0, outline.width - 4), std::max(0.0, outline.height - 4));
        cairo_set_source_rgb(context, 0, 0, 0); cairo_set_line_width(context, 4); cairo_stroke_preserve(context);
        cairo_set_source_rgb(context, 1, 1, 1); cairo_set_line_width(context, 2); cairo_stroke(context);
        cairo_restore(context);
    }
}
