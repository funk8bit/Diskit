#include "ProductItemDetails.h"
#include "ProductStrings.h"
#include <algorithm>

namespace {
std::string bytes(std::optional<std::uint64_t> value) {
    if (!value) return T_("tree.unavailable");
    char *formatted = g_format_size(*value);
    std::string result(formatted); g_free(formatted); return result;
}
}
std::string diskit_retained_details(const DiskitTreeDetails &details, const std::string &metric) {
    const auto metricName = T_(metric == "allocated" ? "metric.allocated" : "metric.reported");
    // Name, kind and size, then the full path, as every hover callout (D14).
    std::string result = details.item.name + '\n'
        + F_("list.join-bullet", {{"first", diskit_item_kind(details.item.kind)}, {"second",
            F_("workspace.detail-size", {{"metric", metricName}, {"size", bytes(details.item.bytes)}})}})
        + '\n' + details.path;
    if (details.item.completeness != "complete") result += '\n' + std::string(T_("tree.incomplete"));
    if (metric == "reported") result += '\n' + std::string(T_("metric.reported.help"));
    return result;
}
DiskitItemDetails::DiskitItemDetails(GtkWidget *content) {
    overlay_ = gtk_overlay_new(); g_object_ref_sink(overlay_);
    gtk_overlay_set_child(GTK_OVERLAY(overlay_), content);
    card_ = gtk_frame_new(nullptr);
    gtk_widget_set_name(card_, "diskit-item-details");
    // Physical positioning is independent of text direction, including RTL paths.
    gtk_widget_set_direction(card_, GTK_TEXT_DIR_LTR);
    gtk_widget_set_halign(card_, GTK_ALIGN_START); gtk_widget_set_valign(card_, GTK_ALIGN_START);
    scroll_ = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll_), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    label_ = gtk_label_new(nullptr);
    gtk_label_set_wrap(GTK_LABEL(label_), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(label_), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_xalign(GTK_LABEL(label_), 0);
    gtk_widget_set_valign(label_, GTK_ALIGN_START);
    for (auto set : {gtk_widget_set_margin_start, gtk_widget_set_margin_end, gtk_widget_set_margin_top, gtk_widget_set_margin_bottom}) set(label_, 10);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll_), label_);
    gtk_frame_set_child(GTK_FRAME(card_), scroll_);
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay_), card_);
    gtk_widget_set_visible(card_, FALSE);
    // A shown card follows its anchor each frame; a hidden one needs no ticks.
    follow_ = std::make_unique<DiskitFrameWatch>(overlay_, [this] { return followAnchor(); }, 1);
}
DiskitItemDetails::~DiskitItemDetails() {
    // Owned widget callbacks must not outlive this adapter.
    follow_.reset();
    g_object_unref(overlay_);
}
bool DiskitItemDetails::followAnchor() {
    if (!anchor_) return false;
    graphene_rect_t bounds{};
    const bool moved = !gtk_widget_is_visible(anchor_)
        || !gtk_widget_compute_bounds(anchor_, overlay_, &bounds)
        || !graphene_rect_equal(&bounds, &anchorBounds_);
    if (moved || width_ != gtk_widget_get_width(overlay_) || height_ != gtk_widget_get_height(overlay_)) {
        clear(); if (geometryChanged) geometryChanged();
        return false;
    }
    return true;
}
void DiskitItemDetails::clear() { anchor_ = nullptr; gtk_widget_set_visible(card_, FALSE); gtk_label_set_text(GTK_LABEL(label_), ""); }
void DiskitItemDetails::show(GtkWidget *anchor, double x, double y, const std::string &text) {
    if (text.empty()) { clear(); return; }
    graphene_point_t point{static_cast<float>(x), static_cast<float>(y)}, mapped;
    if (!gtk_widget_compute_point(anchor, overlay_, &point, &mapped)) { clear(); return; }
    anchor_ = anchor;
    if (!gtk_widget_compute_bounds(anchor_, overlay_, &anchorBounds_)) { clear(); return; }
    x_ = mapped.x; y_ = mapped.y;
    const bool changed = text != gtk_label_get_text(GTK_LABEL(label_));
    if (changed) gtk_label_set_text(GTK_LABEL(label_), text.c_str()); // literal text; never markup
    place(); gtk_widget_set_visible(card_, TRUE); follow_->arm();
    if (changed) gtk_adjustment_set_value(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_)), 0);
}
void DiskitItemDetails::place() {
    width_ = gtk_widget_get_width(overlay_); height_ = gtk_widget_get_height(overlay_);
    const int maxWidth = std::max(1, width_ - 24);
    const int maxHeight = std::max(1, height_ / 3);
    // Measure literal, wrapped text including margins. The frame has a one-pixel
    // border; short details should not reserve the long-path cap.
    int naturalWidth = 0, naturalHeight = 0;
    gtk_widget_measure(label_, GTK_ORIENTATION_HORIZONTAL, -1, nullptr, &naturalWidth, nullptr, nullptr);
    const int width = std::min(maxWidth, naturalWidth + 2);
    gtk_widget_measure(label_, GTK_ORIENTATION_VERTICAL, std::max(1, width - 2), nullptr, &naturalHeight, nullptr, nullptr);
    const int height = std::min(maxHeight, naturalHeight + 2);
    gtk_widget_set_size_request(card_, width, height);
    // Place above or below the point, then clamp within the window content.
    const int left = std::clamp(static_cast<int>(x_) + 16, 8, std::max(8, width_ - width - 8));
    const int top = std::clamp(static_cast<int>(y_) + height + 24 < height_ ? static_cast<int>(y_) + 16 : static_cast<int>(y_) - height - 16,
        8, std::max(8, height_ - height - 8));
    gtk_widget_set_margin_start(card_, left); gtk_widget_set_margin_top(card_, top);
}
bool DiskitItemDetails::key(guint key) {
    if (!gtk_widget_get_visible(card_)) return false;
    if (key == GDK_KEY_Escape) { clear(); return true; }
    if (key != GDK_KEY_Page_Up && key != GDK_KEY_Page_Down) return false;
    auto *adjustment = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_));
    gtk_adjustment_set_value(adjustment, gtk_adjustment_get_value(adjustment)
        + (key == GDK_KEY_Page_Down ? 1 : -1) * gtk_adjustment_get_page_increment(adjustment));
    return true;
}
