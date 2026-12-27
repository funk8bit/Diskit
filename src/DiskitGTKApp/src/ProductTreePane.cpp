#include "ProductTreePane.h"
#include "ProductAccessibleId.h"
#include "ProductStrings.h"
#include "ProductWidgetLifetime.h"
#include "DiskitFrontendBridge.h"
#include <algorithm>
#include <cmath>
#include <utility>

namespace {
struct RowData {
    DiskitTreeItem item;
    bool pager = false, outside = false, next = false, later = false, loading = false;
    std::string error;
    bool operator==(const RowData &) const = default;
};
struct NativeRow { GObject parent; RowData *data; GListStore *children; };
struct NativeRowClass { GObjectClass parent; };
G_DEFINE_TYPE(NativeRow, native_row, G_TYPE_OBJECT)
void native_row_class_init(NativeRowClass *klass) {
    auto *object = G_OBJECT_CLASS(klass);
    object->finalize = +[](GObject *value) {
        auto *row = reinterpret_cast<NativeRow *>(value);
        delete row->data;
        g_clear_object(&row->children);
        G_OBJECT_CLASS(native_row_parent_class)->finalize(value);
    };
    object->get_property = +[](GObject *, guint, GValue *value, GParamSpec *) { g_value_set_uint(value, 0); };
    g_object_class_install_property(object, 1, g_param_spec_uint("revision", nullptr, nullptr, 0, G_MAXUINT, 0, G_PARAM_READABLE));
}
void native_row_init(NativeRow *row) { row->data = new RowData; row->children = nullptr; }
// Borrowed: the list row holds its item for as long as the caller holds the row.
NativeRow *nativeRow(GtkTreeListRow *row) {
    auto *item = gtk_tree_list_row_get_item(row);
    if (item) g_object_unref(item);
    return static_cast<NativeRow *>(item);
}
// The cell content of the row under a picked widget, which names its list
// item: the picked widget is inside it, or the cell or row around it.
GtkWidget *pickedContent(GtkWidget *view, GtkWidget *picked) {
    for (auto *widget = picked; widget && widget != view; widget = gtk_widget_get_parent(widget)) {
        auto *probe = widget;
        for (int depth = 0; probe && depth < 3; ++depth, probe = gtk_widget_get_first_child(probe))
            if (g_object_get_data(G_OBJECT(probe), "diskit-list-item")) return probe;
    }
    return nullptr;
}
// The position of the row under a picked widget.
guint pickedPosition(GtkWidget *view, GtkWidget *picked) {
    auto *content = pickedContent(view, picked);
    return content ? gtk_list_item_get_position(GTK_LIST_ITEM(g_object_get_data(G_OBJECT(content), "diskit-list-item")))
        : GTK_INVALID_LIST_POSITION;
}
// rows is the caller's scratch, held across one rebuild's calls.
void reconcile(GListStore *store, const std::vector<RowData> &wanted, std::vector<NativeRow *> &rows) {
    // Reuse surviving GObjects. GTK retains selection/cursor and expander state
    // when a metrics or selection snapshot leaves the identity sequence intact.
    rows.clear();
    std::map<std::pair<std::uint32_t, bool>, NativeRow *> old;
    const auto count = g_list_model_get_n_items(G_LIST_MODEL(store));
    for (guint i = 0; i < count; ++i) {
        auto *row = static_cast<NativeRow *>(g_list_model_get_item(G_LIST_MODEL(store), i));
        old[{row->data->item.id, row->data->pager}] = row;
    }
    for (const auto &entry : wanted) {
        auto found = old.find({entry.item.id, entry.pager});
        const bool reusable = found != old.end() && found->second->data->item.hasChildren == entry.item.hasChildren;
        auto *row = !reusable ? static_cast<NativeRow *>(g_object_new(native_row_get_type(), nullptr))
                                     : static_cast<NativeRow *>(g_object_ref(found->second));
        if (!entry.pager && entry.item.hasChildren && !row->children) row->children = g_list_store_new(native_row_get_type());
        if (*row->data != entry) { *row->data = entry; g_object_notify(G_OBJECT(row), "revision"); }
        rows.push_back(row);
    }
    guint prefix = 0, suffix = 0;
    auto same = [&](guint oldIndex, guint newIndex) {
        auto *row = g_list_model_get_item(G_LIST_MODEL(store), oldIndex);
        bool result = row == rows[newIndex]; g_object_unref(row); return result;
    };
    while (prefix < count && prefix < rows.size() && same(prefix, prefix)) ++prefix;
    while (suffix < count - prefix && suffix < rows.size() - prefix && same(count - 1 - suffix, rows.size() - 1 - suffix)) ++suffix;
    if (count - prefix - suffix || rows.size() - prefix - suffix)
        g_list_store_splice(store, prefix, count - prefix - suffix,
            reinterpret_cast<gpointer *>(rows.data() + prefix), rows.size() - prefix - suffix);
    for (auto *row : rows) g_object_unref(row);
    for (auto &[key, row] : old) { (void)key; g_object_unref(row); }
}
std::string percent(const DiskitTreeItem &item) {
    if (!item.fraction) return T_("tree.unavailable");
    char *text = g_strdup_printf(T_("file-type.percentage"), *item.fraction * 100);
    std::string result(text); g_free(text); return result;
}
std::string size(const DiskitTreeItem &item) {
    if (!item.bytes) return T_("tree.unavailable");
    char *text = g_format_size(*item.bytes); std::string result(text); g_free(text); return result;
}
NativeRow *bound(GtkListItem *item) {
    auto *row = GTK_TREE_LIST_ROW(gtk_list_item_get_item(item));
    return row ? nativeRow(row) : nullptr;
}
// The shared workspace's sort field for a tree sort command.
const char *sortField(int code) { return code == 4 ? "name" : code == 5 ? "size" : "percentOfParent"; }
}

