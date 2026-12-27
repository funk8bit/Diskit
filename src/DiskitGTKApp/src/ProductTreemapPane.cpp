#include "ProductTreemapPane.h"
#include "ProductNeedBin.h"
#include "ProductStrings.h"
#include "ProductWidgetLifetime.h"
#include <algorithm>
#include <cerrno>
#include <cmath>

namespace {
std::string preferencePath() { return std::string(g_get_user_config_dir()) + "/diskit/gtk-treemap.ini"; }
double bounded(double value, double fallback) { return std::isfinite(value) && value >= .2 && value <= .8 ? value : fallback; }
std::string bytes(std::uint64_t value) { char *s = g_format_size(value); std::string result(s); g_free(s); return result; }
void labelPane(GtkWidget *pane, const char *key) {
    gtk_accessible_update_property(GTK_ACCESSIBLE(pane), GTK_ACCESSIBLE_PROPERTY_LABEL, T_(key),
        GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, T_("workspace.resize-help"), -1);
    gtk_paned_set_wide_handle(GTK_PANED(pane), TRUE);
    gtk_paned_set_shrink_start_child(GTK_PANED(pane), TRUE);
    gtk_paned_set_shrink_end_child(GTK_PANED(pane), TRUE);
    gtk_paned_set_resize_start_child(GTK_PANED(pane), TRUE);
    gtk_paned_set_resize_end_child(GTK_PANED(pane), TRUE);
}
bool contains(GtkWidget *parent, GtkWidget *child) { return child && (parent == child || gtk_widget_is_ancestor(child, parent)); }
}
DiskitTreemapPane::DiskitTreemapPane(GtkWidget *tree, GtkWidget *lower) {
    pane_ = gtk_paned_new(GTK_ORIENTATION_VERTICAL); g_object_ref_sink(pane_);
    gtk_widget_set_name(pane_, "diskit-treemap-workspace");
    gtk_widget_set_vexpand(pane_, TRUE);
    labelPane(pane_, "workspace.resize-height");
    gtk_paned_set_shrink_end_child(GTK_PANED(pane_), FALSE);
    // The tabs and the panes above the map keep their own need too.
    gtk_paned_set_shrink_start_child(GTK_PANED(pane_), FALSE);
    auto *top = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    tabs_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_add_css_class(tabs_, "linked");
    treeTab_ = gtk_toggle_button_new_with_label(T_("tree.title"));
    typesTab_ = gtk_toggle_button_new_with_label(T_("workspace.types-title"));
    gtk_toggle_button_set_group(GTK_TOGGLE_BUTTON(typesTab_), GTK_TOGGLE_BUTTON(treeTab_));
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(treeTab_), TRUE);
    for (auto *tab : {treeTab_, typesTab_}) {
        gtk_widget_set_hexpand(tab, TRUE);
        gtk_box_append(GTK_BOX(tabs_), tab);
        g_signal_connect(tab, "toggled", G_CALLBACK(+[](GtkToggleButton *button, gpointer data) {
            if (gtk_toggle_button_get_active(button)) static_cast<DiskitTreemapPane *>(data)->selectPane();
        }), this);
    }
    gtk_box_append(GTK_BOX(top), tabs_); gtk_widget_set_visible(tabs_, FALSE);
    upper_ = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL);
    labelPane(upper_, "workspace.resize-width");
    gtk_widget_set_vexpand(upper_, TRUE);
    treeHost_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_box_append(GTK_BOX(treeHost_), tree);
    gtk_widget_set_vexpand(tree, TRUE);
    types_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    auto *typeMotion = gtk_event_controller_motion_new();
    g_signal_connect(typeMotion, "enter", G_CALLBACK(+[](GtkEventControllerMotion *, double, double, gpointer data) {
        auto *self = static_cast<DiskitTreemapPane *>(data);
        if (self->detailsEntered) self->detailsEntered();
    }), this);
    gtk_widget_add_controller(types_, typeMotion);
    gtk_box_append(GTK_BOX(types_), gtk_label_new(T_("workspace.types-title")));
    scope_ = gtk_label_new(T_("file-type.computing"));
    gtk_label_set_xalign(GTK_LABEL(scope_), 0);
    gtk_label_set_ellipsize(GTK_LABEL(scope_), PANGO_ELLIPSIZE_END);
    gtk_widget_set_margin_start(types_, 6); gtk_widget_set_margin_end(types_, 6);
    gtk_box_append(GTK_BOX(types_), scope_);
    retry_ = gtk_button_new_with_label(T_("workspace.retry"));
    gtk_widget_set_halign(retry_, GTK_ALIGN_START);
    gtk_widget_set_visible(retry_, FALSE);
    gtk_box_append(GTK_BOX(types_), retry_);
    g_signal_connect(retry_, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *self = static_cast<DiskitTreemapPane *>(data);
        if (self->retryRequested) self->retryRequested();
        // The button hides as the summary runs again; keep focus in the pane.
        gtk_widget_grab_focus(self->typesView_);
    }), this);
    auto *legend = gtk_label_new(T_("workspace.type-legend"));
    gtk_label_set_xalign(GTK_LABEL(legend), 0);
    gtk_label_set_ellipsize(GTK_LABEL(legend), PANGO_ELLIPSIZE_END);
    gtk_widget_set_tooltip_text(legend, T_("workspace.type-legend"));
    gtk_box_append(GTK_BOX(types_), legend);
    clear_ = gtk_button_new_with_label(T_("workspace.clear-emphasis"));
    gtk_widget_set_sensitive(clear_, FALSE);
    gtk_box_append(GTK_BOX(types_), clear_);
    g_signal_connect(clear_, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *self = static_cast<DiskitTreemapPane *>(data);
        if (self->emphasisRequested) self->emphasisRequested(std::nullopt);
        gtk_widget_grab_focus(self->typesView_);
    }), this);
    rows_ = gtk_string_list_new(nullptr);
    auto *factory = gtk_signal_list_item_factory_new();
    g_signal_connect(factory, "setup", G_CALLBACK(+[](GtkSignalListItemFactory *, GtkListItem *item, gpointer) {
        auto *box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
        auto *swatch = gtk_drawing_area_new();
        gtk_widget_set_size_request(swatch, 8, 8);
        gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(swatch), +[](GtkDrawingArea *area, cairo_t *cr, int w, int h, gpointer) {
            GdkRGBA color;
            gtk_widget_get_color(GTK_WIDGET(area), &color);
            cairo_set_source_rgba(cr, color.red, color.green, color.blue, color.alpha);
            cairo_rectangle(cr, 0, (h - 8) / 2., w, 8); cairo_fill(cr);
        }, nullptr, nullptr);
        gtk_box_append(GTK_BOX(box), swatch);
        gtk_box_append(GTK_BOX(box), gtk_image_new());
        auto *label = gtk_label_new("");
        gtk_label_set_xalign(GTK_LABEL(label), 0);
        gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_END);
        gtk_widget_set_hexpand(label, TRUE);
        gtk_widget_set_margin_top(box, 6); gtk_widget_set_margin_bottom(box, 6);
        gtk_box_append(GTK_BOX(box), label);
        gtk_list_item_set_child(item, box);
    }), nullptr);
    g_signal_connect(factory, "bind", G_CALLBACK(+[](GtkSignalListItemFactory *, GtkListItem *item, gpointer data) {
        auto *self = static_cast<DiskitTreemapPane *>(data);
        const auto position = gtk_list_item_get_position(item);
        if (!self->summary_ || position >= self->summary_->rows.size()) return;
        const auto &row = self->summary_->rows[position];
        const auto &native = self->appearance(row.type);
        const auto title = native.description.empty() ? diskit_file_type(row.type)
            : F_("list.join-dash", {{"first", diskit_file_type(row.type)}, {"second", native.description}});
        const char *details = gtk_string_object_get_string(GTK_STRING_OBJECT(gtk_list_item_get_item(item)));
        const auto text = title + "\n" + details;
        auto *box = gtk_list_item_get_child(item);
        auto *icon = gtk_widget_get_next_sibling(gtk_widget_get_first_child(box));
        gtk_image_set_from_gicon(GTK_IMAGE(icon), native.icon);
        gtk_label_set_text(GTK_LABEL(gtk_widget_get_last_child(box)), text.c_str());
        gtk_widget_set_tooltip_text(box, (self->typeDescription(row.type) + "\n" + details).c_str());
        gtk_accessible_update_property(GTK_ACCESSIBLE(box), GTK_ACCESSIBLE_PROPERTY_LABEL, text.c_str(), -1);
        // The details round the size; assistive technology also gets it exact.
        char *exact = g_format_size_full(row.bytes, G_FORMAT_SIZE_LONG_FORMAT);
        gtk_accessible_update_property(GTK_ACCESSIBLE(gtk_widget_get_last_child(box)), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, exact, -1);
        g_free(exact);
    }), this);
    selection_ = gtk_single_selection_new(G_LIST_MODEL(rows_));
    gtk_single_selection_set_autoselect(selection_, FALSE);
    gtk_single_selection_set_can_unselect(selection_, TRUE);
    typesView_ = gtk_list_view_new(GTK_SELECTION_MODEL(selection_), factory);
    // GTK single-click activation also selects on hover. Ordinary selection
    // handles one click and keyboard movement; hover must stay local.
    gtk_list_view_set_single_click_activate(GTK_LIST_VIEW(typesView_), FALSE);
    g_signal_connect(selection_, "notify::selected", G_CALLBACK(+[](GObject *, GParamSpec *, gpointer data) {
        auto *self = static_cast<DiskitTreemapPane *>(data);
        const auto position = gtk_single_selection_get_selected(self->selection_);
        if (!self->applying_ && self->summary_ && position < self->summary_->rows.size() && self->emphasisRequested)
            self->emphasisRequested(self->summary_->rows[position].type);
    }), this);
    g_signal_connect(typesView_, "activate", G_CALLBACK(+[](GtkListView *, guint position, gpointer data) {
        auto *self = static_cast<DiskitTreemapPane *>(data);
        if (self->summary_ && position < self->summary_->rows.size() && self->emphasisRequested)
            self->emphasisRequested(self->summary_->rows[position].type);
    }), this);
    auto *keys = gtk_event_controller_key_new();
    g_signal_connect(keys, "key-pressed", G_CALLBACK(+[](GtkEventControllerKey *, guint key, guint, GdkModifierType, gpointer data) -> gboolean {
        auto *self = static_cast<DiskitTreemapPane *>(data);
        if (key != GDK_KEY_Escape || !self->emphasisRequested) return FALSE;
        self->emphasisRequested(std::nullopt); return TRUE;
    }), this);
    gtk_widget_add_controller(typesView_, keys);
    gtk_accessible_update_property(GTK_ACCESSIBLE(typesView_), GTK_ACCESSIBLE_PROPERTY_LABEL, T_("workspace.types-title"), -1);
    auto *scroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), typesView_);
    // The list keeps one row in view and scrolls the rest inside itself.
    auto *typesList = diskit_need_bin_new(scroll, [view = typesView_](GtkOrientation orientation) {
        return orientation == GTK_ORIENTATION_VERTICAL ? diskit_first_row_height(view) : 0;
    });
    gtk_widget_set_vexpand(typesList, TRUE); gtk_box_append(GTK_BOX(types_), typesList);
    for (auto *widget : {treeHost_, types_}) {
        auto *focus = gtk_event_controller_focus_new();
        g_signal_connect(focus, "enter", G_CALLBACK(+[](GtkEventControllerFocus *controller, gpointer data) {
            auto *self = static_cast<DiskitTreemapPane *>(data);
            auto *widget = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(controller));
            gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(widget == self->types_ ? self->typesTab_ : self->treeTab_), TRUE);
        }), this);
        gtk_widget_add_controller(widget, focus);
    }
    gtk_paned_set_start_child(GTK_PANED(upper_), treeHost_);
    gtk_paned_set_end_child(GTK_PANED(upper_), types_);
    // The upper panes state their lists' needs, which the window's minimum
    // holds; each list scrolls inside itself. Their narrowest is one pane at
    // a time (the tabs), so the split states the wider pane's need, not both.
    gtk_box_append(GTK_BOX(top), diskit_need_bin_new(upper_, [upper = upper_](GtkOrientation orientation) {
        int need = 0;
        for (auto *child = gtk_widget_get_first_child(upper); child && orientation == GTK_ORIENTATION_HORIZONTAL;
             child = gtk_widget_get_next_sibling(child)) {
            int minimum = 0;
            gtk_widget_measure(child, orientation, -1, &minimum, nullptr, nullptr, nullptr);
            need = std::max(need, minimum);
        }
        return need;
    }));
    lower_ = lower ? lower : gtk_paned_new(GTK_ORIENTATION_HORIZONTAL);
    gtk_paned_set_start_child(GTK_PANED(pane_), top);
    gtk_paned_set_end_child(GTK_PANED(pane_), lower_);
    gtk_widget_set_visible(top, FALSE);
    // Adapt on frames only after an allocation or splitter change: each paned
    // notifies its position and limits when allocated or dragged.
    adapt_ = std::make_unique<DiskitFrameWatch>(pane_, [this] { return adapt(); });
    for (auto *paned : {pane_, upper_, lower_}) {
        adapt_->armOn(paned, "notify::position");
        adapt_->armOn(paned, "notify::max-position");
    }
    adapt_->armOn(pane_, "map");
    g_signal_connect(pane_, "unmap", G_CALLBACK(+[](GtkWidget *, gpointer data) { static_cast<DiskitTreemapPane *>(data)->save(); }), this);
}
DiskitTreemapPane::~DiskitTreemapPane() {
    // The window has gone: a failed save is reported as a warning only.
    saveFailed = {};
    save(); adapt_.reset();
    emphasisRequested = {}; retryRequested = {}; detailsEntered = {};
    g_signal_handlers_disconnect_by_data(pane_, this);
    // Finalize the subtree now: its handlers are bound to this object.
    diskit_detach_widget(pane_);
    g_object_unref(pane_);
    for (auto &[type, value] : appearances_) g_object_unref(value.icon);
}
void DiskitTreemapPane::setActive(bool active) {
    if (active == active_) return;
    active_ = active;
    if (active && !loaded_) {
        // Read when Treemap first appears, not while the window is built.
        loaded_ = true;
        auto *preferences = g_key_file_new();
        const auto path = preferencePath();
        GError *error = nullptr;
        if (g_key_file_load_from_file(preferences, path.c_str(), G_KEY_FILE_NONE, &error)) {
            heightFraction_ = bounded(g_key_file_get_double(preferences, "Workspace", "upperFraction", nullptr), .45);
            widthFraction_ = bounded(g_key_file_get_double(preferences, "Workspace", "treeFraction", nullptr), .70);
        } else {
            // No file yet is the usual first run; any other failure keeps the
            // default layout and is reported.
            if (!g_error_matches(error, G_FILE_ERROR, G_FILE_ERROR_NOENT)) {
                g_warning("Treemap layout not read from %s: %s", path.c_str(), error->message);
                if (loadFailed) loadFailed(path, error->message);
            }
            g_error_free(error);
        }
        g_key_file_unref(preferences);
    }
    if (active) adapt_->arm();
    gtk_widget_set_visible(gtk_paned_get_start_child(GTK_PANED(pane_)), active);
    if (active) {
        sunburstPosition_ = gtk_paned_get_position(GTK_PANED(lower_));
        sunburstOrientation_ = gtk_orientable_get_orientation(GTK_ORIENTABLE(lower_));
        gtk_orientable_set_orientation(GTK_ORIENTABLE(lower_), GTK_ORIENTATION_HORIZONTAL);
        gtk_paned_set_position(GTK_PANED(lower_), gtk_widget_get_width(pane_) / 2);
        gtk_paned_set_shrink_start_child(GTK_PANED(lower_), TRUE);
        gtk_paned_set_shrink_end_child(GTK_PANED(lower_), FALSE);
        height_ = width_ = 0;
    } else {
        save();
        gtk_orientable_set_orientation(GTK_ORIENTABLE(lower_), sunburstOrientation_);
        gtk_paned_set_position(GTK_PANED(lower_), sunburstPosition_);
        gtk_paned_set_shrink_start_child(GTK_PANED(lower_), FALSE);
        gtk_paned_set_shrink_end_child(GTK_PANED(lower_), FALSE);
    }
}
bool DiskitTreemapPane::save() {
    if (!dirty_) return true;
    auto *key = g_key_file_new();
    g_key_file_set_double(key, "Workspace", "upperFraction", heightFraction_);
    g_key_file_set_double(key, "Workspace", "treeFraction", widthFraction_);
    const auto directory = std::string(g_get_user_config_dir()) + "/diskit";
    std::string path = directory, reason;
    GError *error = nullptr;
    if (g_mkdir_with_parents(directory.c_str(), 0700) != 0) {
        reason = g_strerror(errno);
    } else if (path = preferencePath(); !g_key_file_save_to_file(key, path.c_str(), &error)) {
        reason = error->message;
        g_error_free(error);
    }
    g_key_file_unref(key);
    if (reason.empty()) {
        dirty_ = failureReported_ = false;
        return true;
    }
    // dirty_ stays set, so the next save retries.
    if (!failureReported_) {
        failureReported_ = true;
        g_warning("Treemap layout not saved to %s: %s", path.c_str(), reason.c_str());
        if (saveFailed) saveFailed(path, reason);
    }
    return false;
}
void DiskitTreemapPane::selectPane() {
    if (!upper_) return;
    auto *root = gtk_widget_get_root(pane_);
    auto *focus = root ? gtk_root_get_focus(root) : nullptr;
    const bool types = gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(typesTab_));
    auto *target = types ? typesView_ : treeHost_;
    const bool lost = compact_ && contains(types ? treeHost_ : types_, focus);
    gtk_widget_set_visible(treeHost_, !compact_ || !types);
    gtk_widget_set_visible(types_, !compact_ || types);
    if (lost) gtk_widget_child_focus(target, GTK_DIR_TAB_FORWARD);
}
bool DiskitTreemapPane::adapt() {
    if (!active_) return false;
    const int w = gtk_widget_get_width(pane_), h = gtk_widget_get_height(pane_);
    // Compact tabs apply to the upper panes; the map and optional details stay
    // side by side so operation controls retain useful height.
    gtk_orientable_set_orientation(GTK_ORIENTABLE(lower_), GTK_ORIENTATION_HORIZONTAL);
    if (w <= 0 || h <= 0) return false;
    const int previousHeightPosition = heightPosition_, previousWidthPosition = widthPosition_;
    // Tabs wherever the tree and the types do not both fit side by side at
    // their own minimum widths, with the splitter's handle between them.
    // simplified: GTK measures a hidden pane as nothing, so the need is read
    // while both show and kept while tabbed; a font change while tabbed is
    // read at the next side-by-side frame.
    if (!compact_) {
        sideBySide_ = 0;
        for (auto *child = gtk_widget_get_first_child(upper_); child; child = gtk_widget_get_next_sibling(child)) {
            int minimum = 0;
            gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, nullptr, nullptr, nullptr);
            sideBySide_ += minimum;
        }
    }
    const bool compact = w < sideBySide_;
    const bool changed = compact != compact_;
    if (changed) {
        auto *root = gtk_widget_get_root(pane_);
        auto *focus = root ? gtk_root_get_focus(root) : nullptr;
        if (compact && contains(types_, focus)) gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(typesTab_), TRUE);
        compact_ = compact;
        const bool tabFocus = !compact && contains(tabs_, focus);
        gtk_widget_set_visible(tabs_, compact); selectPane();
        if (tabFocus) gtk_widget_child_focus(gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(typesTab_)) ? typesView_ : treeHost_, GTK_DIR_TAB_FORWARD);
        gtk_paned_set_position(GTK_PANED(lower_), w / 2);
    }
    if (w != width_) gtk_paned_set_position(GTK_PANED(lower_), compact ? w / 2 : w * 2 / 3);
    const int uw = gtk_widget_get_width(upper_);
    int minimumHeight = 0, maximumHeight = h;
    g_object_get(pane_, "min-position", &minimumHeight, "max-position", &maximumHeight, nullptr);
    // GTK allocates the two nested splitters over successive frames. Those
    // allocation changes must never overwrite the user's wide-mode fraction.
    if (changed || w != width_ || h != height_ || uw != upperWidth_ || maximumHeight != maximumHeight_) settlingFrames_ = 3;
    const bool settling = settlingFrames_ > 0;
    const int hp = gtk_paned_get_position(GTK_PANED(pane_));
    if (!settling && hp != heightPosition_) { heightFraction_ = std::clamp(double(hp) / std::max(1, h - 6), .2, .8); dirty_ = true; }
    if (settling || hp != heightPosition_) gtk_paned_set_position(GTK_PANED(pane_), std::clamp(int((h - 6) * heightFraction_), minimumHeight, std::max(minimumHeight, maximumHeight)));
    heightPosition_ = gtk_paned_get_position(GTK_PANED(pane_));
    const int wp = gtk_paned_get_position(GTK_PANED(upper_));
    if (!compact && !settling && wp != widthPosition_) { widthFraction_ = std::clamp(double(wp) / std::max(1, uw - 6), .2, .8); dirty_ = true; }
    if (!compact && (settling || wp != widthPosition_)) {
        // Side by side, each pane keeps its own minimum width.
        int treeMinimum = 0, typesMinimum = 0;
        gtk_widget_measure(treeHost_, GTK_ORIENTATION_HORIZONTAL, -1, &treeMinimum, nullptr, nullptr, nullptr);
        gtk_widget_measure(types_, GTK_ORIENTATION_HORIZONTAL, -1, &typesMinimum, nullptr, nullptr, nullptr);
        const int handle = sideBySide_ - treeMinimum - typesMinimum;
        gtk_paned_set_position(GTK_PANED(upper_), std::clamp(int((uw - 6) * widthFraction_), treeMinimum,
            std::max(treeMinimum, uw - handle - typesMinimum)));
    }
    widthPosition_ = gtk_paned_get_position(GTK_PANED(upper_));
    if (settlingFrames_ > 0) --settlingFrames_;
    const bool resized = w != width_ || h != height_ || uw != upperWidth_ || maximumHeight != maximumHeight_;
    width_ = w; height_ = h; upperWidth_ = uw; maximumHeight_ = maximumHeight;
    return changed || resized || settling || heightPosition_ != previousHeightPosition
        || widthPosition_ != previousWidthPosition;
}
void DiskitTreemapPane::update(const std::optional<DiskitTypeSummary> &summary) {
    if (summary == summary_) return;
    const bool rowsChanged = !summary_ || !summary || summary_->rows != summary->rows;
    summary_ = summary;
    applying_ = true;
    const auto phase = summary ? summary->phase : "loading";
    std::string scope;
    if (phase == "ready") {
        // Sizes isolated and led as F_ does, so each reads number before unit
        // right to left.
        char *text = g_strdup_printf(T_("workspace.types-scope"), diskit_isolate(bytes(summary->fileBytes)).c_str(), diskit_isolate(bytes(summary->hierarchyBytes)).c_str());
        scope = diskit_lead_direction(text); g_free(text);
    } else scope = T_(phase == "empty" ? "file-type.empty" : phase == "failed" ? "file-type.failed" : phase == "unavailable" ? "file-type.unavailable" : "file-type.computing");
    gtk_label_set_text(GTK_LABEL(scope_), scope.c_str()); gtk_widget_set_tooltip_text(scope_, scope.c_str());
    gtk_widget_set_visible(retry_, phase == "failed");
    gtk_widget_set_sensitive(clear_, summary && summary->emphasizedType.has_value());
    if (rowsChanged) {
        std::vector<std::string> labels;
        if (summary) for (const auto &row : summary->rows) {
            char *percent = row.fraction ? g_strdup_printf(T_("file-type.percentage"), *row.fraction * 100) : g_strdup(T_("tree.unavailable"));
            char *details = g_strdup_printf(T_("workspace.type-details"), percent, diskit_isolate(bytes(row.bytes)).c_str(), diskit_count("workspace.files-count", row.count).c_str());
            labels.emplace_back(diskit_lead_direction(details));
            g_free(percent); g_free(details);
        }
        std::vector<const char *> pointers;
        for (const auto &label : labels) pointers.push_back(label.c_str());
        pointers.push_back(nullptr);
        gtk_string_list_splice(rows_, 0, g_list_model_get_n_items(G_LIST_MODEL(rows_)), pointers.data());
    }
    guint selected = GTK_INVALID_LIST_POSITION;
    if (summary && summary->emphasizedType) for (guint i = 0; i < summary->rows.size(); ++i)
        if (summary->rows[i].type == *summary->emphasizedType) { selected = i; break; }
    gtk_single_selection_set_selected(selection_, selected);
    applying_ = false;
}
std::string DiskitTreemapPane::typeDescription(const std::string &type) {
    auto description = appearance(type).description;
    if (description.empty()) description = T_(type == "no type" ? "file-type.description-no-extension" : "file-type.description-file");
    return F_("file-type.label-description", {{"type", diskit_file_type(type)}, {"description", description}});
}
const DiskitTreemapPane::Appearance &DiskitTreemapPane::appearance(const std::string &type) {
    if (const auto found = appearances_.find(type); found != appearances_.end()) return found->second;
    // Extension-only GIO lookup. Never inspect a scanned path or load file contents.
    char *content = type == "no type" ? nullptr : g_content_type_guess(("type." + type).c_str(), nullptr, 0, nullptr);
    const bool known = content && !g_content_type_is_unknown(content);
    char *description = known ? g_content_type_get_description(content) : nullptr;
    GIcon *icon = known ? g_content_type_get_symbolic_icon(content) : nullptr;
    if (!icon) icon = g_themed_icon_new("text-x-generic-symbolic");
    Appearance value{icon, description ? description : ""};
    g_free(content); g_free(description);
    // Bound the native cache even on scans containing many distinct extensions.
    if (appearances_.size() >= 256) { g_object_unref(appearances_.begin()->second.icon); appearances_.erase(appearances_.begin()); }
    return appearances_.emplace(type, std::move(value)).first->second;
}
