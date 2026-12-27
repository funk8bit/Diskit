#pragma once
#include "ProductTreeWorkspace.h"
#include <gtk/gtk.h>
#include <map>
#include <tuple>

// Native row materialization, controls, focus and scrolling. All tree decisions
// and row metrics/order come from the shared workspace and retained queries.
class DiskitTreePane final {
public:
    explicit DiskitTreePane(DiskitTreeWorkspace &workspace);
    ~DiskitTreePane();
    GtkWidget *widget() const { return pane_; }
    GtkColumnView *view() const { return GTK_COLUMN_VIEW(view_); }
    void setActive(bool active);
    bool page(std::uint32_t parent, bool next);
    void activate(guint position);
    void click(guint position, int presses, GdkModifierType modifiers = static_cast<GdkModifierType>(0));
    bool pagerAt(guint position) const;
    std::optional<std::uint32_t> nodeAt(guint position) const;
    std::optional<DiskitTreeItem> itemAt(guint position) const;
    // A row's menu request: the window selects the row's node (command 2),
    // then opens the menu.
    std::function<void(std::uint32_t, GtkWidget *, double, double)> contextRequested;
    // `retry` is true for a deliberate focus or hover entry, which may retry a
    // failed details reply; the last argument is true for pointer hover, whose
    // details wait for the hover delay (D14).
    std::function<void(std::optional<std::uint32_t>, GtkWidget *, double, double, bool retry, bool hover)> detailsRequested;
    // A click on a row (pointer true), or Space on the selected row, with the
    // modifiers held; true when the window took it as a Gather click (D1,
    // D15). Otherwise a click selects and Space selects natively.
    std::function<bool(const DiskitTreeItem &, GdkModifierType, bool pointer)> gatherClicked;
    // A click on the selected row's node that is no Gather click, with the
    // modifiers held.
    std::function<void(std::uint32_t, GdkModifierType)> selectedClicked;
    // The node of a row about to open by a double-click or Enter.
    std::function<void(std::uint32_t)> opening;
    void requestDetails(guint position, GtkWidget *anchor, double x, double y, bool retry = false, bool hover = false);
    void requestContext(guint position, GtkWidget *anchor, double x, double y);
private:
    struct Page {
        DiskitTreeItem parent;
        std::vector<DiskitTreeItem> rows;
        bool next = false, later = false, loading = false;
        std::string error;
    };
    void invalidate();
    void synchronize();
    void schedule();
    void rebuild();
    void fetch();
    void selectionChanged();
    void expanded(GtkTreeListRow *row);
    static void setup(GtkSignalListItemFactory *, GtkListItem *, gpointer);
    static void bind(GtkSignalListItemFactory *, GtkListItem *, gpointer);
    static void unbind(GtkSignalListItemFactory *, GtkListItem *, gpointer);
    static void refresh(GtkListItem *item);
    DiskitTreeWorkspace &workspace_;
    GtkWidget *pane_ = nullptr, *view_ = nullptr;
    GtkWidget *revealFailure_ = nullptr, *revealLabel_ = nullptr; // Failed selection reveal and its Retry.
    GtkWidget *sortButtons_[3] = {}, *sortLabels_[3] = {}, *sortArrows_[3] = {};
    GListStore *roots_ = nullptr;
    GtkTreeListModel *tree_ = nullptr;
    GtkSingleSelection *selection_ = nullptr;
    GtkColumnViewColumn *sizeColumn_ = nullptr;
    std::map<std::uint32_t, Page> pages_;
    std::vector<DiskitTreeItem> path_;
    std::optional<DiskitTreeItem> root_;
    std::optional<std::uint32_t> selected_;
    std::optional<std::tuple<std::uint32_t, std::string, std::uint32_t>> lastPress_; // Node, scan and root of the last click.
    bool pagerPress_ = false; // The last first press loaded a pager page (D13).
    std::set<std::uint32_t> visibleParents_;
    guint idle_ = 0;
    bool active_ = false, applying_ = false, revealNeeded_ = false, scrollNeeded_ = false;
};
