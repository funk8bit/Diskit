#pragma once
#include "ProductFrameWatch.h"
#include "ProductTreeWorkspace.h"
#include <gtk/gtk.h>
#include <memory>
#include <optional>

// Native geometry, preference storage and summary rendering only.
class DiskitTreemapPane final {
public:
    explicit DiskitTreemapPane(GtkWidget *tree, GtkWidget *lower = nullptr);
    ~DiskitTreemapPane();
    GtkWidget *widget() const { return pane_; }
    GtkWidget *lower() const { return lower_; }
    GtkWidget *treeHost() const { return treeHost_; }
    bool compact() const { return compact_; }
    void setActive(bool active);
    void update(const std::optional<DiskitTypeSummary> &summary);
    // Saves a changed layout; false while it cannot be, keeping it for the next save.
    bool save();
    std::function<void(std::optional<std::string>)> emphasisRequested;
    // The Retry button, shown while the type summary has failed.
    std::function<void()> retryRequested;
    std::function<void()> detailsEntered;
    // A failed save, reported once (also as a warning) until a save succeeds.
    std::function<void(const std::string &path, const std::string &reason)> saveFailed;
    // A saved layout that exists but cannot be read, on the first activation;
    // the default layout stays (also reported as a warning).
    std::function<void(const std::string &path, const std::string &reason)> loadFailed;
    // A type and its description, the system's or a generic one (D14).
    std::string typeDescription(const std::string &type);
private:
    bool adapt();
    struct Appearance { GIcon *icon; std::string description; };
    const Appearance &appearance(const std::string &type);
    void selectPane();
    GtkWidget *pane_ = nullptr, *upper_ = nullptr, *lower_ = nullptr, *treeHost_ = nullptr, *types_ = nullptr, *tabs_ = nullptr, *treeTab_ = nullptr, *typesTab_ = nullptr, *scope_ = nullptr, *typesView_ = nullptr;
    GtkStringList *rows_;
    GtkSingleSelection *selection_ = nullptr;
    GtkWidget *clear_ = nullptr, *retry_ = nullptr;
    bool applying_ = false;
    std::map<std::string, Appearance> appearances_;
    std::unique_ptr<DiskitFrameWatch> adapt_;
    int settlingFrames_ = 0, maximumHeight_ = 0;
    int width_ = 0, height_ = 0, upperWidth_ = 0, heightPosition_ = 0, widthPosition_ = 0;
    double heightFraction_ = .45, widthFraction_ = .70;
    bool compact_ = false, dirty_ = false, active_ = false, loaded_ = false, failureReported_ = false;
    int sunburstPosition_ = -1; // Unset until Treemap first shows.
    int sideBySide_ = 0; // The tree's and types' minimum widths with the handle.
    GtkOrientation sunburstOrientation_ = GTK_ORIENTATION_HORIZONTAL;
    std::optional<DiskitTypeSummary> summary_;
};
