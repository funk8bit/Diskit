#pragma once
#include "ProductFrameWatch.h"
#include "ProductTreeWorkspace.h"
#include <gtk/gtk.h>
#include <memory>

std::string diskit_retained_details(const DiskitTreeDetails &, const std::string &metric);

// A nonmodal native overlay: allocation is bounded by the content area, and
// only the card receives input. Hover never moves focus or intercepts the target.
class DiskitItemDetails final {
public:
    explicit DiskitItemDetails(GtkWidget *content);
    ~DiskitItemDetails();
    GtkWidget *widget() const { return overlay_; }
    GtkWidget *card() const { return card_; }
    void show(GtkWidget *anchor, double x, double y, const std::string &text);
    void clear();
    std::function<void()> geometryChanged;
    bool key(guint key);
private:
    void place();
    bool followAnchor();
    GtkWidget *anchor_ = nullptr;
    graphene_rect_t anchorBounds_{};
    GtkWidget *overlay_, *card_, *scroll_, *label_;
    double x_ = 0, y_ = 0;
    std::unique_ptr<DiskitFrameWatch> follow_;
    int width_ = 0, height_ = 0;
};