DiskitTreePane::DiskitTreePane(DiskitTreeWorkspace &workspace) : workspace_(workspace) {
    pane_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4); g_object_ref_sink(pane_);
    gtk_widget_set_name(pane_, "diskit-tree-pane");
    auto *heading = gtk_label_new(T_("tree.title")); gtk_label_set_xalign(GTK_LABEL(heading), 0);
    gtk_box_append(GTK_BOX(pane_), heading);
    auto *sorts = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2);
    const char *keys[] = {"tree.name", "tree.percent-parent", "metric.allocated"};
    const char *ids[] = {"tree.sort.name", "tree.sort.percent", "tree.sort.size"};
    const int codes[] = {4, 6, 5};
    for (int i = 0; i < 3; ++i) {
        // The active sort shows its direction as an arrow, and to assistive
        // technology as the button's description.
        auto *button = sortButtons_[i] = diskit_identified_button(ids[i], nullptr);
        auto *content = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2);
        sortLabels_[i] = gtk_label_new(T_(keys[i]));
        sortArrows_[i] = gtk_image_new();
        gtk_widget_set_visible(sortArrows_[i], FALSE);
        gtk_box_append(GTK_BOX(content), sortLabels_[i]);
        gtk_box_append(GTK_BOX(content), sortArrows_[i]);
        gtk_button_set_child(GTK_BUTTON(button), content);
        gtk_accessible_update_property(GTK_ACCESSIBLE(button), GTK_ACCESSIBLE_PROPERTY_LABEL, T_(keys[i]), -1);
        g_object_set_data(G_OBJECT(button), "sort", GINT_TO_POINTER(codes[i]));
        g_signal_connect(button, "clicked", G_CALLBACK(+[](GtkButton *button, gpointer data) {
            auto *self = static_cast<DiskitTreePane *>(data);
            int code = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(button), "sort"));
            const auto &state = self->workspace_.state();
            self->workspace_.command(code, 0, state && state->sort == sortField(code) ? !state->ascending : code == 4);
        }), this);
        gtk_box_append(GTK_BOX(sorts), button);
    }
    gtk_box_append(GTK_BOX(pane_), sorts);
    roots_ = g_list_store_new(native_row_get_type());
    tree_ = gtk_tree_list_model_new(G_LIST_MODEL(g_object_ref(roots_)), FALSE, FALSE,
        +[](gpointer item, gpointer) -> GListModel * {
            auto *row = static_cast<NativeRow *>(item);
            return row->children ? G_LIST_MODEL(g_object_ref(row->children)) : nullptr;
        }, nullptr, nullptr);
    selection_ = gtk_single_selection_new(G_LIST_MODEL(g_object_ref(tree_)));
    gtk_single_selection_set_autoselect(selection_, FALSE);
    gtk_single_selection_set_can_unselect(selection_, TRUE);
    view_ = gtk_column_view_new(GTK_SELECTION_MODEL(g_object_ref(selection_)));
    gtk_widget_set_name(view_, "diskit-tree-view");
    gtk_accessible_update_property(GTK_ACCESSIBLE(view_), GTK_ACCESSIBLE_PROPERTY_LABEL, T_("tree.title"), -1);
    auto *contextKeys = gtk_event_controller_key_new();
    // Capture comes before the row's own Space bindings: Ctrl+Space would
    // unselect the row.
    gtk_event_controller_set_propagation_phase(contextKeys, GTK_PHASE_CAPTURE);
    g_signal_connect(contextKeys, "key-pressed", G_CALLBACK(+[](GtkEventControllerKey *, guint key, guint, GdkModifierType mods, gpointer data) -> gboolean {
        auto *self = static_cast<DiskitTreePane *>(data);
        // Right expands the focused folder row and Left collapses it (F4.4,
        // M10), mirrored in right-to-left text as GTK's own expander keys are,
        // through the row's expanded state as the expander's click; any other
        // row or modifier leaves the keys to the list.
        const bool right = key == GDK_KEY_Right || key == GDK_KEY_KP_Right;
        if ((right || key == GDK_KEY_Left || key == GDK_KEY_KP_Left)
            && !(mods & (GDK_CONTROL_MASK | GDK_SHIFT_MASK | GDK_ALT_MASK))) {
            auto *root = gtk_widget_get_root(self->view_);
            auto *focus = root ? gtk_root_get_focus(root) : nullptr;
            auto *row = focus ? gtk_tree_list_model_get_row(self->tree_, pickedPosition(self->view_, focus)) : nullptr;
            if (!row) return FALSE;
            const bool expand = right != (gtk_widget_get_direction(self->view_) == GTK_TEXT_DIR_RTL);
            const bool toggles = gtk_tree_list_row_is_expandable(row) && gtk_tree_list_row_get_expanded(row) != expand;
            if (toggles) gtk_tree_list_row_set_expanded(row, expand);
            g_object_unref(row);
            return toggles;
        }
        // On the focused row, Space acts as a click, Ctrl+Space is a Gather
        // click, and Shift does not gather (D15); Ctrl+Space selects a row
        // that cannot be gathered, as a Ctrl-click does. On a pager row Space
        // loads its page, as a click does (D13). A focused pager button keeps
        // its own Space. Plain Space on a row already selected keeps it
        // selected: GTK's own row binding would toggle it off.
        if (key == GDK_KEY_space || key == GDK_KEY_KP_Space) {
            auto *root = gtk_widget_get_root(self->view_);
            auto *focus = root ? gtk_root_get_focus(root) : nullptr;
            auto *button = focus ? gtk_widget_get_ancestor(focus, GTK_TYPE_BUTTON) : nullptr;
            if (button && gtk_widget_is_ancestor(button, self->view_)) return FALSE;
            const auto position = pickedPosition(self->view_, focus);
            if (self->pagerAt(position)) { self->activate(position); return TRUE; }
            const auto item = self->itemAt(position);
            const bool control = (mods & GDK_CONTROL_MASK) != 0;
            const bool gathered = item && self->gatherClicked && self->gatherClicked(*item, mods, false);
            if (control && !gathered && item) self->workspace_.command(7, item->id);
            return gathered || control || (item && gtk_single_selection_get_selected(self->selection_) == position);
        }
        // The Menu key and Shift+F10 open the focused row's menu at the row's
        // leading edge, wherever the tree has scrolled it. The menu stays the
        // tree's, which takes focus back to the row when it closes.
        if (key != GDK_KEY_Menu && !(key == GDK_KEY_F10 && (mods & GDK_SHIFT_MASK))) return FALSE;
        auto *root = gtk_widget_get_root(self->view_);
        auto *focus = root ? gtk_root_get_focus(root) : nullptr;
        if (auto *content = pickedContent(self->view_, focus)) {
            const double width = gtk_widget_get_width(content);
            self->requestContext(pickedPosition(self->view_, focus), content,
                gtk_widget_get_direction(content) == GTK_TEXT_DIR_RTL ? width - 16 : 16, gtk_widget_get_height(content) / 2.0);
        }
        return TRUE;
    }), this);
    gtk_widget_add_controller(view_, contextKeys);
    // A press anywhere on a row, its cells' padding included, is handled here
    // before ColumnView's own select action, which would toggle the row off on
    // a Ctrl-click; the expander arrow and pager buttons keep their native
    // behavior. On a pager row it loads the page. The view counts the presses
    // of a double-click across rows, so the later press of a click that loaded
    // a page neither loads, selects nor opens, wherever the new page put a row
    // (D13).
    auto *primary = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(primary), GDK_BUTTON_PRIMARY);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(primary), GTK_PHASE_CAPTURE);
    g_signal_connect(primary, "pressed", G_CALLBACK(+[](GtkGestureClick *gesture, int presses, double x, double y, gpointer data) {
        auto *self = static_cast<DiskitTreePane *>(data);
        auto *picked = gtk_widget_pick(self->view_, x, y, GTK_PICK_DEFAULT);
        auto *button = picked ? gtk_widget_get_ancestor(picked, GTK_TYPE_BUTTON) : nullptr;
        const bool native = (button && gtk_widget_is_ancestor(button, self->view_))
            || (picked && g_str_equal(gtk_widget_get_css_name(picked), "expander"));
        const auto position = pickedPosition(self->view_, picked);
        const bool node = !native && self->nodeAt(position).has_value();
        if (!node && !(!native && self->pagerAt(position)) && !(presses >= 2 && self->pagerPress_)) return;
        gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
        self->applying_ = true;
        // The pressed row takes keyboard focus, as GTK's own row press gives
        // it, so the tree's keys act on it; scroll_to moves focus once it is
        // in the list.
        gtk_widget_grab_focus(self->view_);
        if (node) gtk_column_view_scroll_to(GTK_COLUMN_VIEW(self->view_), position, nullptr, GTK_LIST_SCROLL_FOCUS, nullptr);
        self->applying_ = false;
        self->click(position, presses, gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(gesture)));
    }), this);
    gtk_widget_add_controller(view_, GTK_EVENT_CONTROLLER(primary));
    // A right-click anywhere on a row opens its menu, its cells' padding
    // included.
    auto *secondary = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(secondary), GDK_BUTTON_SECONDARY);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(secondary), GTK_PHASE_CAPTURE);
    g_signal_connect(secondary, "pressed", G_CALLBACK(+[](GtkGestureClick *gesture, int, double x, double y, gpointer data) {
        auto *self = static_cast<DiskitTreePane *>(data);
        const auto position = pickedPosition(self->view_, gtk_widget_pick(self->view_, x, y, GTK_PICK_DEFAULT));
        if (!self->nodeAt(position)) return;
        // The row takes keyboard focus, as a pressed row does, so the tree's
        // keys act on it once its menu closes (F4.2).
        self->applying_ = true;
        gtk_widget_grab_focus(self->view_);
        gtk_column_view_scroll_to(GTK_COLUMN_VIEW(self->view_), position, nullptr, GTK_LIST_SCROLL_FOCUS, nullptr);
        self->applying_ = false;
        self->requestContext(position, self->view_, x, y);
        gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
    }), this);
    gtk_widget_add_controller(view_, GTK_EVENT_CONTROLLER(secondary));
    // Only a hovered row shows its details, never focus or the keyboard
    // selection. Leaving the tree closes them, shown or
    // pending (D14).
    auto *hoverLeave = gtk_event_controller_motion_new();
    g_signal_connect(hoverLeave, "leave", G_CALLBACK(+[](GtkEventControllerMotion *, gpointer data) {
        auto *self = static_cast<DiskitTreePane *>(data);
        if (self->detailsRequested) self->detailsRequested({}, self->view_, 0, 0, false, true);
    }), this);
    gtk_widget_add_controller(view_, hoverLeave);
    auto *detailScroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
    gtk_event_controller_set_propagation_phase(detailScroll, GTK_PHASE_CAPTURE);
    g_signal_connect(detailScroll, "scroll", G_CALLBACK(+[](GtkEventControllerScroll *, double, double, gpointer data) -> gboolean {
        auto *self = static_cast<DiskitTreePane *>(data);
        if (self->detailsRequested) self->detailsRequested({}, self->view_, 0, 0, false, false);
        return FALSE; // Preserve native tree scrolling.
    }), this);
    gtk_widget_add_controller(view_, detailScroll);
    g_signal_connect(selection_, "notify::selected", G_CALLBACK(+[](GObject *, GParamSpec *, gpointer data) {
        static_cast<DiskitTreePane *>(data)->selectionChanged();
    }), this);
    g_signal_connect(tree_, "items-changed", G_CALLBACK(+[](GListModel *, guint, guint, guint, gpointer data) {
        auto *self = static_cast<DiskitTreePane *>(data);
        if (!self->applying_) self->schedule();
    }), this);
    g_signal_connect(view_, "activate", G_CALLBACK(+[](GtkColumnView *, guint position, gpointer data) {
        static_cast<DiskitTreePane *>(data)->activate(position);
    }), this);
    for (int i = 0; i < 3; ++i) {
        auto *factory = gtk_signal_list_item_factory_new();
        g_object_set_data(G_OBJECT(factory), "column", GINT_TO_POINTER(i));
        g_signal_connect(factory, "setup", G_CALLBACK(setup), this);
        g_signal_connect(factory, "bind", G_CALLBACK(bind), this);
        g_signal_connect(factory, "unbind", G_CALLBACK(unbind), this);
        auto *column = gtk_column_view_column_new(T_(keys[i]), factory);
        gtk_column_view_column_set_resizable(column, TRUE);
        gtk_column_view_column_set_expand(column, i == 0);
        gtk_column_view_append_column(GTK_COLUMN_VIEW(view_), column);
        if (i == 2) sizeColumn_ = column;
        g_object_unref(column);
    }
    auto *scroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_AUTOMATIC, GTK_POLICY_AUTOMATIC);
    gtk_widget_set_vexpand(scroll, TRUE);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), view_);
    gtk_box_append(GTK_BOX(pane_), scroll);
    // A failed selection reveal keeps the previous path and shows its error with
    // Retry, like a failed child page; only Retry or a context change asks again.
    revealFailure_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_set_name(revealFailure_, "diskit-tree-reveal-failure");
    gtk_widget_set_visible(revealFailure_, FALSE);
    revealLabel_ = gtk_label_new(nullptr);
    gtk_label_set_xalign(GTK_LABEL(revealLabel_), 0); gtk_label_set_wrap(GTK_LABEL(revealLabel_), TRUE);
    gtk_widget_set_hexpand(revealLabel_, TRUE);
    gtk_box_append(GTK_BOX(revealFailure_), revealLabel_);
    auto *revealRetry = gtk_button_new_with_label(T_("tree.retry"));
    gtk_widget_set_name(revealRetry, "diskit-tree-reveal-retry");
    g_signal_connect(revealRetry, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *self = static_cast<DiskitTreePane *>(data);
        if (self->workspace_.reveal()) gtk_widget_set_visible(self->revealFailure_, FALSE);
    }), this);
    gtk_box_append(GTK_BOX(revealFailure_), revealRetry);
    gtk_box_append(GTK_BOX(pane_), revealFailure_);
    workspace_.invalidated = [this] { invalidate(); };
    workspace_.changed = [this] { synchronize(); };
    workspace_.childrenReady = [this](std::uint32_t id, const DiskitTreeReply &reply) {
        auto it = pages_.find(id); if (it == pages_.end()) return;
        // Neither a page nor a failure: the running scan has moved past this
        // result. The page stays loading, never loaded and empty, until the
        // scan's next result reloads the tree.
        if (reply.error.empty() && !reply.parent) return;
        auto &page = it->second; page.loading = false; page.error = reply.error;
        if (reply.error.empty() && reply.parent) {
            page.parent = *reply.parent; page.rows = reply.rows; page.next = reply.hasNext;
            if (workspace_.state() && id == workspace_.state()->root) root_ = reply.parent;
        }
        rebuild(); schedule();
    };
    workspace_.revealReady = [this](std::uint32_t, const DiskitTreeReply &reply) {
        gtk_label_set_text(GTK_LABEL(revealLabel_), reply.error.c_str());
        gtk_widget_set_visible(revealFailure_, !reply.error.empty());
        if (!reply.error.empty()) return;
        path_ = reply.rows;
        if (!path_.empty()) root_ = path_.front();
        scrollNeeded_ = true; rebuild(); schedule();
    };
}
DiskitTreePane::~DiskitTreePane() {
    workspace_.changed = {}; workspace_.invalidated = {}; workspace_.childrenReady = {}; workspace_.revealReady = {};
    contextRequested = {}; detailsRequested = {}; gatherClicked = {}; selectedClicked = {}; opening = {};
    if (idle_) g_source_remove(idle_);
    g_signal_handlers_disconnect_by_data(selection_, this); g_signal_handlers_disconnect_by_data(tree_, this);
    for (guint i = 0; i < g_list_model_get_n_items(G_LIST_MODEL(tree_)); ++i) {
        auto *row = gtk_tree_list_model_get_row(tree_, i);
        g_signal_handlers_disconnect_by_data(row, this); g_object_unref(row);
    }
    // Finalize the subtree now: its handlers are bound to this object.
    diskit_detach_widget(pane_);
    g_object_unref(pane_); g_object_unref(selection_); g_object_unref(tree_); g_object_unref(roots_);
}
void DiskitTreePane::setActive(bool active) { if (active_ != active) { active_ = active; invalidate(); } }
void DiskitTreePane::invalidate() {
    pages_.clear(); path_.clear(); root_.reset(); gtk_widget_set_visible(revealFailure_, FALSE);
    selected_ = workspace_.state() ? workspace_.state()->selected : std::nullopt;
    revealNeeded_ = selected_.has_value(); rebuild(); schedule();
}
void DiskitTreePane::synchronize() {
    const auto &state = workspace_.state();
    auto selected = state ? state->selected : std::nullopt;
    if (selected != selected_) {
        selected_ = selected; path_.clear(); revealNeeded_ = selected.has_value(); scrollNeeded_ = true;
        gtk_widget_set_visible(revealFailure_, FALSE);
    }
    rebuild(); schedule();
}
void DiskitTreePane::schedule() {
    if (idle_) return;
    idle_ = g_idle_add(+[](gpointer data) -> gboolean {
        auto *self = static_cast<DiskitTreePane *>(data); self->idle_ = 0; self->fetch(); return G_SOURCE_REMOVE;
    }, this);
}
void DiskitTreePane::fetch() {
    if (!active_ || !workspace_.state()) return;
    if (revealNeeded_) { revealNeeded_ = false; workspace_.reveal(); }
    const auto parents = visibleParents_;
    for (auto id : parents) if (!pages_.contains(id)) page(id, false);
}
bool DiskitTreePane::page(std::uint32_t parent, bool next) {
    if (!visibleParents_.contains(parent) || (pages_.contains(parent) && pages_[parent].loading)) return false;
    if (!workspace_.children(parent, next)) return false;
    auto &page = pages_[parent]; page.loading = true; page.later = next; page.error.clear(); rebuild(); return true;
}
void DiskitTreePane::rebuild() {
    if (applying_) return;
    applying_ = true; visibleParents_.clear();
    // Held for the whole rebuild: each expanded row's children and its reconcile's rows.
    std::vector<RowData> children;
    std::vector<NativeRow *> rows;
    const auto &state = workspace_.state();
    if (!active_ || !state) { reconcile(roots_, {}, rows); applying_ = false; return; }
    auto root = root_.value_or(DiskitTreeItem{});
    if (!root_) { root.id = state->root; root.kind = "directory"; root.hasChildren = true; root.name = T_("tree.current-folder"); }
    reconcile(roots_, {RowData{root, false, false, false, false, false, {}}}, rows);
    std::map<std::uint32_t, DiskitTreeItem> pathChildren;
    for (const auto &entry : path_) if (entry.parent) pathChildren[*entry.parent] = entry;
    // GtkTreeListModel expands only the visible branches; never recursively
    // export descendants of a collapsed row or accumulate sibling pages.
    std::set<std::uint32_t> visited;
    for (guint i = 0; i < g_list_model_get_n_items(G_LIST_MODEL(tree_)); ++i) {
        auto *row = gtk_tree_list_model_get_row(tree_, i);
        auto *native = nativeRow(row); const auto &data = *native->data;
        if (!data.pager && visited.insert(data.item.id).second) {
            if (!g_object_get_data(G_OBJECT(row), "diskit-observed")) {
                g_object_set_data(G_OBJECT(row), "diskit-observed", this);
                g_signal_connect(row, "notify::expanded", G_CALLBACK(+[](GObject *object, GParamSpec *, gpointer data) {
                    static_cast<DiskitTreePane *>(data)->expanded(GTK_TREE_LIST_ROW(object));
                }), this);
            }
            const bool expanded = state->expanded.contains(data.item.id) && data.item.hasChildren;
            if (native->children) {
                children.clear();
                if (expanded) {
                    visibleParents_.insert(data.item.id);
                    auto page = pages_.find(data.item.id);
                    if (page != pages_.end()) for (const auto &entry : page->second.rows) children.push_back({entry, false, false, false, false, false, {}});
                    auto path = pathChildren.find(data.item.id);
                    if (path != pathChildren.end() && std::none_of(children.begin(), children.end(), [&](const auto &r) { return r.item.id == path->second.id; }))
                        children.push_back({path->second, false, true, false, false, false, {}});
                    if (page != pages_.end()) {
                        const auto &p = page->second;
                        if (p.next || p.later || p.loading || !p.error.empty()) children.push_back({data.item, true, false, p.next, p.later, p.loading, p.error});
                    }
                }
                reconcile(native->children, children, rows);
            }
            gtk_tree_list_row_set_expanded(row, expanded);
        }
        g_object_unref(row);
    }
    std::erase_if(pages_, [this](const auto &entry) { return !visibleParents_.contains(entry.first); });
    guint selection = GTK_INVALID_LIST_POSITION;
    for (guint i = 0; i < g_list_model_get_n_items(G_LIST_MODEL(tree_)); ++i) if (state->selected && nodeAt(i) == state->selected) { selection = i; break; }
    gtk_single_selection_set_selected(selection_, selection);
    if (selection != GTK_INVALID_LIST_POSITION && scrollNeeded_)
        gtk_column_view_scroll_to(GTK_COLUMN_VIEW(view_), selection, nullptr, GTK_LIST_SCROLL_NONE, nullptr);
    scrollNeeded_ = false;
    const char *metric = T_(workspace_.metric() == "allocated" ? "metric.allocated" : "metric.reported");
    gtk_column_view_column_set_title(sizeColumn_, metric);
    gtk_label_set_text(GTK_LABEL(sortLabels_[2]), metric);
    gtk_accessible_update_property(GTK_ACCESSIBLE(sortButtons_[2]), GTK_ACCESSIBLE_PROPERTY_LABEL, metric, -1);
    for (int i = 0; i < 3; ++i) {
        const int code = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(sortButtons_[i]), "sort"));
        const bool active = state->sort == sortField(code);
        gtk_widget_set_visible(sortArrows_[i], active);
        gtk_image_set_from_icon_name(GTK_IMAGE(sortArrows_[i]), state->ascending ? "pan-up-symbolic" : "pan-down-symbolic");
        gtk_accessible_update_property(GTK_ACCESSIBLE(sortButtons_[i]), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
            active ? T_(state->ascending ? "sort.ascending" : "sort.descending") : "", -1);
    }
    applying_ = false;
}
std::optional<std::uint32_t> DiskitTreePane::nodeAt(guint position) const {
    auto *row = gtk_tree_list_model_get_row(tree_, position);
    if (!row) return {};
    const auto *data = nativeRow(row)->data;
    auto id = data->pager ? std::nullopt : std::optional(data->item.id); g_object_unref(row); return id;
}
void DiskitTreePane::selectionChanged() {
    if (applying_) return;
    if (auto id = nodeAt(gtk_single_selection_get_selected(selection_))) workspace_.command(2, *id);
}
void DiskitTreePane::expanded(GtkTreeListRow *row) {
    if (applying_) return;
    const auto *data = nativeRow(row)->data;
    if (!data->pager && !workspace_.command(gtk_tree_list_row_get_expanded(row) ? 1 : 0, data->item.id)) rebuild();
}
bool DiskitTreePane::pagerAt(guint position) const {
    auto *row = gtk_tree_list_model_get_row(tree_, position);
    if (!row) return false;
    const bool pager = nativeRow(row)->data->pager; g_object_unref(row); return pager;
}
void DiskitTreePane::click(guint position, int presses, GdkModifierType modifiers) {
    // A click on a pager row loads its page; the later presses of that click
    // neither load, select nor open (D13).
    if (presses >= 2 && pagerPress_) return;
    pagerPress_ = pagerAt(position);
    if (pagerPress_) { lastPress_.reset(); activate(position); return; }
    // GTK counts presses by time and distance: a multi-press that now hits
    // another node, or the same one in another scan or root, is a first press.
    const auto node = nodeAt(position);
    const auto &state = workspace_.state();
    const auto press = node && state ? std::optional(std::tuple(*node, state->scan, state->root)) : std::nullopt;
    if (presses >= 2 && press && press == lastPress_) { activate(position); return; }
    lastPress_ = press;
    // With Gather input the window takes a first press as a Gather click (D1).
    const auto item = itemAt(position);
    if (item && gatherClicked && gatherClicked(*item, modifiers, true)) return;
    if (node && state->selected == node && selectedClicked) selectedClicked(*node, modifiers);
    if (node) workspace_.command(7, *node);
}
void DiskitTreePane::activate(guint position) {
    auto *row = gtk_tree_list_model_get_row(tree_, position); if (!row) return;
    const auto data = *nativeRow(row)->data; g_object_unref(row);
    if (!data.pager && opening) opening(data.item.id); // Drops a pending Gather click on it (D1).
    if (data.pager) page(data.item.id, data.next && data.error.empty());
    else if (workspace_.state() && du_frontend_can_open_view(data.item.id, data.item.parent.value_or(0), data.item.parent.has_value(), data.item.kind.c_str(), workspace_.state()->root, false)) workspace_.openView(data.item.id);
}
std::optional<DiskitTreeItem> DiskitTreePane::itemAt(guint position) const {
    auto *row = gtk_tree_list_model_get_row(tree_, position); if (!row) return {};
    const auto &data = *nativeRow(row)->data;
    auto item = data.pager ? std::nullopt : std::optional(data.item);
    g_object_unref(row); return item;
}
void DiskitTreePane::requestDetails(guint position, GtkWidget *anchor, double x, double y, bool retry, bool hover) {
    graphene_point_t point{static_cast<float>(x), static_cast<float>(y)}, inView;
    if (detailsRequested && gtk_widget_compute_point(anchor, view_, &point, &inView))
        detailsRequested(nodeAt(position), view_, inView.x, inView.y, retry, hover);
}
void DiskitTreePane::requestContext(guint position, GtkWidget *anchor, double x, double y) {
    const auto node = nodeAt(position);
    graphene_point_t point{static_cast<float>(x), static_cast<float>(y)}, inView;
    if (node && contextRequested && gtk_widget_compute_point(anchor, view_, &point, &inView))
        contextRequested(*node, view_, inView.x, inView.y);
}
void DiskitTreePane::setup(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer data) {
    int column = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(factory), "column"));
    g_object_set_data(G_OBJECT(item), "column", GINT_TO_POINTER(column));
    g_object_set_data(G_OBJECT(item), "owner", data);
    if (column == 0) {
        auto *expander = gtk_tree_expander_new();
        auto *box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
        auto *icon = gtk_image_new(); gtk_box_append(GTK_BOX(box), icon);
        auto *label = gtk_label_new(nullptr); gtk_label_set_xalign(GTK_LABEL(label), 0);
        gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_MIDDLE);
        gtk_label_set_max_width_chars(GTK_LABEL(label), 32); gtk_widget_set_hexpand(label, TRUE);
        gtk_box_append(GTK_BOX(box), label);
        for (int next = 0; next < 2; ++next) {
            auto *button = gtk_button_new_with_label(T_(next ? "tree.next-page" : "tree.first-page"));
            g_object_set_data(G_OBJECT(button), "next", GINT_TO_POINTER(next));
            g_signal_connect(button, "clicked", G_CALLBACK(+[](GtkButton *button, gpointer userData) {
                auto *item = GTK_LIST_ITEM(userData); auto *row = bound(item); if (!row) return;
                auto *self = static_cast<DiskitTreePane *>(g_object_get_data(G_OBJECT(item), "owner"));
                self->page(row->data->item.id, GPOINTER_TO_INT(g_object_get_data(G_OBJECT(button), "next")) != 0);
            }), item);
            gtk_box_append(GTK_BOX(box), button);
            g_object_set_data(G_OBJECT(item), next ? "next" : "first", button);
        }
        g_object_set_data(G_OBJECT(item), "label", label); g_object_set_data(G_OBJECT(item), "icon", icon);
        gtk_tree_expander_set_child(GTK_TREE_EXPANDER(expander), box);
        gtk_list_item_set_child(item, expander);
    } else if (column == 1) {
        auto *overlay = gtk_overlay_new();
        auto *bar = gtk_progress_bar_new();
        gtk_widget_set_valign(bar, GTK_ALIGN_CENTER);
        gtk_widget_set_opacity(bar, 0.25);
        gtk_overlay_set_child(GTK_OVERLAY(overlay), bar);
        auto *label = gtk_label_new(nullptr);
        gtk_overlay_add_overlay(GTK_OVERLAY(overlay), label);
        g_object_set_data(G_OBJECT(item), "bar", bar);
        g_object_set_data(G_OBJECT(item), "label", label);
        gtk_list_item_set_child(item, overlay);
    } else {
        auto *label = gtk_label_new(nullptr); gtk_label_set_xalign(GTK_LABEL(label), 1);
        gtk_list_item_set_child(item, label);
    }
    g_object_set_data(G_OBJECT(gtk_list_item_get_child(item)), "diskit-list-item", item);
    auto *motion = gtk_event_controller_motion_new();
    g_signal_connect(motion, "motion", G_CALLBACK(+[](GtkEventControllerMotion *, double x, double y, gpointer data) {
        auto *item = GTK_LIST_ITEM(data);
        auto *self = static_cast<DiskitTreePane *>(g_object_get_data(G_OBJECT(item), "owner"));
        self->requestDetails(gtk_list_item_get_position(item), gtk_list_item_get_child(item), x, y, false, true);
    }), item);
    g_signal_connect(motion, "enter", G_CALLBACK(+[](GtkEventControllerMotion *, double x, double y, gpointer data) {
        auto *item = GTK_LIST_ITEM(data);
        auto *self = static_cast<DiskitTreePane *>(g_object_get_data(G_OBJECT(item), "owner"));
        self->requestDetails(gtk_list_item_get_position(item), gtk_list_item_get_child(item), x, y, true, true);
    }), item);
    gtk_widget_add_controller(gtk_list_item_get_child(item), motion);
}
void DiskitTreePane::refresh(GtkListItem *item) {
    auto *row = bound(item); if (!row) return;
    const auto &data = *row->data;
    int column = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(item), "column"));
    auto *child = gtk_list_item_get_child(item);
    if (column == 0) {
        auto *label = GTK_LABEL(g_object_get_data(G_OBJECT(item), "label"));
        auto *icon = GTK_IMAGE(g_object_get_data(G_OBJECT(item), "icon"));
        auto *first = GTK_WIDGET(g_object_get_data(G_OBJECT(item), "first"));
        auto *next = GTK_WIDGET(g_object_get_data(G_OBJECT(item), "next"));
        std::string name = data.pager ? (data.error.empty() ? (data.loading ? T_("tree.loading") : "") : data.error) : data.item.name;
        if (data.outside) name = F_("list.join-dash", {{"first", diskit_isolate(name)}, {"second", T_("tree.outside-page")}});
        gtk_label_set_text(label, name.c_str());

        gtk_widget_set_visible(GTK_WIDGET(icon), !data.pager);
        gtk_image_set_from_icon_name(icon, data.item.kind == "directory" || data.item.kind == "package" ? "folder-symbolic" : "text-x-generic-symbolic");
        gtk_widget_set_visible(first, data.pager && (data.later || !data.error.empty()));
        gtk_widget_set_visible(next, data.pager && data.next && data.error.empty());
        gtk_widget_set_sensitive(first, !data.loading); gtk_widget_set_sensitive(next, !data.loading);
        gtk_button_set_label(GTK_BUTTON(first), T_(data.error.empty() ? "tree.first-page" : "tree.retry"));
        std::string help = data.item.completeness.empty() || data.item.completeness == "complete" ? "" : T_("tree.incomplete");
        gtk_accessible_update_property(GTK_ACCESSIBLE(child), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, help.c_str(), -1);
    } else if (column == 1) {
        gtk_widget_set_visible(child, !data.pager);
        auto *label = GTK_LABEL(g_object_get_data(G_OBJECT(item), "label"));
        gtk_label_set_text(label, percent(data.item).c_str());
        gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(g_object_get_data(G_OBJECT(item), "bar")), std::clamp(data.item.fraction.value_or(0), 0.0, 1.0));
    } else {
        gtk_widget_set_visible(child, !data.pager);
        gtk_label_set_text(GTK_LABEL(child), size(data.item).c_str());
    }
}
void DiskitTreePane::bind(GtkSignalListItemFactory *, GtkListItem *item, gpointer) {
    auto *row = bound(item); if (!row) return;
    if (GPOINTER_TO_INT(g_object_get_data(G_OBJECT(item), "column")) == 0)
        gtk_tree_expander_set_list_row(GTK_TREE_EXPANDER(gtk_list_item_get_child(item)), GTK_TREE_LIST_ROW(gtk_list_item_get_item(item)));
    g_signal_connect(row, "notify::revision", G_CALLBACK(+[](GObject *, GParamSpec *, gpointer data) { refresh(GTK_LIST_ITEM(data)); }), item);
    refresh(item);
}
void DiskitTreePane::unbind(GtkSignalListItemFactory *, GtkListItem *item, gpointer) {
    if (auto *row = bound(item)) g_signal_handlers_disconnect_by_data(row, item);
    if (GPOINTER_TO_INT(g_object_get_data(G_OBJECT(item), "column")) == 0)
        gtk_tree_expander_set_list_row(GTK_TREE_EXPANDER(gtk_list_item_get_child(item)), nullptr);
}
