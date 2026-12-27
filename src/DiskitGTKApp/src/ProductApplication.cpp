#include "ProductApplication.h"
#include "ProductAccessibleId.h"

#include "DiskitFrontendBridge.h"
#include "ProductFrameWatch.h"
#include "ProductHierarchyChart.h"
#include "ProductLifecycle.h"
#include "ProductNeedBin.h"
#include "ProductTreePane.h"
#include "ProductItemDetails.h"
#include "ProductTreemapPane.h"
#include "ProductVolumeCapacity.h"

#include "ProductStrings.h"
#include <gio/gunixmounts.h>
#include "ProductJson.h"

#include <algorithm>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <sys/stat.h>
#include <system_error>
#include <thread>
#include <utility>
#include <vector>

namespace {

constexpr const char *sunburstIconPath =
    "/io/github/funk8bit/Diskit/icons/sunburst-view.svg";
constexpr const char *treemapIconPath =
    "/io/github/funk8bit/Diskit/icons/treemap-view.svg";

struct DiskitChartArea {
    GtkDrawingArea parentInstance;
};

struct DiskitChartAreaClass {
    GtkDrawingAreaClass parentClass;
};

G_DEFINE_TYPE(DiskitChartArea, diskit_chart_area, GTK_TYPE_DRAWING_AREA)

// The chart states what its own label needs (DiskitHierarchyChart::minimumSize).
void diskit_chart_area_measure(GtkWidget *widget, GtkOrientation orientation, int, int *minimum, int *natural, int *, int *)
{
    const auto *model = static_cast<const DiskitHierarchyChart *>(g_object_get_data(G_OBJECT(widget), "diskit-chart-model"));
    const auto [width, height] = model ? model->minimumSize(gtk_widget_get_pango_context(widget)) : std::pair{0, 0};
    *minimum = *natural = orientation == GTK_ORIENTATION_HORIZONTAL ? width : height;
}

void diskit_chart_area_class_init(DiskitChartAreaClass *chartClass)
{
    GTK_WIDGET_CLASS(chartClass)->measure = diskit_chart_area_measure;
    gtk_widget_class_set_accessible_role(
        GTK_WIDGET_CLASS(chartClass),
        GTK_ACCESSIBLE_ROLE_GROUP
    );
}

void diskit_chart_area_init(DiskitChartArea *)
{
}

GtkWidget *diskit_chart_area_new()
{
    return GTK_WIDGET(g_object_new(diskit_chart_area_get_type(), nullptr));
}

struct RootCheck;
struct ProductFrontend;

// The callback context of one bridge lifetime. Replacing the bridge installs
// a new one, and snapshots still queued from an older lifetime are dropped.
struct BridgeDelivery : std::enable_shared_from_this<BridgeDelivery> {
    explicit BridgeDelivery(ProductFrontend *value) : frontend(value) {}
    ProductFrontend *const frontend;
};

// The item a ranked row or chart press hit, in the scan (its bridge delivery)
// and folder of that press. A repeated press acts on it only while all three
// still match.
struct PressTarget {
    std::uint32_t node = 0;
    std::shared_ptr<BridgeDelivery> scan;
    std::uint32_t focus = 0;
    bool operator==(const PressTarget &) const = default;
};

// What the shown Results rows list: the scan and the folder, sort, list,
// member page and group page they came from.
struct RankedRowsView {
    std::shared_ptr<BridgeDelivery> scan;
    std::uint32_t focus = 0;
    bool ascending = false;
    std::string listMode;
    std::uint32_t aggregate = 0;
    int aggregatePage = 0;
    std::string fileTypeGroup;
    int fileTypePage = 0;
    bool operator==(const RankedRowsView &) const = default;
};

struct ProductFrontend {
    std::shared_ptr<bool> alive = std::make_shared<bool>(true);
    // The scan-root check whose worker has not answered, if any; at most one,
    // and a request made meanwhile is refused. The overview only stops its
    // answer from applying.
    std::shared_ptr<RootCheck> rootCheck;
    GtkApplication *application = nullptr;
    GtkWidget *window = nullptr;
    GtkWidget *stack = nullptr;
    GtkWidget *statusAction = nullptr;
    GtkWidget *statusIcon = nullptr;
    GtkWidget *statusRow = nullptr;
    GtkWidget *statusTitle = nullptr;
    GtkWidget *statusDescription = nullptr;
    GtkWidget *progress = nullptr;
    GtkWidget *summary = nullptr;
    GtkWidget *issues = nullptr;
    GtkWidget *issueCount = nullptr;
    GtkWidget *issuePopover = nullptr;
    GtkWidget *issueList = nullptr;
    GtkWidget *cancel = nullptr;
    GtkWidget *rescan = nullptr;
    GtkWidget *results = nullptr;
    GtkWidget *failure = nullptr;
    GtkWidget *failureDescription = nullptr;
    GtkWidget *resultsPaned = nullptr;
    GtkWidget *resultsOuter = nullptr, *treemapFooter = nullptr, *chartBox = nullptr, *listBox = nullptr, *listHeader = nullptr;
    std::unique_ptr<DiskitTreemapPane> treemapPane;
    bool treemapMounted = false;
    bool sunburstGatherShrinkStart = true, sunburstGatherShrinkEnd = true;
    GtkWidget *chart = nullptr;
    GtkWidget *sunburst = nullptr;
    GtkWidget *treemap = nullptr;
    GtkWidget *modeSwitcher = nullptr;
    GtkWidget *groupingControls = nullptr;
    GtkWidget *hierarchyGrouping = nullptr;
    GtkWidget *fileTypeGrouping = nullptr;
    GtkWidget *sort = nullptr;
    GtkWidget *listMode = nullptr;
    GtkWidget *listStack = nullptr;
    GtkWidget *aggregateControls = nullptr;
    GtkWidget *aggregateClose = nullptr;
    GtkWidget *aggregatePrevious = nullptr;
    GtkWidget *aggregateNext = nullptr;
    GtkWidget *aggregateLabel = nullptr;
    GtkWidget *fileTypeStatus = nullptr;
    GtkWidget *columnView = nullptr;
    GtkWidget *fileTypeView = nullptr;
    GtkWidget *gatherSplit = nullptr;
    std::unique_ptr<DiskitFrameWatch> gatherFit;
    GtkWidget *selectionActions = nullptr;
    GtkWidget *gatherMode = nullptr;
    GtkWidget *gatherPane = nullptr;
    GtkWidget *gatherRows = nullptr;
    GtkWidget *gatherAction = nullptr;
    GtkWidget *gatherRun = nullptr;
    GtkWidget *gatherClear = nullptr;
    GtkWidget *gatherCancel = nullptr;
    GtkWidget *gatherProgress = nullptr;
    GtkWidget *gatherStatus = nullptr;
    GtkWidget *gatherDialog = nullptr;
    // A close during a Gather run waits for the shared run to become idle.
    bool closeAfterOperation = false, closeScheduled = false;
    GMemoryMonitor *memoryMonitor = nullptr;
    bool applyingGatherMode = false;
    std::string gatherRowsSignature, gatherSignatureScratch;
    // The Move chooser's refusal or failure, shown in the Gather status until
    // the next Run.
    std::string gatherNotice;
    GtkWidget *details = nullptr;
    GtkWidget *open = nullptr;
    GtkWidget *reveal = nullptr;
    GtkWidget *revealSecondary = nullptr;
    GtkWidget *breadcrumb = nullptr;
    GtkWidget *breadcrumbScroll = nullptr;
    GtkWidget *back = nullptr;
    GtkWidget *forward = nullptr;
    GtkWidget *parent = nullptr;
    GtkWidget *volumes = nullptr;
    GtkWidget *followLinks = nullptr;
    GtkWidget *crossVolumes = nullptr;
    GtkWidget *overviewVolumes = nullptr;
    GtkWidget *overviewChooser = nullptr;
    GtkWidget *overviewMessage = nullptr;
    GCancellable *overviewQueries = nullptr;
    // Cancels the window's open folder choosers when the window ends.
    GCancellable *folderChoosers = nullptr;
    GtkStringList *rows = nullptr;
    GtkSingleSelection *selection = nullptr;
    GtkStringList *fileTypeRows = nullptr;
    GtkSingleSelection *fileTypeSelection = nullptr;
    DiskitHierarchyChart chartModel;
    DiskitProductOptions options;
    DiskitLifecycle lifecycle;
    GtkWidget *selectionDisclosure = nullptr;
    std::optional<DiskitTreeState> chartContext;
    DiskitTreeWorkspace treeWorkspace;
    std::unique_ptr<DiskitItemDetails> itemDetails;
    GtkWidget *detailAnchor = nullptr; // stable chart or ColumnView, never a recycled cell
    std::optional<std::uint32_t> detailNode;
    double detailX = 0, detailY = 0;
    // A hover's details request, waiting for the hover delay (D14).
    guint hoverDetailsSource = 0;
    std::optional<std::uint32_t> hoverNode;
    GtkWidget *hoverAnchor = nullptr; // stable chart or ColumnView, as detailAnchor
    double hoverX = 0, hoverY = 0;
    bool hoverRetry = false;
    // Where the pointer was when Escape closed the details card: a hover
    // there shows no card until the pointer moves (F3.7, F4.4).
    GtkWidget *dismissedAnchor = nullptr; // stable chart or ColumnView, as detailAnchor
    double dismissedX = 0, dismissedY = 0;
    // The last hover's place: GTK's repeated motion there is no movement.
    GtkWidget *pointerAnchor = nullptr; // stable chart or ColumnView, as detailAnchor
    double pointerX = 0, pointerY = 0;
    // The last motion's place over the details overlay, as the window's
    // capture motion handler saw it; none after a leave.
    std::optional<std::pair<double, double>> overlayPointer;
    std::unique_ptr<DiskitTreePane> treePane;
    void *session = nullptr;
    std::shared_ptr<BridgeDelivery> delivery;
    GFile *authorizedRoot = nullptr;
    std::string rootPath;
    std::uint32_t selectedNode = 0;
    std::uint64_t inspectionRequest = 0;
    // An Open or Reveal failure the status line keeps until the next Open or
    // Reveal, a new scan, rescan, Volumes or a Gather run, as KDE keeps its
    // error; snapshots do not replace it.
    std::string launchFailure;
    std::optional<std::uint32_t> pendingReveal;
    std::optional<std::uint32_t> pendingOpen;
    GtkWidget *itemMenu = nullptr;
    // A tree row's menu is selecting its node; the menu, as it opens, sets
    // the selection's actions and details.
    bool openingItemMenu = false;
    // The tree workspace is taking a snapshot; an announcement of its actions
    // waits for the snapshot's presentation, after updateResults has the new
    // selection.
    bool acceptingSnapshot = false, snapshotActionsChanged = false;
    std::optional<DiskitTreeState> itemMenuContext;
    std::uint32_t itemMenuNode = 0;
    // The item menu waits, unshown, for its item's actions, at most until
    // this source fires.
    guint itemMenuWait = 0;
    unsigned rankedModelReplacements = 0;
    // The Treemap hides Ranked Items: `rows` then keeps its last contents and
    // is rebuilt from the held snapshot when the list shows again.
    bool rankedRowsHeld = false;
    // The view of rows presented during the running scan, if any.
    std::optional<RankedRowsView> rankedRowsView;
    PressTarget rankedLastPress;
    gint64 rankedLastPressMicros = 0;
    PressTarget chartLastPress;
    // A Gather click's toggle, waiting for the double-click interval (D1).
    guint gatherClickSource = 0;
    std::uint32_t gatherClickNode = 0;
    // On a chart: the selection that joins the pending toggle,
    // whether that toggle deselects the item it removes, and the latest
    // Gather click's item, until a plain chart click.
    std::optional<std::uint32_t> gatherClickCompanion;
    bool gatherClickDeselects = false;
    std::optional<std::uint32_t> lastGatherNode;
    // A second click on a selected Results or tree row, unselecting it after
    // the double-click interval unless another press opens it.
    guint deselectClickSource = 0;
    std::uint32_t deselectClickNode = 0;
    std::uint32_t rankedLastActivationNode = 0;
    gint64 rankedLastActivationMicros = 0;
    bool applyingSelection = false;
    bool applyingListMode = false;
    bool applyingFileTypeSelection = false;
    std::string selectedFileType;
    // Held row scratch: a bound row's fields, and the encoded ranked and type
    // rows with their pointers, each refilled in place.
    std::vector<std::string> rowFields, encodedRows, encodedTypeRows;
    std::vector<const char *> rowPointers;
    // presentRankedRows' scratch, refilled per call: each listed item with
    // its shown row's place (its pointers are valid during the call only),
    // and the shown rows' IDs with their places, sorted by ID.
    std::vector<std::pair<guint, const DiskitListItem *>> rankedOrder;
    std::vector<std::pair<std::uint32_t, guint>> shownRows;
    // What the shown ranked rows were made from: the list's version, the
    // coverage (held, refilled in place) and whether rows kept their places.
    struct {
        std::optional<std::uint64_t> listVersion;
        std::vector<std::uint32_t> covered;
        bool keptPlaces = false;
    } rankedRowsInputs;
    // The visualization version the chart's items were last set from.
    std::optional<std::uint64_t> chartItemsVersion;
    // What updateFileTypeChartEmphasis last ran with: the type-grouped graph,
    // a group page, the selected type and the visualization version.
    struct {
        bool ran = false, graph = false, groupPage = false;
        std::string selectedType;
        std::uint64_t itemsVersion = 0;
    } fileTypeEmphasisInputs;
    guint chartFontSerial = 0;
    bool chartComparePending = false; // queueChartDraw's comparison waits for the next frame
    GtkWidget *fileTypeGroupLabel = nullptr;
    GtkWidget *fileTypeAll = nullptr;
    GtkWidget *fileTypePrevious = nullptr;
    GtkWidget *fileTypeNext = nullptr;
    bool applyingGrouping = false;
    bool applyingSort = false;
    // The crumbs' version and the focused node the breadcrumb was built for.
    std::optional<std::pair<std::uint64_t, std::uint32_t>> breadcrumbShown;
    // The file type rows' version the File Types list was filled from.
    std::optional<std::uint64_t> fileTypeRowsVersion;
    bool browsingVolumes = false;
};

struct PendingSnapshot {
    ProductFrontend *frontend;
    std::shared_ptr<bool> alive;
    std::string json;
    std::shared_ptr<BridgeDelivery> delivery; // scan snapshots only
};

void snapshotCallback(void *context, const std::uint8_t *bytes, std::size_t count);
void rescanRequested(GtkButton *, gpointer userData);
void updateSelectionDetails(ProductFrontend *frontend, std::uint32_t id);
void updateTreePresentation(ProductFrontend *frontend);
void publishChartDescription(ProductFrontend *frontend, std::uint32_t selected);
bool rankedRowsDormant(const ProductFrontend *frontend);
void presentRankedRows(ProductFrontend *frontend);
void openRequested(GtkButton *, gpointer);
void updateItemActions(ProductFrontend *frontend);
void updateItemMenu(ProductFrontend *frontend, bool inspect, std::optional<std::uint32_t> looked);
void updateGathered(ProductFrontend *frontend);
void clearLaunchFailure(ProductFrontend *frontend);

// The chart draws again only when an input it paints from changed since its
// last frame: the model's setters report their own changes, and
// the workspace selection, ancestry and type regions, which drawChart sets
// as it paints, are compared with the ones it last painted. The comparison
// runs once per frame, in its update phase before it paints, so
// every change before the frame is drawn in it, however many calls led there.
// simplified: the type regions are compared whole, O(regions) once per frame
// while the map emphasizes a type; upgrade path: compare the types' version
// the last frame painted.
gboolean compareChartInputs(GtkWidget *chart, GdkFrameClock *, gpointer data)
{
    auto *frontend = static_cast<ProductFrontend *>(data);
    frontend->chartComparePending = false;
    static const std::map<std::uint32_t, std::string> noRegions;
    const auto &types = frontend->treeWorkspace.types();
    if (!frontend->chartModel.takeChanged() && frontend->chartModel.paintedWorkspace(frontend->lifecycle.selectedNode(),
            frontend->treeWorkspace.selectionAncestry(), types ? types->regions : noRegions)) return G_SOURCE_REMOVE;
    gtk_widget_queue_draw(chart);
    return G_SOURCE_REMOVE;
}

// Asks the chart's next frame to compare its inputs, once whatever the calls.
void queueChartDraw(ProductFrontend *frontend)
{
    if (!frontend->chart || frontend->chartComparePending) return;
    frontend->chartComparePending = true;
    gtk_widget_add_tick_callback(frontend->chart, compareChartInputs, frontend, nullptr);
}

// `ids` is sorted, as the lifecycle keeps the gathered coverage and item IDs.
bool gatherContains(const std::vector<std::uint32_t> &ids, std::uint32_t id)
{
    return std::binary_search(ids.begin(), ids.end(), id);
}

// Appends a number as an ostream's default formatting writes it: an integer
// in decimal, a double as %g with 6 significant digits.
template<class Number> void appendNumber(std::string &text, Number value)
{
    char digits[32];
    std::to_chars_result result;
    if constexpr (std::is_floating_point_v<Number>) result = std::to_chars(digits, digits + sizeof digits, value, std::chars_format::general, 6);
    else result = std::to_chars(digits, digits + sizeof digits, value);
    text.append(digits, result.ptr);
}

std::uint32_t itemActions(ProductFrontend *frontend, std::uint32_t id)
{
    const auto &actions = frontend->treeWorkspace.actions();
    if (frontend->treeWorkspace.enabled() && actions && actions->node == id) return actions->flags;
    const auto &gathered = frontend->lifecycle.gathered();
    const bool exact = gatherContains(gathered.itemIDs, id);
    auto flags = [&](const auto &item) {
        const auto value = du_frontend_item_actions_with_coverage(id, item.kind.c_str(), item.aggregate,
            gathered.running, exact, gatherContains(gathered.covered, id));
        // Projected metadata already establishes inspection eligibility. Gather
        // waits for retained ancestry, which can extend above the displayed root.
        return frontend->treeWorkspace.enabled() && frontend->session ? value & DU_ITEM_INSPECT : value;
    };
    if (const auto *row = frontend->lifecycle.listItem(id)) return flags(*row);
    const auto *item = frontend->chartModel.item(id);
    return item ? flags(*item) : 0;
}

bool eligibleGatherNode(ProductFrontend *frontend, std::uint32_t id)
{
    return frontend->session && (itemActions(frontend, id) & DU_ITEM_GATHER);
}

// `kind` is a tree row's own kind: the row can lie outside the chart and list.
bool gatherCandidate(ProductFrontend *frontend, std::uint32_t id, const char *kind = nullptr)
{
    if (!frontend->session) return false;
    if (!eligibleGatherNode(frontend, id)) {
        // A click can precede the selected-row reply. Shared toggle resolves
        // retained ancestry/coverage before modifying the collection.
        const auto *item = frontend->chartModel.item(id);
        bool candidate = item && (du_frontend_item_actions(id, item->kind.c_str(), item->aggregate,
            frontend->lifecycle.gathered().running) & DU_ITEM_GATHER);
        if (const auto *row = frontend->lifecycle.listItem(id))
            candidate |= (du_frontend_item_actions(id, row->kind.c_str(), row->aggregate,
                frontend->lifecycle.gathered().running) & DU_ITEM_GATHER) != 0;
        if (kind) candidate |= (du_frontend_item_actions(id, kind, false, frontend->lifecycle.gathered().running) & DU_ITEM_GATHER) != 0;
        if (!candidate) return false;
    }
    return true;
}

// Drops the toggle a Gather click left pending (D1), or only one on node, and
// any unselecting a row click left pending, which every caller supersedes.
void cancelGatherClick(ProductFrontend *frontend, std::optional<std::uint32_t> node = std::nullopt)
{
    if (!node || frontend->gatherClickNode == *node) g_clear_handle_id(&frontend->gatherClickSource, g_source_remove);
    g_clear_handle_id(&frontend->deselectClickSource, g_source_remove);
}

bool gatherRequested(ProductFrontend *frontend, std::uint32_t id)
{
    if (!gatherCandidate(frontend, id)) return false;
    // A toggle at once supersedes a pending Gather click on the same item.
    cancelGatherClick(frontend, id);
    du_frontend_gather_toggle(frontend->session, id);
    return true;
}

// A click is a Gather click in Gather Items mode or with Ctrl; Shift does not gather.
bool gatheringWithModifiers(ProductFrontend *frontend, GdkModifierType modifiers)
{
    return gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(frontend->gatherMode))
        || (modifiers & GDK_CONTROL_MASK) != 0;
}

struct GatherPromptContext {
    ProductFrontend *frontend;
    std::uint64_t id;
    GtkWidget *applyAll;
};

void finishGatherPrompt(GtkWindow *window, const char *choice)
{
    auto *context = static_cast<GatherPromptContext *>(g_object_get_data(G_OBJECT(window), "diskit-gather-prompt"));
    if (context == nullptr) return;
    auto *frontend = context->frontend;
    if (frontend->session != nullptr) {
        du_frontend_gather_decide(frontend->session, context->id, choice,
            gtk_check_button_get_active(GTK_CHECK_BUTTON(context->applyAll)));
    }
    frontend->gatherDialog = nullptr;
    gtk_window_destroy(window);
}

void showGatherPrompt(ProductFrontend *frontend)
{
    const auto &state = frontend->lifecycle.gathered();
    if (frontend->gatherDialog != nullptr) {
        const auto *shown = static_cast<GatherPromptContext *>(g_object_get_data(G_OBJECT(frontend->gatherDialog), "diskit-gather-prompt"));
        if (state.promptID != 0 && shown != nullptr && shown->id == state.promptID) return;
        // No prompt, or a newer one: the core resolved the shown prompt, which closes unanswered (D18).
        gtk_window_destroy(GTK_WINDOW(frontend->gatherDialog));
        frontend->gatherDialog = nullptr;
    }
    if (state.promptID == 0) return;
    GtkWidget *window = gtk_window_new();
    frontend->gatherDialog = window;
    gtk_window_set_title(GTK_WINDOW(window), state.promptKind == "delete" ? T_("gathered.confirm-delete.title") : T_("gathered.collision.title"));
    gtk_window_set_transient_for(GTK_WINDOW(window), GTK_WINDOW(frontend->window));
    gtk_window_set_modal(GTK_WINDOW(window), TRUE);
    gtk_window_set_destroy_with_parent(GTK_WINDOW(window), TRUE);
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    for (auto setMargin : {gtk_widget_set_margin_top, gtk_widget_set_margin_bottom,
                           gtk_widget_set_margin_start, gtk_widget_set_margin_end}) setMargin(box, 18);
    std::string text = state.promptKind == "delete"
        ? F_("gathered.confirm-delete.body", {{"name", state.promptName}})
        : F_("gathered.collision.body", {{"name", state.promptName}});
    if (state.promptDirectory && state.promptKind == "delete") text += T_("gathered.confirm-delete.directory");
    if (state.promptKind == "collision" && !state.replacementAllowed) text += T_("gathered.collision.no-replace");
    GtkWidget *label = gtk_label_new(text.c_str());
    gtk_label_set_wrap(GTK_LABEL(label), TRUE);
    gtk_label_set_xalign(GTK_LABEL(label), 0);
    gtk_box_append(GTK_BOX(box), label);
    GtkWidget *applyAll = gtk_check_button_new_with_label(T_("gathered.apply-all"));
    gtk_box_append(GTK_BOX(box), applyAll);
    auto *context = new GatherPromptContext{frontend, state.promptID, applyAll};
    g_object_set_data_full(G_OBJECT(window), "diskit-gather-prompt", context,
        +[](gpointer data) { delete static_cast<GatherPromptContext *>(data); });
    GtkWidget *buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_widget_set_halign(buttons, GTK_ALIGN_END);
    auto add = [&](const char *title, const char *choice, bool destructive = false) {
        GtkWidget *button = gtk_button_new_with_label(title);
        g_object_set_data(G_OBJECT(button), "diskit-choice", const_cast<char *>(choice));
        if (destructive) gtk_widget_add_css_class(button, "destructive-action");
        g_signal_connect(button, "clicked", G_CALLBACK(+[](GtkButton *button, gpointer data) {
            finishGatherPrompt(GTK_WINDOW(data), static_cast<const char *>(g_object_get_data(G_OBJECT(button), "diskit-choice")));
        }), window);
        gtk_box_append(GTK_BOX(buttons), button);
        return button;
    };
    GtkWidget *cancel = add(T_("action.cancel"), "cancel");
    add(T_("action.skip"), "skip");
    if (state.promptKind == "delete") add(T_("action.delete"), "delete", true);
    else {
        if (state.replacementAllowed) add(T_("action.replace"), "replace", true);
        add(T_("action.keep-both"), "keepBoth");
    }
    gtk_box_append(GTK_BOX(box), buttons);
    gtk_window_set_child(GTK_WINDOW(window), box);
    g_signal_connect(window, "close-request", G_CALLBACK(+[](GtkWindow *window, gpointer) -> gboolean {
        finishGatherPrompt(window, "cancel");
        return TRUE;
    }), nullptr);
    // Cancel is the default button (D18): Return cancels unless a focus move put
    // a control that takes Return itself in focus, and Escape cancels from any focus.
    gtk_window_set_default_widget(GTK_WINDOW(window), cancel);
    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(+[](GtkEventControllerKey *, guint key, guint, GdkModifierType, gpointer data) -> gboolean {
        if (key != GDK_KEY_Escape) return FALSE;
        finishGatherPrompt(GTK_WINDOW(data), "cancel");
        return TRUE;
    }), window);
    gtk_widget_add_controller(window, keys);
    gtk_window_present(GTK_WINDOW(window));
    gtk_widget_grab_focus(cancel);
}

// One open folder chooser: the window it was opened for and that window's
// lifetime token, so an answer after the window has ended touches nothing.
struct FolderChooserRequest {
    ProductFrontend *frontend;
    std::shared_ptr<bool> alive;
};

// Opens the folder chooser for the window; the window's end cancels it.
void openFolderChooser(ProductFrontend *frontend, GtkFileDialog *dialog, GAsyncReadyCallback callback)
{
    if (frontend->folderChoosers == nullptr) frontend->folderChoosers = g_cancellable_new();
    gtk_file_dialog_select_folder(dialog, GTK_WINDOW(frontend->window), frontend->folderChoosers, callback,
        new FolderChooserRequest{frontend, frontend->alive});
}

// Dismissal is the user's choice and stays quiet; any other failure is shown.
std::optional<std::string> folderChooserFailure(const GError *error)
{
    if (error == nullptr || g_error_matches(error, GTK_DIALOG_ERROR, GTK_DIALOG_ERROR_DISMISSED)) return std::nullopt;
    return F_("chooser.failed", {{"reason", error->message}});
}

void showGatherNotice(ProductFrontend *frontend, std::string message)
{
    frontend->gatherNotice = std::move(message);
    updateGathered(frontend);
}

// The Move destination: a local folder is dispatched; a failure or a folder
// without a local path is shown in the Gather status and nothing is dispatched.
void moveDestinationChosen(GObject *source, GAsyncResult *result, gpointer data)
{
    std::unique_ptr<FolderChooserRequest> request(static_cast<FolderChooserRequest *>(data));
    GError *error = nullptr;
    GFile *folder = gtk_file_dialog_select_folder_finish(GTK_FILE_DIALOG(source), result, &error);
    char *path = folder != nullptr ? g_file_get_path(folder) : nullptr;
    // After the window has ended, the folder is released unused.
    if (*request->alive) {
        auto *frontend = request->frontend;
        if (path != nullptr) {
            if (frontend->session != nullptr) du_frontend_gather_run(frontend->session, "move", path);
        } else if (folder != nullptr) {
            showGatherNotice(frontend, T_("gathered.destination.not-local"));
        } else if (auto failure = folderChooserFailure(error)) {
            showGatherNotice(frontend, *failure);
        }
    }
    g_free(path);
    g_clear_object(&folder);
    g_clear_error(&error);
}

void runGathered(GtkButton *, gpointer data)
{
    auto *frontend = static_cast<ProductFrontend *>(data);
    if (!frontend->lifecycle.gathered().canRun || frontend->session == nullptr) return;
    // A run supersedes a pending Gather click, as on KDE, and an Open or
    // Reveal on its way, whose launch failure would replace the cleared one.
    cancelGatherClick(frontend);
    ++frontend->inspectionRequest;
    frontend->pendingReveal.reset(); frontend->pendingOpen.reset();
    clearLaunchFailure(frontend);
    if (!frontend->gatherNotice.empty()) showGatherNotice(frontend, {});
    const guint action = gtk_drop_down_get_selected(GTK_DROP_DOWN(frontend->gatherAction));
    if (action != 0) {
        du_frontend_gather_run(frontend->session, action == 1 ? "trash" : "delete", nullptr);
        return;
    }
    GtkFileDialog *dialog = gtk_file_dialog_new();
    gtk_file_dialog_set_title(dialog, T_("gathered.destination.title"));
    openFolderChooser(frontend, dialog, moveDestinationChosen);
    g_object_unref(dialog);
}

// Delete removes the current gathered row when no Gather run is in progress (D17).
bool removeCurrentGathered(ProductFrontend *frontend)
{
    auto *row = gtk_list_box_get_selected_row(GTK_LIST_BOX(frontend->gatherRows));
    if (row == nullptr || frontend->session == nullptr || frontend->lifecycle.gathered().running) return false;
    const auto id = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(row), "diskit-gather-id"));
    cancelGatherClick(frontend, id);
    du_frontend_gather_remove(frontend->session, id);
    return true;
}

GtkWidget *makeGatheredPane(ProductFrontend *frontend)
{
    GtkWidget *pane = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    frontend->gatherPane = pane;
    gtk_widget_set_name(pane, "diskit-gathered-pane");
    GtkWidget *header = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    GtkWidget *title = gtk_label_new(T_("gathered.title"));
    gtk_widget_add_css_class(title, "heading");
    gtk_widget_set_hexpand(title, TRUE);
    gtk_label_set_xalign(GTK_LABEL(title), 0);
    gtk_box_append(GTK_BOX(header), title);
    frontend->gatherClear = gtk_button_new_with_label(T_("gathered.clear"));
    g_signal_connect(frontend->gatherClear, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *frontend = static_cast<ProductFrontend *>(data);
        cancelGatherClick(frontend);
        if (frontend->session != nullptr) du_frontend_gather_clear(frontend->session);
    }), frontend);
    gtk_box_append(GTK_BOX(header), frontend->gatherClear);
    gtk_box_append(GTK_BOX(pane), header);
    GtkWidget *scroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_widget_set_vexpand(scroll, TRUE);
    // Its natural height is all its rows, which fitGatheredPane gives it.
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(scroll), TRUE);
    // Rows take a native single selection: a click or the arrows make a row
    // current (D17).
    frontend->gatherRows = gtk_list_box_new();
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(frontend->gatherRows), GTK_SELECTION_SINGLE);
    auto *keys = gtk_event_controller_key_new();
    g_signal_connect(keys, "key-pressed", G_CALLBACK(+[](GtkEventControllerKey *, guint key, guint, GdkModifierType, gpointer data) -> gboolean {
        return (key == GDK_KEY_Delete || key == GDK_KEY_KP_Delete) && removeCurrentGathered(static_cast<ProductFrontend *>(data));
    }), frontend);
    gtk_widget_add_controller(frontend->gatherRows, keys);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), frontend->gatherRows);
    gtk_box_append(GTK_BOX(pane), diskit_need_bin_new(scroll, [rows = frontend->gatherRows](GtkOrientation orientation) {
        return orientation == GTK_ORIENTATION_VERTICAL ? diskit_first_row_height(rows) : 0;
    }));
    GtkWidget *actions = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    const char *names[] = {T_("gathered.move"), T_("gathered.trash"), T_("gathered.delete"), nullptr};
    frontend->gatherAction = gtk_drop_down_new_from_strings(names);
    gtk_widget_set_hexpand(frontend->gatherAction, TRUE);
    gtk_accessible_update_property(GTK_ACCESSIBLE(frontend->gatherAction), GTK_ACCESSIBLE_PROPERTY_LABEL, T_("gathered.action.accessible"), -1);
    gtk_box_append(GTK_BOX(actions), frontend->gatherAction);
    frontend->gatherRun = gtk_button_new_with_label(T_("gathered.run"));
    gtk_widget_set_tooltip_text(frontend->gatherRun, T_("gathered.run.help"));
    g_signal_connect(frontend->gatherRun, "clicked", G_CALLBACK(runGathered), frontend);
    gtk_box_append(GTK_BOX(actions), frontend->gatherRun);
    frontend->gatherCancel = gtk_button_new_with_label(T_("gathered.cancel"));
    g_signal_connect(frontend->gatherCancel, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *frontend = static_cast<ProductFrontend *>(data);
        if (frontend->session != nullptr) du_frontend_gather_cancel(frontend->session);
    }), frontend);
    gtk_box_append(GTK_BOX(actions), frontend->gatherCancel);
    gtk_box_append(GTK_BOX(pane), actions);
    frontend->gatherProgress = gtk_progress_bar_new();
    gtk_box_append(GTK_BOX(pane), frontend->gatherProgress);
    frontend->gatherStatus = gtk_label_new("");
    gtk_label_set_wrap(GTK_LABEL(frontend->gatherStatus), TRUE);
    gtk_label_set_xalign(GTK_LABEL(frontend->gatherStatus), 0);
    gtk_box_append(GTK_BOX(pane), frontend->gatherStatus);
    gtk_widget_set_visible(pane, FALSE);
    return pane;
}

// The Gathered pane takes the height its rows need, as far as the list above
// keeps its own minimum: until a position is set, the split gives the pane
// only its minimum, one row. The pane's height and the split's
// position are read together, from the last frame both panes were laid out
// in. A divider drag holds until the rows or the status line change.
bool fitGatheredPane(ProductFrontend *f)
{
    graphene_rect_t pane;
    if (!gtk_widget_get_mapped(f->gatherPane) || !gtk_widget_should_layout(f->listStack)
        || !gtk_widget_compute_bounds(f->gatherPane, f->gatherPane, &pane)) return false;
    if (gtk_widget_get_height(f->gatherPane) <= 0) return true; // Shown, not yet laid out.
    int need = 0, minimum = 0, maximum = 0;
    gtk_widget_measure(f->gatherPane, GTK_ORIENTATION_VERTICAL, gtk_widget_get_width(f->gatherSplit), nullptr, &need, nullptr, nullptr);
    g_object_get(f->gatherSplit, "min-position", &minimum, "max-position", &maximum, nullptr);
    auto *split = GTK_PANED(f->gatherSplit);
    const int position = gtk_paned_get_position(split);
    const int fitted = std::clamp(position + static_cast<int>(std::lround(pane.size.height)) - need, minimum, std::max(minimum, maximum));
    if (fitted == position) return false;
    gtk_paned_set_position(split, fitted);
    return true;
}

// Closes a window whose close waited for a Gather run, once the shared run,
// including staging cleanup, is idle.
void finishDeferredClose(ProductFrontend *frontend)
{
    if (!frontend->closeAfterOperation || frontend->closeScheduled
        || du_frontend_gather_running(frontend->session)) return;
    frontend->closeScheduled = true;
    auto *request = new std::pair<ProductFrontend *, std::shared_ptr<bool>>(frontend, frontend->alive);
    g_idle_add_full(G_PRIORITY_DEFAULT, +[](gpointer data) -> gboolean {
        auto *request = static_cast<std::pair<ProductFrontend *, std::shared_ptr<bool>> *>(data);
        if (*request->second) gtk_window_close(GTK_WINDOW(request->first->window));
        return G_SOURCE_REMOVE;
    }, request, +[](gpointer data) { delete static_cast<std::pair<ProductFrontend *, std::shared_ptr<bool>> *>(data); });
}

void updateGathered(ProductFrontend *frontend)
{
    if (frontend->gatherPane == nullptr) return;
    updateTreePresentation(frontend);
    const auto &state = frontend->lifecycle.gathered();
    frontend->applyingGatherMode = true;
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(frontend->gatherMode), state.mode);
    frontend->applyingGatherMode = false;
    // Gather Items needs a scan's results on screen and no Gather run (D19).
    const auto &lifecycle = frontend->lifecycle;
    const bool results = !frontend->browsingVolumes && lifecycle.state() != "idle" && !lifecycle.isSuccessfulEmpty()
        && (!lifecycle.visualization().empty() || !lifecycle.list().empty());
    gtk_widget_set_sensitive(frontend->gatherMode, results && !state.running && frontend->session != nullptr);
    gtk_widget_set_visible(frontend->gatherPane, !state.items.empty() || !state.error.empty());
    gtk_widget_set_sensitive(frontend->gatherRun, state.canRun);
    gtk_widget_set_sensitive(frontend->gatherAction, !state.running);
    gtk_widget_set_sensitive(frontend->gatherClear, !state.running);
    gtk_widget_set_visible(frontend->gatherCancel, state.running);
    gtk_widget_set_visible(frontend->gatherProgress, state.running);
    gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(frontend->gatherProgress),
        state.total == 0 ? 0 : std::min(1.0, static_cast<double>(state.completed) / state.total));
    std::string status = !state.running && !frontend->gatherNotice.empty() ? frontend->gatherNotice : state.error;
    if (status.empty() && frontend->closeAfterOperation) status = T_("status.cancelling");
    if (status.empty() && state.running) status = F_("gathered.processing", {{"completed", diskit_integer(state.completed)}, {"total", diskit_integer(state.total)}});
    else if (status.empty() && frontend->lifecycle.stale()) status = T_("gathered.stale");
    else if (status.empty() && frontend->lifecycle.state() != "complete" && frontend->lifecycle.state() != "stale") status = T_("gathered.requires-completion");
    gtk_label_set_text(GTK_LABEL(frontend->gatherStatus), status.c_str());
    gtk_widget_set_visible(frontend->gatherStatus, !status.empty());
    // Preserve keyboard focus when unrelated snapshots leave rows unchanged.
    auto &signature = frontend->gatherSignatureScratch;
    signature.clear();
    for (const auto &item : state.items) {
        appendNumber(signature, item.id); signature += '\n';
        signature += item.status; signature += '\n'; signature += item.message; signature += '\n';
    }
    signature += state.running ? '1' : '0';
    if (signature != frontend->gatherRowsSignature) {
        frontend->gatherRowsSignature = signature;
        // The current row survives the rebuild by identity, and keyboard focus
        // stays in the list, at the same place when its row went (D17).
        auto *list = GTK_LIST_BOX(frontend->gatherRows);
        auto *current = gtk_list_box_get_selected_row(list);
        const auto currentID = current ? std::optional(GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(current), "diskit-gather-id"))) : std::nullopt;
        auto *root = gtk_widget_get_root(frontend->gatherRows);
        auto *focus = root ? gtk_root_get_focus(root) : nullptr;
        auto *focusRow = focus && gtk_widget_is_ancestor(focus, frontend->gatherRows) ? gtk_widget_get_ancestor(focus, GTK_TYPE_LIST_BOX_ROW) : nullptr;
        const int focusIndex = focusRow ? gtk_list_box_row_get_index(GTK_LIST_BOX_ROW(focusRow)) : -1;
        while (GtkWidget *child = gtk_widget_get_first_child(frontend->gatherRows)) gtk_list_box_remove(list, child);
        for (const auto &item : state.items) {
            GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
            gtk_widget_add_css_class(row, "diskit-gathered-row");
            char *size = g_format_size(item.bytes);
            std::string text = F_("gathered.row", {{"name", item.name}, {"size", size}, {"path", item.relativeParentPath}});
            g_free(size);
            if (!item.message.empty()) text += "\n" + F_("gathered.outcome", {{"status", diskit_item_status(item.status)}, {"message", item.message}});
            GtkWidget *label = gtk_label_new(text.c_str());
            gtk_label_set_xalign(GTK_LABEL(label), 0);
            gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_MIDDLE);
            gtk_widget_set_hexpand(label, TRUE);
            gtk_widget_set_tooltip_text(label, text.c_str());
            gtk_box_append(GTK_BOX(row), label);
            GtkWidget *remove = gtk_button_new_from_icon_name("list-remove-symbolic");
            std::string name = F_("gathered.remove.accessible", {{"name", item.name}});
            gtk_accessible_update_property(GTK_ACCESSIBLE(remove), GTK_ACCESSIBLE_PROPERTY_LABEL, name.c_str(), -1);
            gtk_widget_set_sensitive(remove, !state.running);
            g_object_set_data(G_OBJECT(remove), "diskit-gather-id", GUINT_TO_POINTER(item.id));
            g_signal_connect(remove, "clicked", G_CALLBACK(+[](GtkButton *button, gpointer data) {
                auto *frontend = static_cast<ProductFrontend *>(data);
                const auto id = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(button), "diskit-gather-id"));
                cancelGatherClick(frontend, id);
                if (frontend->session != nullptr) du_frontend_gather_remove(frontend->session, id);
            }), frontend);
            gtk_box_append(GTK_BOX(row), remove);
            gtk_list_box_append(list, row);
            auto *listRow = gtk_widget_get_parent(row);
            g_object_set_data(G_OBJECT(listRow), "diskit-gather-id", GUINT_TO_POINTER(item.id));
            if (currentID == item.id) gtk_list_box_select_row(list, GTK_LIST_BOX_ROW(listRow));
        }
        if (focusIndex >= 0) {
            auto *row = gtk_list_box_get_selected_row(list);
            if (row == nullptr) row = gtk_list_box_get_row_at_index(list, std::min(focusIndex, static_cast<int>(state.items.size()) - 1));
            if (row != nullptr) gtk_widget_grab_focus(GTK_WIDGET(row));
        }
        if (frontend->gatherFit) frontend->gatherFit->arm();
    }
    frontend->chartModel.setGathered(state);
    queueChartDraw(frontend);
    gtk_widget_set_sensitive(frontend->volumes, frontend->lifecycle.isTerminal() && !state.running);
    gtk_widget_set_sensitive(frontend->rescan, frontend->lifecycle.capabilities().canRescan);
    if (state.running) gtk_widget_set_sensitive(frontend->statusAction, FALSE);
    showGatherPrompt(frontend);
    finishDeferredClose(frontend);
}

// Window lifetime only: cancellation and completion remain shared decisions.
// Closing during Move, Trash or Delete cancels and waits, so a partial stage is
// cleaned up and the outcome is shown before the window goes.
gboolean windowCloseRequested(GtkWindow *, gpointer data)
{
    auto *frontend = static_cast<ProductFrontend *>(data);
    if (!du_frontend_gather_running(frontend->session)) return FALSE;
    if (!frontend->closeAfterOperation) {
        frontend->closeAfterOperation = true;
        du_frontend_gather_cancel(frontend->session);
    }
    updateGathered(frontend);
    return TRUE;
}

// From here on, queued snapshots, replies and row callbacks must not reach the
// window's widgets, some of which may already be finalized.
void endWindowLifetime(ProductFrontend *frontend)
{
    *frontend->alive = false;
    g_clear_handle_id(&frontend->hoverDetailsSource, g_source_remove);
    g_clear_handle_id(&frontend->itemMenuWait, g_source_remove);
    cancelGatherClick(frontend);
    // A chooser answer that still arrives finds the window ended.
    if (frontend->folderChoosers != nullptr) g_cancellable_cancel(frontend->folderChoosers);
    frontend->gatherDialog = nullptr; // Destroyed with its parent window.
    frontend->gatherFit.reset(); // Its references would keep the Results subtree past its pane.
    auto &workspace = frontend->treeWorkspace;
    workspace.presentationChanged = {}; workspace.actionsChanged = {}; workspace.detailsChanged = {};
    workspace.selectionChanging = {}; workspace.selectionRequested = {};
    if (frontend->treePane) { frontend->treePane->contextRequested = {}; frontend->treePane->detailsRequested = {}; frontend->treePane->gatherClicked = {}; frontend->treePane->selectedClicked = {}; frontend->treePane->opening = {}; }
    if (frontend->treemapPane) { frontend->treemapPane->emphasisRequested = {}; frontend->treemapPane->detailsEntered = {}; frontend->treemapPane->saveFailed = {}; frontend->treemapPane->loadFailed = {}; }
}

// GTK removes the window from the application before disposing it; its own
// `destroy` arrives only after the children are gone.
void windowRemoved(GtkApplication *, GtkWindow *window, gpointer data)
{
    auto *frontend = static_cast<ProductFrontend *>(data);
    if (GTK_WIDGET(window) == frontend->window) endWindowLifetime(frontend);
}

bool ensureScannerSession(ProductFrontend *frontend)
{
    if (frontend->session != nullptr) return true;
    frontend->delivery = std::make_shared<BridgeDelivery>(frontend);
    frontend->session = du_frontend_create(snapshotCallback, frontend->delivery.get());
    frontend->treeWorkspace.attach(frontend->session);
    return frontend->session != nullptr;
}

// Every scan start begins a new bridge lifetime, as Volumes does: snapshots
// of the previous scan already queued carry the old delivery, so
// acceptPending drops them whatever their revision. The shared
// reset keeps the session's preferences. A running Gather keeps its session,
// whose start would be refused, so no start is made.
bool beginScannerLifetime(ProductFrontend *frontend)
{
    if (frontend->session == nullptr) return ensureScannerSession(frontend);
    if (du_frontend_gather_running(frontend->session)) return false;
    cancelGatherClick(frontend); // Its item belongs to the old scan.
    frontend->lastGatherNode.reset();
    // So do an Open or Reveal on its way and its launch's failure.
    ++frontend->inspectionRequest;
    frontend->pendingReveal.reset(); frontend->pendingOpen.reset();
    void *previous = std::exchange(frontend->session, nullptr);
    // The bridge needs the old contexts until the replacement returns.
    const auto previousDelivery = std::exchange(frontend->delivery,
        std::make_shared<BridgeDelivery>(frontend));
    const auto previousTreeDelivery = frontend->treeWorkspace.attach(nullptr);
    frontend->session = du_frontend_create_replacing(previous, snapshotCallback, frontend->delivery.get());
    frontend->treeWorkspace.attach(frontend->session);
    return true;
}

// A settings row: its title over its help text, and its switch at the end.
GtkWidget *makeSwitchRow(const char *title, const char *help, GtkWidget *control)
{
    GtkWidget *texts = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(texts, TRUE);
    gtk_widget_set_valign(texts, GTK_ALIGN_CENTER);
    for (const char *text : {title, help}) {
        GtkWidget *label = gtk_label_new(text);
        gtk_label_set_xalign(GTK_LABEL(label), 0.0F);
        gtk_label_set_wrap(GTK_LABEL(label), TRUE);
        if (text == help) gtk_widget_add_css_class(label, "dim-label");
        gtk_box_append(GTK_BOX(texts), label);
    }
    gtk_widget_set_valign(control, GTK_ALIGN_CENTER);
    GtkWidget *content = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_add_css_class(content, "diskit-switch-row");
    gtk_box_append(GTK_BOX(content), texts);
    gtk_box_append(GTK_BOX(content), control);
    GtkWidget *row = gtk_list_box_row_new();
    gtk_list_box_row_set_child(GTK_LIST_BOX_ROW(row), content);
    gtk_widget_set_focusable(row, FALSE);
    return row;
}

GtkWidget *makePolicySummary(ProductFrontend *frontend)
{
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_add_css_class(box, "diskit-policy-summary");

    GtkWidget *heading = gtk_label_new(T_("policy.heading"));
    gtk_label_set_xalign(GTK_LABEL(heading), 0.0F);
    gtk_widget_add_css_class(heading, "heading");
    gtk_box_append(GTK_BOX(box), heading);

    // Nothing is selectable.
    // Only the switches take focus, never their rows, which act on nothing:
    // Tab and Shift+Tab move from switch to switch (F1.1).
    GtkWidget *rows = gtk_list_box_new();
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(rows), GTK_SELECTION_NONE);
    gtk_widget_add_css_class(rows, "boxed-list");
    gtk_box_append(GTK_BOX(box), rows);

    frontend->followLinks = gtk_switch_new();
    gtk_list_box_append(GTK_LIST_BOX(rows),
        makeSwitchRow(T_("policy.links"), T_("policy.links.help"), frontend->followLinks));
    frontend->crossVolumes = gtk_switch_new();
    gtk_list_box_append(GTK_LIST_BOX(rows),
        makeSwitchRow(T_("policy.volumes"), T_("policy.volumes.help"), frontend->crossVolumes));
    return box;
}

// The overview's scan options, as a scan request takes them.
bool scanFollowsLinks(const ProductFrontend *frontend)
{
    return frontend->followLinks != nullptr && gtk_switch_get_active(GTK_SWITCH(frontend->followLinks));
}

bool scanCrossesVolumes(const ProductFrontend *frontend)
{
    return frontend->crossVolumes != nullptr && gtk_switch_get_active(GTK_SWITCH(frontend->crossVolumes));
}

// A rejected folder request is shown where it was made: on the overview, or
// on the lifecycle page while a result is shown.
void showRequestRejection(ProductFrontend *frontend, const char *message)
{
    const char *page = frontend->stack != nullptr
        ? gtk_stack_get_visible_child_name(GTK_STACK(frontend->stack)) : nullptr;
    if (page == nullptr || !g_str_equal(page, "overview") || frontend->overviewMessage == nullptr) {
        if (frontend->statusDescription != nullptr) gtk_label_set_text(GTK_LABEL(frontend->statusDescription), message);
        return;
    }
    gtk_label_set_text(GTK_LABEL(frontend->overviewMessage), message);
    gtk_widget_set_visible(frontend->overviewMessage, TRUE);
#if GTK_CHECK_VERSION(4, 14, 0)
    gtk_accessible_announce(GTK_ACCESSIBLE(frontend->overviewMessage), message,
        GTK_ACCESSIBLE_ANNOUNCEMENT_PRIORITY_MEDIUM);
#endif
}

// One scan-root check: whether the root is a folder, without
// following a link. It runs on a detached worker, so a hung NFS or CIFS mount
// holds only that worker; startAuthorizedRoot waits briefly for the answer and
// otherwise finishes the request when it arrives.
// simplified: one outstanding worker per window, so a mount that never answers
// refuses that window's later requests until it does. Upgrade: a small
// per-window cap, letting a superseded check keep its worker.
struct RootCheck {
    std::mutex mutex;
    std::condition_variable answered;
    std::optional<bool> directory;
    int error = 0; // errno of a failed lstat, set with directory.
    // Main thread only.
    ProductFrontend *frontend = nullptr;
    std::shared_ptr<bool> alive;
    GFile *folder = nullptr;
    std::string path;
    bool startScan = true;
    bool accepted = false; // Applied, or superseded: its answer no longer applies.
};

// A local root answers well within this, so the caller learns the outcome as
// before; a hung mount holds the window no longer than this.
constexpr std::chrono::milliseconds rootCheckWait{250};

bool finishAuthorizedRoot(ProductFrontend *frontend, GFile *folder, const std::string &path,
    bool startScan, bool directory, int error);

// A root-check message naming the path, displayable whatever its encoding.
std::string rootCheckMessage(const char *key, const std::string &path, const char *reason = "")
{
    char *name = g_filename_display_name(path.c_str());
    std::string message = F_(key, {{"path", name}, {"reason", reason}});
    g_free(name);
    return message;
}

gboolean rootCheckAnswered(gpointer data)
{
    auto *pending = static_cast<std::shared_ptr<RootCheck> *>(data);
    auto check = *pending;
    delete pending;
    if (*check->alive && check->frontend->rootCheck == check) {
        check->frontend->rootCheck.reset();
        if (!check->accepted) {
            check->accepted = true;
            finishAuthorizedRoot(check->frontend, check->folder, check->path, check->startScan,
                *check->directory, check->error);
        }
    }
    g_object_unref(check->folder);
    return G_SOURCE_REMOVE;
}

bool startAuthorizedRoot(
    ProductFrontend *frontend,
    GFile *folder,
    bool startScan = true
)
{
    if (frontend->lifecycle.gathered().running) return false;
    if (folder == nullptr) return false;
    char *rawPath = g_file_get_path(folder);
    if (rawPath == nullptr) {
        // An smb:// share has a local path only while GVFS mounts it and its
        // FUSE daemon runs; say how to give it one.
        if (g_file_has_uri_scheme(folder, "smb")) {
            char *name = g_file_get_parse_name(folder);
            showRequestRejection(frontend, F_("root.share-not-mounted", {{"path", name}}).c_str());
            g_free(name);
        } else {
            showRequestRejection(frontend, T_("drop.invalid"));
        }
        return false;
    }
    if (frontend->rootCheck) {
        g_free(rawPath);
        showRequestRejection(frontend, rootCheckMessage("root.check-pending", frontend->rootCheck->path).c_str());
        return false;
    }
    auto check = std::make_shared<RootCheck>();
    check->frontend = frontend;
    check->alive = frontend->alive;
    check->folder = G_FILE(g_object_ref(folder));
    check->path = rawPath;
    check->startScan = startScan;
    g_free(rawPath);
    frontend->rootCheck = check;
    try {
        std::thread([check] {
            struct stat status {};
            const int error = lstat(check->path.c_str(), &status) == 0 ? 0 : errno;
            {
                std::lock_guard lock(check->mutex);
                check->error = error;
                check->directory = error == 0 && S_ISDIR(status.st_mode);
            }
            check->answered.notify_all();
            g_idle_add(rootCheckAnswered, new std::shared_ptr<RootCheck>(check));
        }).detach();
    } catch (const std::system_error &failure) {
        frontend->rootCheck.reset();
        g_object_unref(check->folder);
        showRequestRejection(frontend,
            rootCheckMessage("root.check-unavailable", check->path, g_strerror(failure.code().value())).c_str());
        return false;
    }
    std::optional<bool> answered;
    int error = 0;
    {
        std::unique_lock lock(check->mutex);
        if (check->answered.wait_for(lock, rootCheckWait, [&] { return check->directory.has_value(); })) {
            answered = check->directory;
            error = check->error;
        }
    }
    // Still checking: the scan starts, or the rejection shows, when it answers.
    if (!answered) return true;
    check->accepted = true;
    frontend->rootCheck.reset();
    return finishAuthorizedRoot(frontend, folder, check->path, startScan, *answered, error);
}

bool finishAuthorizedRoot(ProductFrontend *frontend, GFile *folder, const std::string &path,
    bool startScan, bool directory, int error)
{
    // A Gathered operation may have started while a slow check ran.
    if (frontend->lifecycle.gathered().running) return false;
    if (error != 0) {
        const char *key = error == EACCES || error == EPERM ? "root.permission-denied"
            : error == ENOENT || error == ENOTDIR ? "root.missing" : "root.unreadable";
        showRequestRejection(frontend, rootCheckMessage(key, path, g_strerror(error)).c_str());
        return false;
    }
    if (!directory) {
        showRequestRejection(frontend, T_("drop.invalid"));
        return false;
    }

    g_clear_object(&frontend->authorizedRoot);
    frontend->authorizedRoot = G_FILE(g_object_ref(folder));
    frontend->rootPath = path;
    frontend->chartModel.setCapacity({});
    ++frontend->inspectionRequest;
    clearLaunchFailure(frontend);
    frontend->pendingReveal.reset();
    frontend->pendingOpen.reset();
    frontend->selectedNode = 0;
    if (!startScan) return true;
    if (!beginScannerLifetime(frontend)) {
        if (frontend->session == nullptr) showRequestRejection(frontend, T_("scan.unavailable"));
        return false;
    }
    if (frontend->overviewMessage != nullptr) gtk_widget_set_visible(frontend->overviewMessage, FALSE);
    frontend->browsingVolumes = false;
    frontend->lifecycle.beginSession();
    du_frontend_start(frontend->session, frontend->rootPath.c_str(),
        scanFollowsLinks(frontend), scanCrossesVolumes(frontend));
    return true;
}

// The scan folder: a chosen folder starts the root request; a failure is shown
// as a request rejection. After the window has ended, the folder is released unused.
void folderChosen(GObject *source, GAsyncResult *result, gpointer data)
{
    std::unique_ptr<FolderChooserRequest> request(static_cast<FolderChooserRequest *>(data));
    GError *error = nullptr;
    GFile *folder = gtk_file_dialog_select_folder_finish(GTK_FILE_DIALOG(source), result, &error);
    if (*request->alive) {
        if (folder != nullptr) startAuthorizedRoot(request->frontend, folder);
        else if (auto failure = folderChooserFailure(error)) showRequestRejection(request->frontend, failure->c_str());
    }
    g_clear_object(&folder);
    g_clear_error(&error);
}

void scanFolderRequested(GSimpleAction *, GVariant *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    GtkFileDialog *dialog = gtk_file_dialog_new();
    gtk_file_dialog_set_title(
        dialog,
        T_("chooser.title")
    );
    gtk_file_dialog_set_modal(dialog, TRUE);
    if (frontend->authorizedRoot != nullptr) {
        gtk_file_dialog_set_initial_folder(dialog, frontend->authorizedRoot);
    }
    openFolderChooser(frontend, dialog, folderChosen);
    g_object_unref(dialog);
}

gboolean folderDropped(
    GtkDropTarget *,
    const GValue *value,
    double,
    double,
    gpointer userData
)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    auto *fileList = static_cast<GdkFileList *>(g_value_get_boxed(value));
    GSList *files = fileList != nullptr ? gdk_file_list_get_files(fileList) : nullptr;
    if (files == nullptr || files->next != nullptr) {
        g_slist_free(files);
        showRequestRejection(frontend, T_("drop.multiple"));
        return FALSE;
    }
    const bool started = startAuthorizedRoot(frontend, G_FILE(files->data));
    g_slist_free(files);
    return started;
}

void installWindowActions(ProductFrontend *frontend)
{
    GSimpleAction *scanAction = g_simple_action_new("scan-folder", nullptr);
    g_signal_connect(
        scanAction,
        "activate",
        G_CALLBACK(scanFolderRequested),
        frontend
    );
    g_action_map_add_action(G_ACTION_MAP(frontend->window), G_ACTION(scanAction));
    g_object_unref(scanAction);
}

GtkWidget *makePrimaryButton(const char *label)
{
    GtkWidget *button = gtk_button_new_with_mnemonic(label);
    gtk_actionable_set_action_name(GTK_ACTIONABLE(button), "win.scan-folder");
    gtk_widget_add_css_class(button, "suggested-action");
    gtk_widget_set_halign(button, GTK_ALIGN_CENTER);
    gtk_widget_set_tooltip_text(
        button,
        T_("scan-folder.tooltip")
    );
    return button;
}

void mountedRootRequested(GtkButton *button, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    auto *root = G_FILE(g_object_get_data(G_OBJECT(button), "diskit-mounted-root"));
    startAuthorizedRoot(frontend, root);
}

const char *unixMountPath(GUnixMountEntry *entry)
{
#if GLIB_CHECK_VERSION(2, 84, 0)
    return g_unix_mount_entry_get_mount_path(entry);
#else
    return g_unix_mount_get_mount_path(entry);
#endif
}

bool unixMountIsInternal(GUnixMountEntry *entry)
{
#if GLIB_CHECK_VERSION(2, 84, 0)
    return g_unix_mount_entry_is_system_internal(entry);
#else
    return g_unix_mount_is_system_internal(entry);
#endif
}

char *unixMountName(GUnixMountEntry *entry)
{
#if GLIB_CHECK_VERSION(2, 84, 0)
    return g_unix_mount_entry_guess_name(entry);
#else
    return g_unix_mount_guess_name(entry);
#endif
}

GIcon *unixMountIcon(GUnixMountEntry *entry)
{
#if GLIB_CHECK_VERSION(2, 84, 0)
    return g_unix_mount_entry_guess_icon(entry);
#else
    return g_unix_mount_guess_icon(entry);
#endif
}

GList *unixMountEntries()
{
#if GLIB_CHECK_VERSION(2, 84, 0)
    return g_unix_mount_entries_get(nullptr);
#else
    return g_unix_mounts_get(nullptr);
#endif
}

void freeUnixMountEntry(GUnixMountEntry *entry)
{
#if GLIB_CHECK_VERSION(2, 84, 0)
    g_unix_mount_entry_free(entry);
#else
    g_unix_mount_free(entry);
#endif
}

// One overview query for a card. A slow or hung NFS or CIFS mount must never
// hold the window, so queries run asynchronously and fill their card when they
// finish; once the window is gone their results are ignored.
struct OverviewQuery {
    ProductFrontend *frontend;
    std::shared_ptr<bool> alive;
    GFile *root;
    GtkWidget *card;
    bool capacity;
    bool home; // Resolves Home's links; its card is pending until then.
};

void freeOverviewQuery(OverviewQuery *query)
{
    g_object_unref(query->root);
    g_object_unref(query->card);
    delete query;
}

void appendCapacity(GtkWidget *card, GFileInfo *filesystem)
{
    if (const auto capacity = diskit_volume_capacity(filesystem)) {
        GtkWidget *level = gtk_level_bar_new_for_interval(0, 1);
        gtk_level_bar_set_value(
            GTK_LEVEL_BAR(level),
            static_cast<double>(capacity->used) / static_cast<double>(capacity->capacity)
        );
        gtk_box_append(GTK_BOX(card), level);
        char *usedText = g_format_size(capacity->used);
        char *freeText = g_format_size(capacity->free);
        // Sizes isolated as F_ isolates them, so each reads number before unit
        // right to left.
        char *text = g_strdup_printf(
            T_("volume.capacity"),
            diskit_isolate(usedText).c_str(),
            diskit_isolate(freeText).c_str()
        );
        GtkWidget *capacityLabel = gtk_label_new(diskit_lead_direction(text).c_str());
        gtk_label_set_xalign(GTK_LABEL(capacityLabel), 0.0F);
        gtk_widget_add_css_class(capacityLabel, "dim-label");
        gtk_box_append(GTK_BOX(card), capacityLabel);
        g_free(text);
        g_free(usedText);
        g_free(freeText);
    } else {
        GtkWidget *unavailable = gtk_label_new(T_("volume.capacity-unavailable"));
        gtk_label_set_xalign(GTK_LABEL(unavailable), 0.0F);
        gtk_widget_add_css_class(unavailable, "dim-label");
        gtk_box_append(GTK_BOX(card), unavailable);
    }
}

void overviewQueryFinished(GObject *, GAsyncResult *result, gpointer data)
{
    auto *query = static_cast<OverviewQuery *>(data);
    // Null when Home cannot be resolved, or the query was cancelled.
    char *resolvedHome = query->home ? static_cast<char *>(g_task_propagate_pointer(G_TASK(result), nullptr)) : nullptr;
    GFileInfo *info = query->home ? nullptr : query->capacity
        ? g_file_query_filesystem_info_finish(query->root, result, nullptr)
        : g_file_query_info_finish(query->root, result, nullptr);
    if (*query->alive) {
        auto *frontend = query->frontend;
        GtkWidget *child = gtk_widget_get_parent(query->card);
        if (query->home) {
            // A Home that cannot be resolved is offered as it is; the scan's
            // root check then reports why it cannot be scanned.
            GFile *home = resolvedHome != nullptr ? g_file_new_for_path(resolvedHome) : G_FILE(g_object_ref(query->root));
            auto *pathLabel = GTK_LABEL(g_object_get_data(G_OBJECT(query->card), "diskit-home-path"));
            char *path = g_file_get_parse_name(home);
            gtk_label_set_text(pathLabel, path);
            g_free(path);
            auto *scan = GTK_WIDGET(g_object_get_data(G_OBJECT(query->card), "diskit-home-scan"));
            g_object_set_data_full(G_OBJECT(scan), "diskit-mounted-root", home, g_object_unref);
            gtk_widget_set_sensitive(scan, TRUE);
            gtk_accessible_update_state(GTK_ACCESSIBLE(query->card), GTK_ACCESSIBLE_STATE_BUSY, FALSE, -1);
        } else if (query->capacity) {
            appendCapacity(query->card, info);
        } else if (info != nullptr && g_file_info_get_file_type(info) == G_FILE_TYPE_DIRECTORY) {
            if (child != nullptr) gtk_widget_set_visible(child, TRUE);
        } else if (child != nullptr && frontend->overviewVolumes != nullptr) {
            gtk_flow_box_remove(GTK_FLOW_BOX(frontend->overviewVolumes), child);
        }
    }
    g_clear_object(&info);
    free(resolvedHome);
    freeOverviewQuery(query);
}

void startOverviewQuery(OverviewQuery *query)
{
    GCancellable *cancellable = query->frontend->overviewQueries;
    GAsyncReadyCallback finished = overviewQueryFinished;
    if (query->home) {
        // The scan checks its root without following links, so a Home that is
        // a link (for example /home/user to /data/user) is resolved first, on
        // a GLib worker: a stalled Home holds only that worker, never the
        // window.
        // simplified: one worker per listing, so each return to the overview
        // while Home stalls holds another. Upgrade: keep the pending answer.
        GTask *task = g_task_new(query->root, cancellable, finished, query);
        g_task_set_task_data(task, g_file_get_path(query->root), g_free);
        g_task_run_in_thread(task, +[](GTask *running, gpointer, gpointer path, GCancellable *) {
            g_task_return_pointer(running, realpath(static_cast<const char *>(path), nullptr), free);
        });
        g_object_unref(task);
    } else if (query->capacity) {
        g_file_query_filesystem_info_async(query->root,
            G_FILE_ATTRIBUTE_FILESYSTEM_SIZE "," G_FILE_ATTRIBUTE_FILESYSTEM_FREE
                "," G_FILE_ATTRIBUTE_FILESYSTEM_USED,
            G_PRIORITY_DEFAULT, cancellable, finished, query);
    } else {
        // A mount root that is a link is not a folder the scan can enter.
        g_file_query_info_async(query->root, G_FILE_ATTRIBUTE_STANDARD_TYPE,
            G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, G_PRIORITY_DEFAULT, cancellable,
            finished, query);
    }
}

// Queries a card's capacity, confirms that its mount root is a folder, or
// resolves Home for its card.
void queryOverview(ProductFrontend *frontend, GFile *root, GtkWidget *card, bool capacity,
    bool home = false)
{
    if (frontend->overviewQueries == nullptr) frontend->overviewQueries = g_cancellable_new();
    auto *query = new OverviewQuery{frontend, frontend->alive, G_FILE(g_object_ref(root)),
        GTK_WIDGET(g_object_ref(card)), capacity, home};
    startOverviewQuery(query);
}

GtkWidget *makeMountedRootCard(
    ProductFrontend *frontend,
    GFile *root,
    const char *name,
    GIcon *icon,
    bool isHome = false
)
{
    GtkWidget *card = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
    gtk_widget_add_css_class(card, "card");
    gtk_widget_set_margin_top(card, 2);
    gtk_widget_set_margin_bottom(card, 2);
    gtk_widget_set_margin_start(card, 2);
    gtk_widget_set_margin_end(card, 2);

    GtkWidget *heading = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    GtkWidget *image = icon != nullptr
        ? gtk_image_new_from_gicon(icon)
        : gtk_image_new_from_icon_name("drive-harddisk-symbolic");
    gtk_image_set_pixel_size(GTK_IMAGE(image), 32);
    gtk_box_append(GTK_BOX(heading), image);
    GtkWidget *labels = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(labels, TRUE);
    GtkWidget *title = gtk_label_new(name);
    gtk_label_set_xalign(GTK_LABEL(title), 0.0F);
    gtk_label_set_ellipsize(GTK_LABEL(title), PANGO_ELLIPSIZE_MIDDLE);
    gtk_widget_add_css_class(title, "heading");
    gtk_box_append(GTK_BOX(labels), title);
    char *path = g_file_get_parse_name(root);
    GtkWidget *pathLabel = gtk_label_new(path);
    g_free(path);
    gtk_label_set_xalign(GTK_LABEL(pathLabel), 0.0F);
    gtk_label_set_ellipsize(GTK_LABEL(pathLabel), PANGO_ELLIPSIZE_MIDDLE);
    gtk_widget_add_css_class(pathLabel, "dim-label");
    gtk_box_append(GTK_BOX(labels), pathLabel);
    gtk_box_append(GTK_BOX(heading), labels);
    GtkWidget *scan = gtk_button_new_with_label(T_("volume.scan"));
    gtk_widget_add_css_class(scan, "suggested-action");
    g_object_set_data_full(
        G_OBJECT(scan),
        "diskit-mounted-root",
        g_object_ref(root),
        g_object_unref
    );
    g_signal_connect(scan, "clicked", G_CALLBACK(mountedRootRequested), frontend);
    gtk_box_append(GTK_BOX(heading), scan);
    gtk_box_append(GTK_BOX(card), heading);

    if (isHome) {
        // Pending until Home resolves; its query then enables Scan.
        gtk_widget_set_sensitive(scan, FALSE);
        gtk_accessible_update_state(GTK_ACCESSIBLE(card), GTK_ACCESSIBLE_STATE_BUSY, TRUE, -1);
        g_object_set_data(G_OBJECT(card), "diskit-home-path", pathLabel);
        g_object_set_data(G_OBJECT(card), "diskit-home-scan", scan);
    }
    queryOverview(frontend, root, card, !isHome, isHome);
    return card;
}

// Lists Home and the mounted volumes afresh, in place of the cards shown (D25).
void listOverviewVolumes(ProductFrontend *frontend)
{
    // A replaced card's queries answer to nothing.
    if (frontend->overviewQueries != nullptr) g_cancellable_cancel(frontend->overviewQueries);
    g_clear_object(&frontend->overviewQueries);
    GtkWidget *flow = frontend->overviewVolumes;
    gtk_flow_box_remove_all(GTK_FLOW_BOX(flow));
    GVolumeMonitor *monitor = g_volume_monitor_get();
    GList *mounts = g_volume_monitor_get_mounts(monitor);
    const char *homePath = g_get_home_dir();
    // Shown pending: its links resolve off the main thread (startOverviewQuery).
    GFile *home = g_file_new_for_path(homePath);
    GIcon *homeIcon = g_themed_icon_new("user-home-symbolic");
    gtk_flow_box_append(GTK_FLOW_BOX(flow),
        makeMountedRootCard(frontend, home, T_("overview.home"), homeIcon, true));
    g_object_unref(homeIcon);
    g_object_unref(home);
    // simplified: Home's own path stands for it here, so a Home that is a link
    // to a mount root also shows that mount's card. Upgrade: remove that card
    // when Home resolves.
    std::set<std::string> mountedPaths{"/", homePath};
    GFile *systemRoot = g_file_new_for_path("/");
    gtk_flow_box_append(
        GTK_FLOW_BOX(flow),
        makeMountedRootCard(
            frontend,
            systemRoot,
            T_("volume.system"),
            nullptr
        )
    );
    g_object_unref(systemRoot);
    for (GList *entry = mounts; entry != nullptr; entry = entry->next) {
        GMount *mount = G_MOUNT(entry->data);
        if (g_mount_is_shadowed(mount)) continue;
        GFile *root = g_mount_get_root(mount);
        char *localPath = g_file_get_path(root);
        if (localPath == nullptr || g_str_equal(localPath, "/")
            || g_str_has_prefix(localPath, "/run/user/")) {
            g_free(localPath);
            g_object_unref(root);
            continue;
        }
        if (!mountedPaths.insert(localPath).second) {
            g_free(localPath);
            g_object_unref(root);
            continue;
        }
        g_free(localPath);
        char *name = g_mount_get_name(mount);
        GIcon *icon = g_mount_get_icon(mount);
        gtk_flow_box_append(
            GTK_FLOW_BOX(flow),
            makeMountedRootCard(frontend, root, name, icon)
        );
        g_clear_object(&icon);
        g_free(name);
        g_object_unref(root);
    }
    g_list_free_full(mounts, g_object_unref);
    g_object_unref(monitor);

    // GVolumeMonitor intentionally omits many fstab/system mounts. Those are
    // still scan roots: on common Btrfs installations /home is a separately
    // mounted subvolume and a root scan with the safe boundary policy will not
    // enter it. Add user-visible Unix mounts and retain /home even when GLib
    // classifies that system subvolume as internal.
    GList *unixMounts = unixMountEntries();
    for (GList *entry = unixMounts; entry != nullptr; entry = entry->next) {
        auto *mount = static_cast<GUnixMountEntry *>(entry->data);
        const char *mountPath = unixMountPath(mount);
        if (!du_frontend_mount_visible(mountPath, unixMountIsInternal(mount))
            || !mountedPaths.insert(mountPath).second) {
            continue;
        }
        GFile *root = g_file_new_for_path(mountPath);
        char *name = unixMountName(mount);
        GIcon *icon = unixMountIcon(mount);
        GtkWidget *card = makeMountedRootCard(
            frontend,
            root,
            name != nullptr ? name : mountPath,
            icon
        );
        gtk_flow_box_append(GTK_FLOW_BOX(flow), card);
        // Shown once its root is confirmed as a folder; removed otherwise.
        gtk_widget_set_visible(gtk_widget_get_parent(card), FALSE);
        queryOverview(frontend, root, card, false);
        g_clear_object(&icon);
        g_free(name);
        g_object_unref(root);
    }
    for (GList *entry = unixMounts; entry != nullptr; entry = entry->next) {
        freeUnixMountEntry(static_cast<GUnixMountEntry *>(entry->data));
    }
    g_list_free(unixMounts);
}

GtkWidget *makeOverviewPage(ProductFrontend *frontend)
{
    GtkWidget *page = gtk_box_new(GTK_ORIENTATION_VERTICAL, 20);
    gtk_widget_set_name(page, "diskit-overview");
    gtk_widget_set_margin_top(page, 28);
    gtk_widget_set_margin_bottom(page, 28);
    gtk_widget_set_margin_start(page, 32);
    gtk_widget_set_margin_end(page, 32);

    GtkWidget *title = gtk_label_new(T_("overview.title"));
    gtk_label_set_xalign(GTK_LABEL(title), 0.0F);
    gtk_widget_add_css_class(title, "title-1");
    gtk_box_append(GTK_BOX(page), title);
    GtkWidget *description = gtk_label_new(T_("overview.description"));
    gtk_label_set_xalign(GTK_LABEL(description), 0.0F);
    gtk_widget_add_css_class(description, "dim-label");
    gtk_box_append(GTK_BOX(page), description);
    // Rejected folder requests from the overview are shown here.
    frontend->overviewMessage = gtk_label_new("");
    gtk_widget_set_name(frontend->overviewMessage, "diskit-overview-message");
    gtk_label_set_xalign(GTK_LABEL(frontend->overviewMessage), 0.0F);
    gtk_label_set_wrap(GTK_LABEL(frontend->overviewMessage), TRUE);
    gtk_widget_add_css_class(frontend->overviewMessage, "error");
    gtk_widget_set_visible(frontend->overviewMessage, FALSE);
    gtk_box_append(GTK_BOX(page), frontend->overviewMessage);

    GtkWidget *top = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 14);
    GtkWidget *drop = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_add_css_class(drop, "card");
    gtk_widget_set_hexpand(drop, TRUE);
    GtkWidget *dropIcon = gtk_image_new_from_icon_name("list-add-symbolic");
    gtk_image_set_pixel_size(GTK_IMAGE(dropIcon), 32);
    gtk_widget_set_halign(dropIcon, GTK_ALIGN_CENTER);
    gtk_box_append(GTK_BOX(drop), dropIcon);
    GtkWidget *dropTitle = gtk_label_new(T_("overview.drop"));
    gtk_widget_add_css_class(dropTitle, "heading");
    gtk_box_append(GTK_BOX(drop), dropTitle);
    GtkWidget *dropHelp = gtk_label_new(T_("overview.drop.help"));
    gtk_label_set_wrap(GTK_LABEL(dropHelp), TRUE);
    gtk_label_set_justify(GTK_LABEL(dropHelp), GTK_JUSTIFY_CENTER);
    gtk_widget_add_css_class(dropHelp, "dim-label");
    gtk_box_append(GTK_BOX(drop), dropHelp);
    frontend->overviewChooser = makePrimaryButton(T_("scan-folder.primary"));
    gtk_box_append(GTK_BOX(drop), frontend->overviewChooser);
    gtk_box_append(GTK_BOX(top), drop);

    GtkWidget *access = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_add_css_class(access, "card");
    gtk_widget_set_hexpand(access, TRUE);
    GtkWidget *accessTitle = gtk_label_new(T_("overview.access"));
    gtk_label_set_xalign(GTK_LABEL(accessTitle), 0.0F);
    gtk_widget_add_css_class(accessTitle, "heading");
    gtk_box_append(GTK_BOX(access), accessTitle);
    GtkWidget *accessText = gtk_label_new(T_("overview.access.help"));
    gtk_label_set_xalign(GTK_LABEL(accessText), 0.0F);
    gtk_label_set_wrap(GTK_LABEL(accessText), TRUE);
    gtk_widget_add_css_class(accessText, "dim-label");
    gtk_box_append(GTK_BOX(access), accessText);
    gtk_box_append(GTK_BOX(top), access);
    gtk_box_append(GTK_BOX(page), top);

    GtkWidget *mountedHeading = gtk_label_new(T_("overview.volumes"));
    gtk_label_set_xalign(GTK_LABEL(mountedHeading), 0.0F);
    gtk_widget_add_css_class(mountedHeading, "heading");
    gtk_box_append(GTK_BOX(page), mountedHeading);
    GtkWidget *flow = gtk_flow_box_new();
    frontend->overviewVolumes = flow;
    gtk_flow_box_set_selection_mode(GTK_FLOW_BOX(flow), GTK_SELECTION_NONE);
    gtk_flow_box_set_min_children_per_line(GTK_FLOW_BOX(flow), 1);
    gtk_flow_box_set_max_children_per_line(GTK_FLOW_BOX(flow), 2);
    gtk_flow_box_set_column_spacing(GTK_FLOW_BOX(flow), 12);
    gtk_flow_box_set_row_spacing(GTK_FLOW_BOX(flow), 12);
    gtk_widget_set_halign(flow, GTK_ALIGN_FILL);
    listOverviewVolumes(frontend);
    // Only the volume cards scroll, inside their own view, which keeps one
    // row of cards; the heading, drop target, access help and scan options
    // stay in view.
    GtkWidget *scroller = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(
        GTK_SCROLLED_WINDOW(scroller),
        GTK_POLICY_NEVER,
        GTK_POLICY_AUTOMATIC
    );
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroller), flow);
    GtkWidget *volumes = diskit_need_bin_new(scroller, [flow](GtkOrientation orientation) {
        return orientation == GTK_ORIENTATION_VERTICAL ? diskit_first_row_height(flow) : 0;
    });
    gtk_widget_set_vexpand(volumes, TRUE);
    gtk_box_append(GTK_BOX(page), volumes);
    gtk_box_append(GTK_BOX(page), makePolicySummary(frontend));
    return page;
}

GtkWidget *messageLabel(const char *text, const char *style)
{
    GtkWidget *label = gtk_label_new(text);
    gtk_label_set_wrap(GTK_LABEL(label), TRUE);
    gtk_label_set_justify(GTK_LABEL(label), GTK_JUSTIFY_CENTER);
    if (style) gtk_widget_add_css_class(label, style);
    return label;
}

// A page that says one thing, centred: an icon, a title, `description` and what
// the caller appends.
GtkWidget *makeMessagePage(const char *icon, const char *title, GtkWidget *description)
{
    GtkWidget *page = gtk_box_new(GTK_ORIENTATION_VERTICAL, 18);
    gtk_widget_add_css_class(page, "diskit-message-page");
    gtk_widget_set_halign(page, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(page, GTK_ALIGN_CENTER);
    GtkWidget *image = gtk_image_new_from_icon_name(icon);
    gtk_image_set_pixel_size(GTK_IMAGE(image), 96);
    gtk_widget_add_css_class(image, "dim-label");
    gtk_box_append(GTK_BOX(page), image);
    gtk_box_append(GTK_BOX(page), messageLabel(title, "title-1"));
    gtk_box_append(GTK_BOX(page), description);
    return page;
}

void showVolumes(GtkButton *, gpointer userData);

GtkWidget *makeEmptyResultPage(ProductFrontend *frontend)
{
    GtkWidget *page = makeMessagePage("folder-open-symbolic", T_("empty.title"),
        messageLabel(T_("empty.description"), nullptr));
    gtk_widget_set_name(page, "diskit-empty-result");
    gtk_box_append(
        GTK_BOX(page),
        makePrimaryButton(T_("empty.choose-another"))
    );
    GtkWidget *volumes = gtk_button_new_with_label(T_("navigation.volumes"));
    gtk_widget_set_halign(volumes, GTK_ALIGN_CENTER);
    gtk_widget_set_tooltip_text(volumes, T_("navigation.volumes.tooltip"));
    g_signal_connect(volumes, "clicked", G_CALLBACK(showVolumes), frontend);
    gtk_box_append(GTK_BOX(page), volumes);
    GtkWidget *completion = gtk_label_new(T_("empty.completion"));
    gtk_label_set_wrap(GTK_LABEL(completion), TRUE);
    gtk_widget_add_css_class(completion, "dim-label");
    gtk_box_append(GTK_BOX(page), completion);
    return page;
}

GtkWidget *makeFailurePage(ProductFrontend *frontend)
{
    frontend->failureDescription = messageLabel(T_("guidance.failed"), nullptr);
    GtkWidget *page = makeMessagePage("dialog-error-symbolic", T_("failed.title"), frontend->failureDescription);
    gtk_widget_set_name(page, "diskit-failed-result");
    gtk_box_append(
        GTK_BOX(page),
        makePrimaryButton(T_("failed.choose-another"))
    );
    gtk_widget_set_vexpand(page, TRUE);
    gtk_widget_set_visible(page, FALSE);
    return page;
}

const char *localizedStateTitle(const DiskitLifecycle &lifecycle)
{
    if (lifecycle.state() == "stale" && !lifecycle.staleStatusText().empty()) {
        return lifecycle.staleStatusText().c_str();
    }
    if (!lifecycle.statusText().empty()) return lifecycle.statusText().c_str();
    // Compatibility for retained presentation fixtures without semantic fields.
    if (lifecycle.isAccessLimited()) {
        return T_("status.access-limited");
    }
    if (lifecycle.state() == "scanning") {
        return lifecycle.revision() == 0
            ? T_("status.starting")
            : T_("status.progressive");
    }
    if (lifecycle.state() == "cancelling") {
        return T_("status.cancelling");
    }
    if (lifecycle.state() == "cancelled") {
        return T_("status.cancelled");
    }
    if (lifecycle.state() == "complete") {
        return T_("status.complete");
    }
    if (lifecycle.state() == "stale") {
        return T_("status.stale");
    }
    if (lifecycle.state() == "failed") {
        return T_("status.failed");
    }
    return T_("status.ready");
}

const char *localizedGuidance(const DiskitLifecycle &lifecycle)
{
    if (!lifecycle.guidanceText().empty()) return lifecycle.guidanceText().c_str();
    if (lifecycle.isAccessLimited()) {
        return T_("guidance.access-limited");
    }
    if (lifecycle.state() == "scanning") {
        return T_("guidance.scanning");
    }
    if (lifecycle.state() == "cancelling") {
        return T_("guidance.cancelling");
    }
    if (lifecycle.state() == "cancelled") {
        return T_("guidance.cancelled");
    }
    if (lifecycle.state() == "stale") {
        return T_("guidance.stale");
    }
    if (lifecycle.state() == "failed") {
        return lifecycle.error().empty()
            ? T_("guidance.failed")
            : lifecycle.error().c_str();
    }
    return T_("guidance.complete");
}

// The status line: a kept Open or Reveal failure, otherwise the lifecycle's
// guidance.
void showStatusDescription(ProductFrontend *frontend)
{
    std::string guidance = localizedGuidance(frontend->lifecycle);
    gtk_label_set_text(GTK_LABEL(frontend->statusDescription),
        frontend->launchFailure.empty() ? guidance.c_str() : frontend->launchFailure.c_str());
}

void clearLaunchFailure(ProductFrontend *frontend)
{
    if (frontend->launchFailure.empty()) return;
    frontend->launchFailure.clear();
    if (frontend->statusDescription != nullptr) showStatusDescription(frontend);
}

const char *stateIcon(const DiskitLifecycle &lifecycle)
{
    if (lifecycle.state() == "failed") return "dialog-error-symbolic";
    if (lifecycle.state() == "stale") return "view-refresh-symbolic";
    if (lifecycle.state() == "cancelled") return "process-stop-symbolic";
    if (lifecycle.isAccessLimited()) return "dialog-warning-symbolic";
    if (lifecycle.state() == "scanning" || lifecycle.state() == "cancelling") {
        return "content-loading-symbolic";
    }
    return "emblem-ok-symbolic";
}

const char *localizedIssueCategory(const std::string &category)
{
    if (category == "permissionDenied") {
        return T_("issue.permission-denied");
    }
    if (category == "vanishedOrReplaced") {
        return T_("issue.changed");
    }
    if (category == "unsupportedMetadata") {
        return T_("issue.metadata");
    }
    if (category == "mountBoundary") {
        return T_("issue.mount-boundary");
    }
    if (category == "externalSymbolicLink") {
        return T_("issue.external-link");
    }
    if (category == "cycleOrReference") {
        return T_("issue.repeated-reference");
    }
    if (category == "providerSizeOmitted") {
        return T_("issue.provider-size");
    }
    if (category == "materializationRequired") {
        return T_("issue.not-materialized");
    }
    if (category == "arithmeticOverflow") {
        return T_("issue.size-overflow");
    }
    if (category == "unexpectedTraversalFailure") {
        return T_("issue.traversal");
    }
    if (category == "recoverableIO") {
        return T_("issue.filesystem-operation");
    }
    if (category == "connectionLost") {
        return T_("issue.connection-lost");
    }
    return T_("issue.other");
}

void updateIssuePopover(ProductFrontend *frontend)
{
    const auto total = frontend->lifecycle.progress().issues;
    const bool hasIssues = total > 0;
    gtk_widget_set_visible(frontend->issues, hasIssues);
    gtk_widget_set_sensitive(frontend->issues, hasIssues);
    if (!hasIssues) {
        gtk_menu_button_popdown(GTK_MENU_BUTTON(frontend->issues));
        return;
    }

    char *count = g_strdup_printf(
        N_("issues.count", total),
        static_cast<unsigned long long>(total)
    );
    gtk_label_set_text(GTK_LABEL(frontend->issueCount), count);
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(frontend->issues),
        GTK_ACCESSIBLE_PROPERTY_LABEL,
        count,
        GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
        T_("issues.open"),
        -1
    );
    g_free(count);

    GtkWidget *child = gtk_widget_get_first_child(frontend->issueList);
    while (child != nullptr) {
        GtkWidget *next = gtk_widget_get_next_sibling(child);
        gtk_box_remove(GTK_BOX(frontend->issueList), child);
        child = next;
    }
    for (const auto &issue : frontend->lifecycle.issueCounts()) {
        char *text = g_strdup_printf(
            T_("issues.category-count"),
            localizedIssueCategory(issue.category),
            static_cast<unsigned long long>(issue.count)
        );
        GtkWidget *row = gtk_label_new(text);
        gtk_label_set_xalign(GTK_LABEL(row), 0.0F);
        gtk_label_set_wrap(GTK_LABEL(row), TRUE);
        gtk_box_append(GTK_BOX(frontend->issueList), row);
        g_free(text);
    }
    if (frontend->lifecycle.issueCounts().empty()) {
        GtkWidget *row = gtk_label_new(T_("issues.unavailable"));
        gtk_label_set_xalign(GTK_LABEL(row), 0.0F);
        gtk_label_set_wrap(GTK_LABEL(row), TRUE);
        gtk_widget_add_css_class(row, "dim-label");
        gtk_box_append(GTK_BOX(frontend->issueList), row);
    }
}

// Row fields are tab-separated. Names can contain tabs and backslashes, so
// encoding escapes both and every field splits back exactly.
void appendRowField(std::string &row, const std::string &field)
{
    for (const char character : field) {
        if (character == '\\') row += "\\\\";
        else if (character == '\t') row += "\\t";
        else row += character;
    }
}

// Splits a row into held fields, whose strings keep their capacity from row
// to row; returns the row's field count, which fields can exceed.
std::size_t splitRow(const char *row, std::vector<std::string> &fields)
{
    if (row == nullptr || *row == '\0') return 0;
    std::size_t count = 0;
    const auto next = [&] {
        if (count == fields.size()) fields.emplace_back();
        fields[count++].clear();
    };
    next();
    for (const char *character = row; *character != '\0'; ++character) {
        if (*character == '\t') {
            next();
        } else if (*character == '\\' && (character[1] == '\\' || character[1] == 't')) {
            fields[count - 1] += character[1] == 't' ? '\t' : '\\';
            ++character;
        } else {
            fields[count - 1] += *character;
        }
    }
    return count;
}

std::vector<std::string> splitRow(const char *row)
{
    std::vector<std::string> fields;
    fields.resize(splitRow(row, fields));
    return fields;
}

std::uint32_t rowIDAt(ProductFrontend *frontend, guint position)
{
    if (position == GTK_INVALID_LIST_POSITION) return 0;
    auto *value = GTK_STRING_OBJECT(g_list_model_get_item(
        G_LIST_MODEL(frontend->rows),
        position
    ));
    if (value == nullptr) return 0;
    // Field 0 is the decimal ID, which has nothing to unescape: read it in place.
    const char *row = gtk_string_object_get_string(value);
    const auto id = row != nullptr ? static_cast<std::uint32_t>(g_ascii_strtoull(row, nullptr, 10)) : 0;
    g_object_unref(value);
    return id;
}

// Encodes into a held row, as an ostream's default formatting wrote it.
void encodeRow(std::string &row, const DiskitListItem &item)
{
    row.clear();
    appendNumber(row, item.id); row += '\t'; appendNumber(row, item.parent); row += '\t';
    appendRowField(row, item.name); row += '\t'; appendRowField(row, item.kind); row += '\t';
    appendNumber(row, item.bytes); row += item.incomplete ? "\t1\t" : "\t0\t";
    row += item.aggregate ? "1\t" : "0\t"; appendNumber(row, item.aggregateMembers);
}

void encodeFileTypeRow(std::string &row, const DiskitFileTypeRow &item)
{
    row.clear();
    appendRowField(row, item.type); row += '\t';
    appendNumber(row, item.percentage); row += '\t'; appendNumber(row, item.bytes);
}

std::string fileTypeAt(ProductFrontend *frontend, guint position)
{
    if (position == GTK_INVALID_LIST_POSITION) return {};
    auto *value = GTK_STRING_OBJECT(g_list_model_get_item(
        G_LIST_MODEL(frontend->fileTypeRows),
        position
    ));
    if (value == nullptr) return {};
    const auto fields = splitRow(gtk_string_object_get_string(value));
    g_object_unref(value);
    return fields.empty() ? std::string{} : fields[0];
}

// Called where what it reads can change: a snapshot (updateResults), a File
// Types selection or a switch to the ranked list. It runs only when one of its
// inputs changed since it last ran; the selected type counts only where it
// reads it, in the type-grouped overview, and the items only for a selected
// type there, by the visualization's version. Without the
// type-grouped graph a selected type emphasises nothing in the chart, also
// while the File Types list waits for the core's first reply in that mode.
void updateFileTypeChartEmphasis(ProductFrontend *frontend)
{
    const auto &lifecycle = frontend->lifecycle;
    const bool graph = lifecycle.fileTypeGraphActive();
    const bool groupPage = !lifecycle.fileTypeGroup().empty();
    const bool readsType = graph && !groupPage, readsItems = readsType && !frontend->selectedFileType.empty();
    auto &last = frontend->fileTypeEmphasisInputs;
    if (last.ran && last.graph == graph && last.groupPage == groupPage
        && (!readsType || last.selectedType == frontend->selectedFileType)
        && (!readsItems || last.itemsVersion == lifecycle.visualizationVersion())) return;
    last.ran = true; last.graph = graph;
    last.groupPage = groupPage; last.selectedType = frontend->selectedFileType;
    last.itemsVersion = lifecycle.visualizationVersion();
    // The selected type darkens its group and files in the type-grouped
    // overview; a group page emphasises nothing (D12).
    std::optional<int> branch;
    if (readsItems)
        for (const auto &item : lifecycle.visualization())
            if (item.depth == 1 && item.kind == "fileTypeGroup" && item.type == frontend->selectedFileType) branch = item.branch;
    frontend->chartModel.setTypeBranch(branch);
    queueChartDraw(frontend);
}

// Without chart, the chart's selection and draw are left to the caller, which
// has set them already (updateResults).
void clearRankedSelection(ProductFrontend *frontend, bool dispatch, bool chart = true)
{
    // As in selectNode: the cleared selection's Open or Reveal ends with it.
    if (frontend->selectedNode != 0) {
        ++frontend->inspectionRequest;
        frontend->pendingReveal.reset(); frontend->pendingOpen.reset();
    }
    frontend->selectedNode = 0;
    if (chart) frontend->chartModel.setSelected(0);
    frontend->applyingSelection = true;
    gtk_single_selection_set_selected(
        frontend->selection,
        GTK_INVALID_LIST_POSITION
    );
    frontend->applyingSelection = false;
    updateSelectionDetails(frontend, 0);
    if (dispatch && frontend->session != nullptr) {
        du_frontend_clear_selection(frontend->session);
    }
    if (chart) queueChartDraw(frontend);
}

// The selected item's fields, read in place from the tree's actions, the list
// or the chart: valid until those next change, so read it within the call.
struct SelectedItem {
    std::uint32_t id = 0, parent = 0;
    const std::string &name, &relativeParentPath, &kind;
    std::uint64_t bytes = 0;
    bool incomplete = false, aggregate = false;
};
std::optional<SelectedItem> selectedListItem(ProductFrontend *frontend);
void updateSelectionDetails(ProductFrontend *frontend, std::uint32_t id)
{
    const auto item = (id == 0 && (!frontend->treeWorkspace.state() || frontend->treeWorkspace.state()->selected != 0))
        ? std::nullopt : selectedListItem(frontend);
    if (!item) {
        gtk_label_set_text(GTK_LABEL(frontend->details), T_("selection.none"));
        return;
    }
    const auto &actions = frontend->treeWorkspace.actions();
    char *bytes = actions && actions->node == item->id && actions->item && !actions->item->bytes
        ? g_strdup(T_("tree.unavailable")) : g_format_size(item->bytes);
    const std::string text = F_("selection.details", {{"name", item->name}, {"kind", diskit_item_kind(item->kind)}, {"size", bytes}})
        + (item->incomplete ? T_("item.incomplete.suffix") : "");
    gtk_label_set_text(GTK_LABEL(frontend->details), text.c_str());
    g_free(bytes);
}

std::optional<SelectedItem> selectedListItem(ProductFrontend *frontend)
{
    static const std::string none;
    const auto &actions = frontend->treeWorkspace.actions();
    if (actions && actions->node == frontend->selectedNode && actions->item) {
        const auto &item = *actions->item;
        return SelectedItem{item.id, item.parent.value_or(0), item.name, none, item.kind,
            item.bytes.value_or(0), item.completeness != "complete", false};
    }
    if (const auto *row = frontend->lifecycle.listItem(frontend->selectedNode)) {
        return SelectedItem{row->id, row->parent, row->name, row->relativeParentPath, row->kind,
            row->bytes, row->incomplete, row->aggregate};
    }
    const auto *graph = frontend->chartModel.item(frontend->selectedNode);
    if (graph == nullptr) return std::nullopt;
    return SelectedItem{graph->id, graph->parent, graph->name, none, graph->kind,
        graph->bytes, graph->incomplete, graph->aggregate};
}

// `flags`, when given, receives the selected node's item actions if the check
// looked them up, so a caller needs no second lookup.
bool canRequestReveal(ProductFrontend *frontend, std::optional<std::uint32_t> *flags = nullptr)
{
    if (frontend->selectedNode == 0 && frontend->treeWorkspace.enabled() && (!frontend->treeWorkspace.state()
        || frontend->treeWorkspace.state()->selected != frontend->selectedNode)) return false;
    const auto item = selectedListItem(frontend);
    if (!item) return false;
    const auto actions = itemActions(frontend, item->id);
    if (flags && item->id == frontend->selectedNode) *flags = actions;
    return (actions & DU_ITEM_INSPECT) != 0
        && frontend->authorizedRoot != nullptr
        && (frontend->session != nullptr
            || frontend->lifecycle.validatedInspectionNode().value_or(0) == item->id);
}

bool canRequestOpen(ProductFrontend *frontend)
{
    return canRequestReveal(frontend);
}

GFile *resolvedSelectedTarget(
    ProductFrontend *frontend,
    const SelectedItem &item
)
{
    if (frontend->authorizedRoot == nullptr) return nullptr;
    const auto &validatedPath = frontend->lifecycle.validatedInspectionPath();
    if (frontend->lifecycle.validatedInspectionNode().value_or(0) == item.id
        && !validatedPath.empty()) return g_file_new_for_path(validatedPath.c_str());
    // Only historical presentation fixtures use display-path reconstruction.
    // Live actions require the identity-backed target returned by the bridge.
    if (frontend->session != nullptr) return nullptr;
    GFile *cursor = G_FILE(g_object_ref(frontend->authorizedRoot));
    const auto &breadcrumbs = frontend->lifecycle.breadcrumbs();
    for (std::size_t index = 1; index < breadcrumbs.size(); ++index) {
        GFile *next = g_file_get_child(cursor, breadcrumbs[index].name.c_str());
        g_object_unref(cursor);
        cursor = next;
    }
    if (!item.relativeParentPath.empty()) {
        GFile *next = g_file_resolve_relative_path(
            cursor,
            item.relativeParentPath.c_str()
        );
        g_object_unref(cursor);
        cursor = next;
    }
    GFile *target = g_file_get_child(cursor, item.name.c_str());
    g_object_unref(cursor);
    return target;
}

// One Open or Reveal launch. Its completion reaches the window only while the
// window lives and the launch's inspection request is still current.
struct ShellLaunch {
    ProductFrontend *frontend = nullptr; // read only while *alive
    std::shared_ptr<bool> alive;
    std::uint64_t request = 0;
    char *itemURI = nullptr;   // Open's target, or the item Reveal shows
    char *folderURI = nullptr; // Reveal's folder fallback; null for Open
    std::string serviceError;  // Reveal's file manager service failure
};

void freeShellLaunch(ShellLaunch *launch)
{
    if (launch == nullptr) return;
    g_free(launch->itemURI);
    g_free(launch->folderURI);
    delete launch;
}

// A failed launch is logged and, while current, shown in the status area:
// Reveal with its cause, or with the Reveal launch text when the launch gave
// none, Open with the Open launch text WinUI shows, its cause in the log only.
// `failure` is empty for a launch, and holds an empty cause for a failure
// without one.
void finishShellLaunch(ShellLaunch *launch, const std::optional<std::string> &failure)
{
    if (failure) {
        const bool reveal = launch->folderURI != nullptr;
        const char *cause = failure->empty() ? "unavailable" : failure->c_str();
        if (reveal) {
            g_warning(
                "Reveal failed through the file manager service (%s) and folder fallback (%s)",
                launch->serviceError.c_str(),
                cause
            );
        } else {
            g_warning("Open failed: %s", cause);
        }
        auto *frontend = launch->frontend;
        if (*launch->alive && launch->request == frontend->inspectionRequest
            && frontend->statusDescription != nullptr) {
            frontend->launchFailure = !reveal ? T_("inspection.open-launch-failed")
                : failure->empty() ? T_("inspection.reveal-launch-failed")
                : F_("inspection.reveal-failed", {{"detail", *failure}});
            showStatusDescription(frontend);
        }
    }
    freeShellLaunch(launch);
}

void defaultLaunchFinished(GObject *, GAsyncResult *result, gpointer userData)
{
    GError *error = nullptr;
    std::optional<std::string> failure;
    if (!g_app_info_launch_default_for_uri_finish(result, &error)) failure = error != nullptr ? error->message : "";
    g_clear_error(&error);
    finishShellLaunch(static_cast<ShellLaunch *>(userData), failure);
}

// Opens `uri` in its default application, then completes the launch.
void launchDefaultForURI(ShellLaunch *launch, const char *uri)
{
    g_app_info_launch_default_for_uri_async(uri, nullptr, nullptr, defaultLaunchFinished, launch);
}

void launchRevealFallback(ShellLaunch *launch, const char *fileManagerError)
{
    launch->serviceError = fileManagerError != nullptr ? fileManagerError : "unavailable";
    launchDefaultForURI(launch, launch->folderURI);
}

void revealCallFinished(GObject *source, GAsyncResult *result, gpointer userData)
{
    auto *request = static_cast<ShellLaunch *>(userData);
    GError *error = nullptr;
    GVariant *reply = g_dbus_connection_call_finish(
        G_DBUS_CONNECTION(source),
        result,
        &error
    );
    if (reply != nullptr) {
        g_variant_unref(reply);
        freeShellLaunch(request);
    } else {
        const std::string message = error != nullptr ? error->message : "unavailable";
        g_clear_error(&error);
        launchRevealFallback(request, message.c_str());
    }
}

void revealBusReady(GObject *, GAsyncResult *result, gpointer userData)
{
    auto *request = static_cast<ShellLaunch *>(userData);
    GError *error = nullptr;
    GDBusConnection *connection = g_bus_get_finish(result, &error);
    if (connection == nullptr) {
        const std::string message = error != nullptr ? error->message : "unavailable";
        g_clear_error(&error);
        launchRevealFallback(request, message.c_str());
        return;
    }
    const char *items[] = {request->itemURI, nullptr};
    g_dbus_connection_call(
        connection,
        "org.freedesktop.FileManager1",
        "/org/freedesktop/FileManager1",
        "org.freedesktop.FileManager1",
        "ShowItems",
        g_variant_new("(^ass)", items, ""),
        nullptr,
        G_DBUS_CALL_FLAGS_NONE,
        -1,
        nullptr,
        revealCallFinished,
        request
    );
    g_object_unref(connection);
}

bool dispatchValidatedReveal(ProductFrontend *frontend, const std::string &validatedPath = {})
{
    const auto item = selectedListItem(frontend);
    if (!item || item->aggregate || frontend->authorizedRoot == nullptr
        || (validatedPath.empty() && frontend->lifecycle.validatedInspectionNode().value_or(0) != item->id)) {
        return false;
    }
    GFile *target = validatedPath.empty() ? resolvedSelectedTarget(frontend, *item)
        : g_file_new_for_path(validatedPath.c_str());
    if (target == nullptr) return false;
    GFile *folder = g_file_get_parent(target);
    if (folder == nullptr) {
        folder = G_FILE(g_object_ref(frontend->authorizedRoot));
    }
    char *itemURI = g_file_get_uri(target);
    char *folderURI = g_file_get_uri(folder);
    bool dispatched = false;
    if (itemURI != nullptr && folderURI != nullptr) {
        auto *launch = new ShellLaunch{frontend, frontend->alive, frontend->inspectionRequest,
            itemURI, folderURI, {}};
        itemURI = nullptr;
        folderURI = nullptr;
        g_bus_get(G_BUS_TYPE_SESSION, nullptr, revealBusReady, launch);
        dispatched = true;
    }
    g_free(itemURI);
    g_free(folderURI);
    g_object_unref(folder);
    g_object_unref(target);
    return dispatched;
}

bool dispatchValidatedOpen(ProductFrontend *frontend, const std::string &validatedPath = {})
{
    const auto item = selectedListItem(frontend);
    if (!item || item->aggregate || frontend->authorizedRoot == nullptr
        || (validatedPath.empty() && frontend->lifecycle.validatedInspectionNode().value_or(0) != item->id)) {
        return false;
    }
    GFile *target = validatedPath.empty() ? resolvedSelectedTarget(frontend, *item)
        : g_file_new_for_path(validatedPath.c_str());
    if (target == nullptr) return false;
    char *uri = g_file_get_uri(target);
    bool dispatched = false;
    if (uri != nullptr) {
        auto *launch = new ShellLaunch{frontend, frontend->alive, frontend->inspectionRequest,
            uri, nullptr, {}};
        uri = nullptr;
        launchDefaultForURI(launch, launch->itemURI);
        dispatched = true;
    }
    g_free(uri);
    g_object_unref(target);
    return dispatched;
}

gboolean acceptInspection(gpointer userData)
{
    std::unique_ptr<PendingSnapshot> pending(static_cast<PendingSnapshot *>(userData));
    if (!*pending->alive) return G_SOURCE_REMOVE;
    auto *frontend = pending->frontend;
    JsonParser parser;
    if (!json_parser_load_from_data(&parser, pending->json.c_str(), pending->json.size())) return G_SOURCE_REMOVE;
    JsonObject *result = json_node_get_object(json_parser_get_root(&parser));
    const auto request = static_cast<std::uint64_t>(json_object_get_int_member(result, "request"));
    const auto node = static_cast<std::uint32_t>(json_object_get_int_member(result, "node"));
    if (request == frontend->inspectionRequest && node == frontend->selectedNode
        && (node != 0 || !frontend->treeWorkspace.enabled() || (frontend->treeWorkspace.state()
            && frontend->treeWorkspace.state()->selected == node))) {
        const bool reveal = frontend->pendingReveal == node;
        const bool open = frontend->pendingOpen == node;
        frontend->pendingReveal.reset();
        frontend->pendingOpen.reset();
        const char *path = json_object_has_member(result, "path")
            ? json_object_get_string_member(result, "path") : nullptr;
        if (path && *path) {
            if (reveal) dispatchValidatedReveal(frontend, path);
            else if (open) dispatchValidatedOpen(frontend, path);
        } else {
            if (frontend->statusDescription && json_object_has_member(result, "errorMessage")) {
                JsonNode *error = json_object_get_member(result, "errorMessage");
                const auto text = diskit_message(error, T_("inspection.item-unavailable"));
                // A refused Open or Reveal names its action, with the refusal's
                // own cause (its nested detail) as the detail, as WinUI's tree
                // shows it.
                JsonObject *message = JSON_NODE_HOLDS_OBJECT(error) ? json_node_get_object(error) : nullptr;
                JsonObject *messages = message && json_object_has_member(message, "messages")
                    ? json_object_get_object_member(message, "messages") : nullptr;
                const auto cause = messages && json_object_has_member(messages, "detail")
                    ? diskit_message(json_object_get_member(messages, "detail"), text) : text;
                frontend->launchFailure = open ? F_("inspection.open-failed", {{"detail", cause}})
                    : reveal ? F_("inspection.reveal-failed", {{"detail", cause}}) : text;
                showStatusDescription(frontend);
            }
        }
    }
    return G_SOURCE_REMOVE;
}

void inspectionCallback(void *context, const std::uint8_t *bytes, std::size_t count)
{
    if (!context || !bytes) return;
    auto *frontend = static_cast<ProductFrontend *>(context);
    auto *pending = new PendingSnapshot{frontend, frontend->alive,
        std::string(reinterpret_cast<const char *>(bytes), count), nullptr};
    // Never run native action dispatch synchronously inside a bridge callback.
    g_idle_add_full(G_PRIORITY_DEFAULT, acceptInspection, pending, nullptr);
}

void revealRequested(GtkButton *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (!canRequestReveal(frontend)) return;
    clearLaunchFailure(frontend);
    if (frontend->session == nullptr && frontend->lifecycle.validatedInspectionNode().value_or(0)
        == frontend->selectedNode) {
        dispatchValidatedReveal(frontend);
        return;
    }
    frontend->pendingOpen.reset();
    frontend->pendingReveal = frontend->selectedNode;
    if (frontend->session != nullptr) {
        du_frontend_inspect(frontend->session, frontend->selectedNode,
            ++frontend->inspectionRequest, inspectionCallback, frontend);
    }
}

void clearItemDetails(ProductFrontend *frontend);

// Whether the details shown, asked for or waiting out the hover delay are the
// chart's own, not a tree row's.
bool hasChartDetails(const ProductFrontend *frontend)
{
    return frontend->detailAnchor == frontend->chart
        || (frontend->hoverDetailsSource && frontend->hoverAnchor == frontend->chart);
}
void selectNode(ProductFrontend *frontend, std::uint32_t id, bool activate, bool dispatch = true, bool updateActions = true);

// Open View Here runs the double-click action, the shared activation; it is
// enabled only where that would change the view (D4). Treemap reads the
// retained tree's answer; the other surfaces ask the core with the selected
// item's metadata.
bool canOpenSelectedView(ProductFrontend *frontend)
{
    if (frontend->treeWorkspace.enabled()) {
        const auto &actions = frontend->treeWorkspace.actions();
        return actions && actions->node == frontend->selectedNode && actions->openView;
    }
    const auto item = selectedListItem(frontend);
    return item && du_frontend_can_open_view(item->id, item->parent, item->id != 0, item->kind.c_str(),
        frontend->lifecycle.focusedNode(), item->aggregate);
}

// Whether the selection's item actions are final: without the tree workspace
// they are local; with it, its answer for the selected item has arrived, or
// none is on its way.
bool itemActionsSettled(ProductFrontend *frontend)
{
    const auto &workspace = frontend->treeWorkspace;
    if (!workspace.enabled() || !frontend->session) return true;
    const auto &actions = workspace.actions();
    if (actions && actions->node == frontend->selectedNode) return true;
    const auto &state = workspace.state();
    return state && state->selected == frontend->selectedNode && !workspace.actionsAwaited();
}

// Closes the item menu. One still waiting for its item's actions was never
// shown, so GTK sends it no "closed": it is dropped here.
void closeItemMenu(ProductFrontend *frontend)
{
    if (!frontend->itemMenu) return;
    if (!frontend->itemMenuWait) { gtk_popover_popdown(GTK_POPOVER(frontend->itemMenu)); return; }
    g_clear_handle_id(&frontend->itemMenuWait, g_source_remove);
    gtk_widget_unparent(std::exchange(frontend->itemMenu, nullptr));
}

GtkWidget *showRevealContextMenu(
    ProductFrontend *frontend,
    GtkWidget *anchor,
    double x,
    double y
)
{
    if (anchor == nullptr) return nullptr;
    clearItemDetails(frontend);
    closeItemMenu(frontend);
    GtkWidget *popover = gtk_popover_new();
    GtkWidget *content = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    GtkWidget *reveal = diskit_identified_button("item.menu.reveal", T_("reveal.context-menu"));
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(reveal),
        GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
        T_("reveal.tooltip"),
        -1
    );
    g_object_set_data(G_OBJECT(reveal), "diskit-context-popover", popover);
    g_signal_connect(
        reveal,
        "clicked",
        G_CALLBACK(+[](GtkButton *button, gpointer data) {
            auto *owner = static_cast<ProductFrontend *>(data);
            auto *menu = GTK_POPOVER(g_object_get_data(
                G_OBJECT(button),
                "diskit-context-popover"
            ));
            gtk_popover_popdown(menu);
            revealRequested(nullptr, owner);
        }),
        frontend
    );
    // A file-type group's menu starts with the entry that opens its group page,
    // or closes the page when one is open; the Other types remainder has no
    // page of its own (D7).
    const auto *chartItem = frontend->chartModel.item(frontend->selectedNode);
    if (chartItem && chartItem->kind == "fileTypeGroup") {
        const bool close = !frontend->lifecycle.fileTypeGroup().empty();
        const auto &types = frontend->lifecycle.fileTypes();
        auto *entry = diskit_identified_button(close ? "item.menu.close-type" : "item.menu.open-type",
            T_(close ? "graph.types.all" : "graph.types.open"));
        gtk_widget_set_sensitive(entry, close || chartItem->depth > 1 || std::any_of(types.begin(), types.end(),
            [chartItem](const auto &row) { return row.type == chartItem->type; }));
        g_object_set_data(G_OBJECT(entry), "diskit-context-popover", popover);
        g_object_set_data(G_OBJECT(entry), "diskit-close-type", GINT_TO_POINTER(close));
        g_signal_connect(entry, "clicked", G_CALLBACK(+[](GtkButton *button, gpointer data) {
            auto *owner = static_cast<ProductFrontend *>(data);
            gtk_popover_popdown(GTK_POPOVER(g_object_get_data(G_OBJECT(button), "diskit-context-popover")));
            if (!owner->session) return;
            if (g_object_get_data(G_OBJECT(button), "diskit-close-type")) du_frontend_file_type_group(owner->session, "", 0);
            else du_frontend_select(owner->session, owner->selectedNode, true);
        }), frontend);
        gtk_box_append(GTK_BOX(content), entry);
    }
    const auto *row = frontend->lifecycle.listItem(frontend->selectedNode);
    const bool isAggregate = frontend->lifecycle.listMode() == "ranked" && ((row && row->aggregate) ||
        // While the chart holds this visualization version, its items are the
        // visualization, and chartItem is the selected node's item there.
        (frontend->chartItemsVersion == frontend->lifecycle.visualizationVersion() ? chartItem && chartItem->aggregate
            : std::any_of(frontend->lifecycle.visualization().begin(), frontend->lifecycle.visualization().end(),
                [frontend](const auto &item) { return item.id == frontend->selectedNode && item.aggregate; })));
    if (isAggregate) {
        // A Smaller Objects group's entry opens its member page, or closes it
        // as Collapse when that group's page is open (D6).
        const auto &page = frontend->lifecycle.aggregatePage();
        const bool collapse = page.pages > 0 && page.id == frontend->selectedNode;
        auto *expand = diskit_identified_button(collapse ? "item.menu.collapse" : "item.menu.expand",
            T_(collapse ? "aggregate.collapse" : "aggregate.expand"));
        g_object_set_data(G_OBJECT(expand), "diskit-context-popover", popover);
        g_object_set_data(G_OBJECT(expand), "diskit-collapse", GINT_TO_POINTER(collapse));
        g_signal_connect(expand, "clicked", G_CALLBACK(+[](GtkButton *button, gpointer data) {
            auto *owner = static_cast<ProductFrontend *>(data);
            gtk_popover_popdown(GTK_POPOVER(g_object_get_data(G_OBJECT(button), "diskit-context-popover")));
            if (!owner->session) return;
            if (g_object_get_data(G_OBJECT(button), "diskit-collapse")) du_frontend_aggregate_page(owner->session, 0, -1);
            else du_frontend_aggregate_page(owner->session, owner->selectedNode, 0);
        }), frontend);
        gtk_box_append(GTK_BOX(content), expand);
    }
    // Every surface's item menu (D4): Open View Here, the double-click action,
    // then Open and Reveal, a separator and the Gather entry. An entry that
    // cannot apply is disabled, never hidden; every entry closes the menu.
    auto *view = diskit_identified_button("item.menu.open-view", T_("navigation.open-view"));
    g_signal_connect(view, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *owner = static_cast<ProductFrontend *>(data);
        if (canOpenSelectedView(owner)) {
            if (owner->treeWorkspace.enabled()) owner->treeWorkspace.openView(owner->selectedNode);
            else selectNode(owner, owner->selectedNode, true, true);
        }
        if (owner->itemMenu) gtk_popover_popdown(GTK_POPOVER(owner->itemMenu));
    }), frontend);
    gtk_box_append(GTK_BOX(content), view);
    g_object_set_data(G_OBJECT(popover), "diskit-context-view", view);
    auto *open = diskit_identified_button("item.menu.open", T_("open.label"));
    g_signal_connect(open, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *owner = static_cast<ProductFrontend *>(data);
        openRequested(nullptr, owner);
        if (owner->itemMenu) gtk_popover_popdown(GTK_POPOVER(owner->itemMenu));
    }), frontend);
    gtk_box_append(GTK_BOX(content), open);
    g_object_set_data(G_OBJECT(popover), "diskit-context-open", open);
    gtk_box_append(GTK_BOX(content), reveal);
    gtk_box_append(GTK_BOX(content), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL));
    GtkWidget *gather = diskit_identified_button("item.menu.gather", T_("gathered.add"));
    g_signal_connect(gather, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *frontend = static_cast<ProductFrontend *>(data);
        gatherRequested(frontend, frontend->selectedNode);
        if (frontend->itemMenu) gtk_popover_popdown(GTK_POPOVER(frontend->itemMenu));
    }), frontend);
    gtk_box_append(GTK_BOX(content), gather);
    g_object_set_data(G_OBJECT(popover), "diskit-context-gather", gather);

    // Use a neutral resting appearance for every action. GTK provides hover,
    // pressed and keyboard-focus feedback for each individual flat button.
    for (auto *action = gtk_widget_get_first_child(content); action; action = gtk_widget_get_next_sibling(action))
        if (GTK_IS_BUTTON(action)) gtk_widget_add_css_class(action, "flat");
    gtk_popover_set_child(GTK_POPOVER(popover), content);
    const GdkRectangle point = {
        static_cast<int>(std::round(x)),
        static_cast<int>(std::round(y)),
        1,
        1
    };
    gtk_popover_set_pointing_to(GTK_POPOVER(popover), &point);
    gtk_widget_set_parent(popover, anchor);
    // The Gather entry's label follows the item's actions, which can arrive
    // after the menu opens, and GTK closes an open popover its content
    // outgrows (gtk_popover_native_layout): the menu takes the width of the
    // entry's widest label from the start.
    int widest = 0;
    for (const char *key : {"gathered.add", "gathered.remove", "gathered.included"}) {
        gtk_button_set_label(GTK_BUTTON(gather), T_(key));
        int natural = 0;
        gtk_widget_measure(content, GTK_ORIENTATION_HORIZONTAL, -1, nullptr, &natural, nullptr, nullptr);
        widest = std::max(widest, natural);
    }
    gtk_widget_set_size_request(content, widest, -1);
    g_signal_connect(
        popover,
        "closed",
        G_CALLBACK(+[](GtkPopover *menu, gpointer data) {
            auto *owner = static_cast<ProductFrontend *>(data);
            if (owner->itemMenu == GTK_WIDGET(menu)) owner->itemMenu = nullptr;
            // GTK may still restore focus/use the popup after emitting closed.
            // Keep it alive until that native signal/input stack has unwound.
            g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, +[](gpointer widget) -> gboolean {
                if (gtk_widget_get_parent(GTK_WIDGET(widget))) gtk_widget_unparent(GTK_WIDGET(widget));
                return G_SOURCE_REMOVE;
            }, g_object_ref(menu), g_object_unref);
        }),
        frontend
    );
    // A row replaced while its menu is open (Gather Item refreshes the ranked
    // rows) disposes the menu without "closed"; never keep a pointer to it.
    // The menu can outlive the window, so this checks the frontend is alive.
    using MenuOwner = std::pair<ProductFrontend *, std::shared_ptr<bool>>;
    g_signal_connect_data(
        popover,
        "destroy",
        G_CALLBACK(+[](GtkWidget *menu, gpointer data) {
            const auto *owner = static_cast<MenuOwner *>(data);
            if (*owner->second && owner->first->itemMenu == menu) {
                owner->first->itemMenu = nullptr;
                g_clear_handle_id(&owner->first->itemMenuWait, g_source_remove);
            }
        }),
        new MenuOwner(frontend, frontend->alive),
        +[](gpointer data, GClosure *) { delete static_cast<MenuOwner *>(data); },
        static_cast<GConnectFlags>(0)
    );
    frontend->itemMenu = popover;
    frontend->itemMenuNode = frontend->selectedNode;
    frontend->itemMenuContext = frontend->treeWorkspace.state();
    g_object_set_data(G_OBJECT(popover), "diskit-context-reveal", reveal);
    // Sets Open View Here, Open, Reveal and Gather, each from one answer,
    // before the menu shows.
    updateItemActions(frontend);
    // The Gather entry follows the tree workspace's actions, which for an item
    // the menu's own click selected arrive after it: the menu opens when they
    // do, with its real label and state from its first frame.
    // simplified: an answer that never comes is waited for 500 ms, then the
    // menu opens with the entries it has. Upgrade path: a reply, or a refusal
    // the window sees, for every selection the core does not take.
    if (itemActionsSettled(frontend)) gtk_popover_popup(GTK_POPOVER(popover));
    else frontend->itemMenuWait = g_timeout_add(500, +[](gpointer data) -> gboolean {
        auto *owner = static_cast<ProductFrontend *>(data);
        owner->itemMenuWait = 0;
        if (owner->itemMenu) gtk_popover_popup(GTK_POPOVER(owner->itemMenu));
        return G_SOURCE_REMOVE;
    }, frontend);
    return popover;
}

void updateItemActions(ProductFrontend *frontend)
{
    // One answer for every Open and Reveal entry (Open's check is Reveal's):
    // nothing below changes it.
    std::optional<std::uint32_t> looked;
    const bool inspect = canRequestReveal(frontend, &looked);
    for (auto *button : {frontend->open, frontend->reveal, frontend->revealSecondary})
        if (button) gtk_widget_set_sensitive(button, inspect);
    if (frontend->details) updateSelectionDetails(frontend, frontend->selectedNode);
    updateItemMenu(frontend, inspect, looked);
}

// The open item menu, from the selection's Reveal answer and, when looked up,
// its item actions; closed when its node or context is no longer current.
void updateItemMenu(ProductFrontend *frontend, bool inspect, std::optional<std::uint32_t> looked)
{
    auto *menu = frontend->itemMenu;
    if (!menu) return;
    const auto &state = frontend->treeWorkspace.state();
    if (frontend->itemMenuNode != frontend->selectedNode || (frontend->itemMenuContext
        && (!state || !state->sameContext(*frontend->itemMenuContext)))) {
        closeItemMenu(frontend); return;
    }
    auto button = [menu](const char *key) { return GTK_WIDGET(g_object_get_data(G_OBJECT(menu), key)); };
    for (const char *key : {"diskit-context-open", "diskit-context-reveal"})
        if (auto *widget = button(key)) gtk_widget_set_sensitive(widget, inspect);
    const auto flags = looked ? *looked : itemActions(frontend, frontend->selectedNode);
    if (auto *gather = button("diskit-context-gather")) {
        gtk_button_set_label(GTK_BUTTON(gather), T_((flags & 8U) ? "gathered.included"
            : (flags & 4U) ? "gathered.remove" : "gathered.add"));
        // eligibleGatherNode's answer, from the flags just looked up.
        gtk_widget_set_sensitive(gather, frontend->session && (flags & DU_ITEM_GATHER));
    }
    if (auto *view = button("diskit-context-view")) gtk_widget_set_sensitive(view, canOpenSelectedView(frontend));
    if (frontend->itemMenuWait && itemActionsSettled(frontend)) {
        g_clear_handle_id(&frontend->itemMenuWait, g_source_remove);
        gtk_popover_popup(GTK_POPOVER(menu));
    }
}

void openRequested(GtkButton *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (!canRequestOpen(frontend)) return;
    clearLaunchFailure(frontend);
    if (frontend->session == nullptr && frontend->lifecycle.validatedInspectionNode().value_or(0)
        == frontend->selectedNode) {
        dispatchValidatedOpen(frontend);
        return;
    }
    frontend->pendingReveal.reset();
    frontend->pendingOpen = frontend->selectedNode;
    if (frontend->session != nullptr) {
        du_frontend_inspect(frontend->session, frontend->selectedNode,
            ++frontend->inspectionRequest, inspectionCallback, frontend);
    }
}

void syncRankedSelection(ProductFrontend *frontend, std::uint32_t id)
{
    guint selected = GTK_INVALID_LIST_POSITION;
    for (guint position = 0;
         position < g_list_model_get_n_items(G_LIST_MODEL(frontend->rows));
         ++position) {
        if (rowIDAt(frontend, position) == id) {
            selected = position;
            break;
        }
    }
    frontend->applyingSelection = true;
    gtk_single_selection_set_selected(frontend->selection, selected);
    frontend->applyingSelection = false;
}

// Without updateActions, the details, Reveal and Open are left to the caller,
// which sets them once after its own updates (updateResults, an item menu).
void selectNode(
    ProductFrontend *frontend,
    std::uint32_t id,
    bool activate,
    bool dispatch,
    bool updateActions
)
{
    if (id == 0 && !frontend->treeWorkspace.enabled()) return;
    // Opening the item of a pending Gather click, by a double-click or Enter,
    // cancels its toggle (D1).
    if (activate) cancelGatherClick(frontend, id);
    if (dispatch) g_clear_handle_id(&frontend->deselectClickSource, g_source_remove);
    if (frontend->itemMenu && frontend->itemMenuNode != id) closeItemMenu(frontend);
    // A dispatched or changed selection ends the Open or Reveal on its way,
    // its validation and its launch, whose failure would follow it.
    if (dispatch || frontend->selectedNode != id) {
        ++frontend->inspectionRequest;
        frontend->pendingReveal.reset();
        frontend->pendingOpen.reset();
    }
    frontend->selectedNode = id;
    frontend->chartModel.setSelected(id);
    queueChartDraw(frontend);
    syncRankedSelection(frontend, id);
    if (dispatch && frontend->session != nullptr) {
        du_frontend_select(frontend->session, id, activate);
    }
    if (!updateActions) return;
    updateSelectionDetails(frontend, id);
    // One answer for Reveal and Open (Open's check is Reveal's).
    const bool inspect = canRequestReveal(frontend);
    if (frontend->reveal != nullptr) {
        gtk_widget_set_sensitive(frontend->reveal, inspect);
    }
    if (frontend->revealSecondary != nullptr) {
        gtk_widget_set_sensitive(frontend->revealSecondary, inspect);
    }
    if (frontend->open != nullptr) {
        gtk_widget_set_sensitive(frontend->open, inspect);
    }
}

void drawChart(GtkDrawingArea *, cairo_t *context, int width, int height, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    GdkRGBA foreground;
    gtk_widget_get_color(frontend->chart, &foreground);
    frontend->chartModel.setForeground(
        foreground.red,
        foreground.green,
        foreground.blue,
        foreground.alpha
    );
    // The gathered items' band takes the theme's highlight colour, or the text
    // colour under a theme that does not name one. GTK 4 deprecates the lookup
    // without another way to read a theme's colour.
    GdkRGBA accent = foreground;
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    gtk_style_context_lookup_color(gtk_widget_get_style_context(frontend->chart), "theme_selected_bg_color", &accent);
    G_GNUC_END_IGNORE_DEPRECATIONS
    frontend->chartModel.setAccent(accent.red, accent.green, accent.blue);
    // The context's font description changes only with its serial.
    auto *textContext = gtk_widget_get_pango_context(frontend->chart);
    if (const auto serial = pango_context_get_serial(textContext); serial != frontend->chartFontSerial) {
        frontend->chartFontSerial = serial;
        frontend->chartModel.setFont(pango_context_get_font_description(textContext));
    }
    frontend->chartModel.setWorkspaceSelection(frontend->lifecycle.selectedNode(), frontend->treeWorkspace.selectionAncestry());
    const auto &types = frontend->treeWorkspace.types();
    static const std::map<std::uint32_t, std::string> noRegions;
    frontend->chartModel.setTypeRegions(types ? types->regions : noRegions);
    frontend->chartModel.render(
        context,
        static_cast<double>(width),
        static_cast<double>(height),
        gtk_widget_get_pango_context(frontend->chart)
    );
    // The resize preview moves the map's items, so it closes the map's own
    // details, shown or waiting out the hover delay. A tree row's card stays,
    // with its reply still on the way: the selection note below the map can
    // resize it while that card is asked for.
    if (frontend->chartModel.resizePending() && hasChartDetails(frontend)) clearItemDetails(frontend);
    if (frontend->selectionDisclosure) {
        const auto disclosure = frontend->chartModel.selectionDisclosure();
        gtk_label_set_text(GTK_LABEL(frontend->selectionDisclosure), disclosure.c_str());
        // The full note on hover: the Treemap's map pane can shrink below the
        // note's width, which clips it, and the details card can cover it.
        // Set only on a change, since a set queries the tooltip
        // again; an empty note clears it.
        const char *tooltip = gtk_widget_get_tooltip_text(frontend->selectionDisclosure);
        if (disclosure != (tooltip ? tooltip : ""))
            gtk_widget_set_tooltip_text(frontend->selectionDisclosure, disclosure.c_str());
    }
}

void clearItemDetails(ProductFrontend *frontend)
{
    // With no card shown, waiting or asked for there is nothing to clear; the
    // overlay's motions, hovers, snapshots and presentation changes call here
    // often with none.
    if (!frontend->hoverDetailsSource && !frontend->detailAnchor
        && !(frontend->itemDetails && gtk_widget_get_visible(frontend->itemDetails->card()))) return;
    g_clear_handle_id(&frontend->hoverDetailsSource, g_source_remove);
    if (frontend->detailAnchor) gtk_accessible_reset_property(GTK_ACCESSIBLE(frontend->detailAnchor), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION);
    frontend->detailNode.reset(); frontend->detailAnchor = nullptr;
    frontend->treeWorkspace.clearDetails();
    if (frontend->itemDetails) frontend->itemDetails->clear();
}

void updateItemDetails(ProductFrontend *frontend)
{
    if (!frontend->itemDetails) return;
    const auto &details = frontend->treeWorkspace.details();
    if (!details && frontend->detailNode && frontend->treeWorkspace.failedDetails() == frontend->detailNode && frontend->detailAnchor) {
        // A failed reply is presented, never left as a blank card; an entry retries it.
        const char *text = T_("workspace.path-unavailable");
        frontend->itemDetails->show(frontend->detailAnchor, frontend->detailX, frontend->detailY, text);
        gtk_accessible_update_property(GTK_ACCESSIBLE(frontend->detailAnchor), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, text, -1);
        return;
    }
    if (!details || details->node != frontend->detailNode || !frontend->detailAnchor) {
        frontend->itemDetails->clear();
        if (frontend->detailAnchor) gtk_accessible_reset_property(GTK_ACCESSIBLE(frontend->detailAnchor), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION);
        return;
    }
    auto text = diskit_retained_details(*details, frontend->treeWorkspace.metric());
    const auto match = frontend->chartModel.typeMatch(details->node);
    const auto &types = frontend->treeWorkspace.types();
    if (match == "partial" && types && types->regionTotals.contains(details->node)) {
        const auto &totals = types->regionTotals.at(details->node);
        char *matching = g_format_size(totals.matching), *total = g_format_size(totals.total);
        text += '\n' + F_("workspace.type-partial", {{"matching", matching}, {"total", total}});
        g_free(matching); g_free(total);
    } else if (match == "unknown") text += '\n' + std::string(T_("workspace.type-unknown"));
    frontend->itemDetails->show(frontend->detailAnchor, frontend->detailX, frontend->detailY, text);
    gtk_accessible_update_property(GTK_ACCESSIBLE(frontend->detailAnchor), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, text.c_str(), -1);
}

// `retry` marks a deliberate focus or hover entry, which may retry a failed reply.
void requestItemDetails(ProductFrontend *frontend, std::optional<std::uint32_t> node,
                        GtkWidget *anchor, double x, double y, bool retry = false)
{
    // A direct request supersedes a hover's pending one.
    g_clear_handle_id(&frontend->hoverDetailsSource, g_source_remove);
    if (!frontend->treeWorkspace.enabled() || !node || !frontend->itemDetails
        || (frontend->itemMenu && gtk_widget_get_visible(frontend->itemMenu))) { clearItemDetails(frontend); return; }
    if (frontend->detailAnchor && frontend->detailAnchor != anchor)
        gtk_accessible_reset_property(GTK_ACCESSIBLE(frontend->detailAnchor), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION);
    frontend->detailNode = node; frontend->detailAnchor = anchor; frontend->detailX = x; frontend->detailY = y;
    const auto *item = anchor == frontend->chart ? frontend->chartModel.item(*node) : nullptr;
    if (item && item->aggregate) {
        frontend->treeWorkspace.clearDetails();
        char *size = g_format_size(item->bytes);
        auto text = F_("selection.details", {{"name", item->name}, {"kind", diskit_item_kind(item->kind)}, {"size", size}})
            + '\n' + T_(frontend->lifecycle.listMode() == "fileType" ? "workspace.detail-type" : "workspace.detail-aggregate");
        g_free(size);
        frontend->itemDetails->show(anchor, x, y, text);
        gtk_accessible_update_property(GTK_ACCESSIBLE(anchor), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, text.c_str(), -1);
    } else {
        frontend->treeWorkspace.requestDetails(node, retry);
        updateItemDetails(frontend);
    }
}

// Hover asks for the details card after the hover delay, as a native tooltip
// waits (D14); a card already shown follows the pointer at once. The delay is
// GTK 4's own tooltip hover delay, 500 ms, for which GTK 4 has no setting.
void hoverItemDetails(ProductFrontend *frontend, std::optional<std::uint32_t> node,
                      GtkWidget *anchor, double x, double y, bool retry = false)
{
    // GTK repeats a motion at the pointer's unchanged place after the card's
    // overlay changes, which is no movement.
    const bool unmoved = anchor == frontend->pointerAnchor && x == frontend->pointerX && y == frontend->pointerY;
    frontend->pointerAnchor = anchor; frontend->pointerX = x; frontend->pointerY = y;
    if (anchor == frontend->dismissedAnchor && x == frontend->dismissedX && y == frontend->dismissedY) return;
    frontend->dismissedAnchor = nullptr;
    // A card shown or asked for away from the pointer, as the keyboard's at
    // (16, 16), stays put until the pointer moves.
    if (unmoved && frontend->detailAnchor
        && !(anchor == frontend->detailAnchor && x == frontend->detailX && y == frontend->detailY)) return;
    // A motion where the card already shows this item changes nothing.
    if (node && node == frontend->detailNode && anchor == frontend->detailAnchor && x == frontend->detailX
        && y == frontend->detailY && frontend->itemDetails && gtk_widget_get_visible(frontend->itemDetails->card())) return;
    if (!node || !frontend->treeWorkspace.enabled()
        || (frontend->itemDetails && gtk_widget_get_visible(frontend->itemDetails->card()))) {
        requestItemDetails(frontend, node, anchor, x, y, retry);
        return;
    }
    // Motion restarts the delay; a pending entry's retry carries over.
    const bool pendingRetry = frontend->hoverDetailsSource != 0 && frontend->hoverRetry;
    g_clear_handle_id(&frontend->hoverDetailsSource, g_source_remove);
    frontend->hoverNode = node; frontend->hoverAnchor = anchor;
    frontend->hoverX = x; frontend->hoverY = y; frontend->hoverRetry = retry || pendingRetry;
    frontend->hoverDetailsSource = g_timeout_add(500, +[](gpointer data) -> gboolean {
        auto *owner = static_cast<ProductFrontend *>(data);
        owner->hoverDetailsSource = 0;
        requestItemDetails(owner, owner->hoverNode, owner->hoverAnchor, owner->hoverX, owner->hoverY, owner->hoverRetry);
        return G_SOURCE_REMOVE;
    }, frontend);
}

// Leaving the chart or turning the wheel over it closes its hover details,
// shown or pending (D14).
void closeChartDetails(ProductFrontend *frontend)
{
    g_clear_handle_id(&frontend->hoverDetailsSource, g_source_remove);
    if (frontend->detailAnchor == frontend->chart) clearItemDetails(frontend);
}

// The full path of a chart item or Results row, for hover text (D14): the scan
// folder, the breadcrumb names below it, then the chart ancestry or the row's
// folder; empty for a group, which has no path.
std::string itemPath(ProductFrontend *frontend, std::uint32_t id)
{
    const auto join = [](std::string base, const std::string &name) {
        if (!base.empty() && !name.empty()) base += (base.ends_with('/') ? "" : "/") + name;
        return base;
    };
    std::string focused = frontend->rootPath;
    const auto &breadcrumbs = frontend->lifecycle.breadcrumbs();
    for (std::size_t index = 1; index < breadcrumbs.size(); ++index) focused = join(focused, breadcrumbs[index].name);
    if (focused.empty()) return {};
    const auto pathless = [](const auto &item) { return item.aggregate || item.kind == "fileTypeGroup"; };
    const auto &chart = frontend->lifecycle.visualization();
    // While the chart holds this visualization version, its items are the
    // visualization, and its index finds them; else a linear search.
    const bool indexed = frontend->chartItemsVersion == frontend->lifecycle.visualizationVersion();
    const auto find = [frontend, indexed, &chart](std::uint32_t node) -> const DiskitHierarchyItem * {
        if (indexed) return frontend->chartModel.item(node);
        const auto found = std::find_if(chart.begin(), chart.end(), [node](const auto &item) { return item.id == node; });
        return found == chart.end() ? nullptr : &*found;
    };
    const auto focusedNode = frontend->lifecycle.focusedNode();
    if (const auto *item = find(id)) {
        if (id == focusedNode) return focused;
        if (pathless(*item)) return {};
        // A type-grouped file's chart parent is its group; it carries its folder.
        if (const auto *group = find(item->parent); group && group->kind == "fileTypeGroup")
            return join(join(focused, item->relativeParentPath), item->name);
        std::string names;
        for (std::size_t steps = 0; item && steps <= chart.size(); ++steps, item = find(item->parent)) {
            if (pathless(*item)) return {};
            names = names.empty() ? item->name : item->name + '/' + names;
            if (item->parent == focusedNode) return join(focused, names);
        }
        return {};
    }
    const auto *row = frontend->lifecycle.listItem(id);
    if (row == nullptr || pathless(*row)) return {};
    return join(join(focused, row->relativeParentPath), row->name);
}

// A Sunburst item's hover callout, its center's included: name, kind and size,
// then the full path, or what a group stands for (D14).
std::string itemCallout(ProductFrontend *frontend, const DiskitHierarchyItem &item)
{
    char *size = g_format_size(item.bytes);
    auto text = F_("selection.details", {{"name", item.name}, {"kind", diskit_item_kind(item.kind)}, {"size", size}});
    g_free(size);
    if (item.kind == "fileTypeGroup") return text + '\n' + T_("workspace.detail-type");
    if (item.aggregate) return text + '\n' + T_("workspace.detail-aggregate");
    const auto path = itemPath(frontend, item.id);
    return path.empty() ? text : text + '\n' + path;
}

// A Results row's hover text: its name and full path, or what a group stands
// for (D14).
std::string rowHoverText(ProductFrontend *frontend, std::uint32_t id)
{
    const auto *row = frontend->lifecycle.listItem(id);
    if (row == nullptr) return {};
    if (row->aggregate) return row->name + '\n' + T_("workspace.detail-aggregate");
    const auto path = itemPath(frontend, id);
    return path.empty() ? row->name : row->name + '\n' + path;
}

// The Sunburst hover callout, its center's included: a native tooltip, which
// waits GTK's hover delay and closes on leave, a press or a wheel turn (D14).
// The Treemap shows the details card instead.
gboolean chartQueryTooltip(GtkWidget *, int x, int y, gboolean keyboard, GtkTooltip *tooltip, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    const auto &chart = frontend->lifecycle.visualization();
    if (keyboard || frontend->treeWorkspace.enabled() || frontend->chartModel.resizePending() || chart.empty()) return FALSE;
    const auto id = frontend->chartModel.hitsSunburstCenter(x, y) ? std::optional(chart.front().id) : frontend->chartModel.hitNode(x, y);
    const auto *item = id ? frontend->chartModel.item(*id) : nullptr;
    if (item == nullptr) return FALSE;
    gtk_tooltip_set_text(tooltip, itemCallout(frontend, *item).c_str());
    return TRUE;
}

void chartKeyboardDetails(ProductFrontend *frontend, bool retry = false)
{
    if (!frontend->chartModel.resizePending())
        requestItemDetails(frontend, frontend->lifecycle.selectedNode().value_or(frontend->chartModel.current()), frontend->chart, 16, 16, retry);
}

bool requestParentNavigation(ProductFrontend *frontend)
{
    if (frontend->parent == nullptr || !gtk_widget_is_sensitive(frontend->parent)) {
        return false;
    }
    if (frontend->session != nullptr) du_frontend_parent(frontend->session);
    return true;
}

PressTarget pressTarget(ProductFrontend *frontend, std::uint32_t node)
{
    return {node, frontend->delivery, frontend->lifecycle.focusedNode()};
}

guint rankedDoubleClickInterval();

// The selection a chart click or Escape acts on: in the Treemap the shared
// one, whose view folder can be node 0; on the Sunburst the local one, which
// a click sets at once.
std::optional<std::uint32_t> chartSelection(ProductFrontend *frontend)
{
    if (frontend->treeWorkspace.enabled()) return frontend->lifecycle.selectedNode();
    return frontend->selectedNode != 0 ? std::optional(frontend->selectedNode) : std::nullopt;
}

// Deselects the chart's item: in the Treemap through the shared
// workspace, so the tree follows; on the Sunburst as the Results list clears.
void deselectChart(ProductFrontend *frontend)
{
    if (!frontend->treeWorkspace.command(3)) clearRankedSelection(frontend, true);
}

// A plain click on the selected Results or tree row: unselects it after the
// double-click interval, so opening the row never shows it unselected first.
void deselectAfterClick(ProductFrontend *frontend, std::uint32_t id)
{
    g_clear_handle_id(&frontend->deselectClickSource, g_source_remove);
    frontend->deselectClickNode = id;
    frontend->deselectClickSource = g_timeout_add(rankedDoubleClickInterval(), +[](gpointer data) -> gboolean {
        auto *owner = static_cast<ProductFrontend *>(data);
        owner->deselectClickSource = 0;
        if (chartSelection(owner) == owner->deselectClickNode) deselectChart(owner);
        return G_SOURCE_REMOVE;
    }, frontend);
}

// Runs a pending Gather click's toggle: the selection that joined it first,
// then its item; an item it removes is deselected, unless another has been
// selected since. The late toggles keep the selection.
void finishGatherClick(ProductFrontend *frontend)
{
    g_clear_handle_id(&frontend->gatherClickSource, g_source_remove);
    const auto companion = std::exchange(frontend->gatherClickCompanion, std::nullopt);
    const bool deselects = std::exchange(frontend->gatherClickDeselects, false);
    if (frontend->session == nullptr) return;
    if (companion) du_frontend_gather_toggle_preserving_selection(frontend->session, *companion);
    du_frontend_gather_toggle_preserving_selection(frontend->session, frontend->gatherClickNode);
    if (deselects && chartSelection(frontend) == frontend->gatherClickNode) deselectChart(frontend);
}

// A Gather click on a chart item, Results row or tree row (D1, "Select now,
// toggle after"): select the item at once and toggle it after the
// double-click interval, unless opening it first cancels the toggle
// (selectNode, or the tree's `opening`). The late toggle keeps the selection,
// so it never pulls the selection back from a later click elsewhere. A second
// Gather click on the pending item cancels both; one on another item toggles
// the earlier item at once, as on KDE. A tree row passes its kind
// (gatherCandidate). A chart's pointer click passes `chart`: one
// that adds its item gathers a gatherable, ungathered selection with it, but
// never the latest Gather click's item, whose own toggle may still be on its
// way; one that removes its item deselects it when the toggle runs. A tree
// row's pointer click passes `tree`: one that adds its row takes the
// selection the same way, and one that removes it keeps it selected.
// Returns false, doing nothing, for an item that cannot
// be gathered.
bool gatherClick(ProductFrontend *frontend, std::uint32_t id, const char *kind = nullptr, bool chart = false, bool tree = false)
{
    if (!gatherCandidate(frontend, id, kind)) return false;
    const bool repeat = frontend->gatherClickSource != 0 && frontend->gatherClickNode == id;
    if (frontend->gatherClickSource != 0 && !repeat) finishGatherClick(frontend);
    cancelGatherClick(frontend);
    const auto selected = chartSelection(frontend);
    selectNode(frontend, id, false);
    if (repeat) return true;
    const auto &gathered = frontend->lifecycle.gathered();
    const auto direct = [&gathered](std::uint32_t node) { return gatherContains(gathered.itemIDs, node); };
    const bool removes = direct(id);
    frontend->gatherClickDeselects = chart && removes;
    frontend->gatherClickCompanion.reset();
    if ((chart || tree) && !removes && selected && *selected != id && selected != frontend->lastGatherNode
        && !direct(*selected) && !gatherContains(gathered.covered, *selected) && gatherCandidate(frontend, *selected))
        frontend->gatherClickCompanion = selected;
    frontend->lastGatherNode = id;
    frontend->gatherClickNode = id;
    frontend->gatherClickSource = g_timeout_add(rankedDoubleClickInterval(), +[](gpointer data) -> gboolean {
        auto *owner = static_cast<ProductFrontend *>(data);
        owner->gatherClickSource = 0;
        finishGatherClick(owner);
        return G_SOURCE_REMOVE;
    }, frontend);
    return true;
}

// `gather` marks a press with Gather input that gathered nothing (a group,
// the scan root, or during a run): it only selects.
bool activateChartPoint(ProductFrontend *frontend, int presses, double x, double y, bool gather = false)
{
    if (frontend->chartModel.hitsSunburstCenter(x, y)) {
        // A double-click goes up one level, so its second press does nothing.
        return presses % 2 == 0 || requestParentNavigation(frontend);
    }
    const auto id = frontend->chartModel.hitNode(x, y);
    if (!id) return false;
    // GTK counts presses by time and distance: a multi-press that now hits
    // another item, or the same one after a scan or folder change, is a first press.
    const auto target = pressTarget(frontend, *id);
    if (presses >= 2 && frontend->chartLastPress != target) presses = 1;
    frontend->chartLastPress = target;
    // A plain repeat click on the selected item deselects it, the view folder
    // and groups included, and a second press still opens it (reversing D2 on the charts).
    const bool plain = presses == 1 && !gather;
    if (plain) frontend->lastGatherNode.reset();
    if (plain && chartSelection(frontend) == id) deselectChart(frontend);
    else if (presses == 1 && frontend->treeWorkspace.enabled()) frontend->treeWorkspace.command(7, *id);
    else selectNode(frontend, *id, presses >= 2);
    if (presses == 1) requestItemDetails(frontend, id, frontend->chart, x, y);
    else clearItemDetails(frontend);
    return true;
}

// The hover draws only its item's emphasis, so the chart redraws only when
// the hovered item changes: a motion, enter or leave that keeps it draws
// nothing new.
void hoverChart(ProductFrontend *frontend, std::optional<std::uint32_t> id)
{
    if (frontend->chartModel.hovered() == id) return;
    frontend->chartModel.setHovered(id);
    gtk_widget_queue_draw(frontend->chart);
}

void chartMotion(GtkEventControllerMotion *, double x, double y, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    const auto hit = frontend->chartModel.hitNode(x, y);
    hoverChart(frontend, hit);
    hoverItemDetails(frontend, hit, frontend->chart, x, y);
}

void chartEnter(GtkEventControllerMotion *, double x, double y, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    hoverItemDetails(frontend, frontend->chartModel.hitNode(x, y), frontend->chart, x, y, true);
}

void chartLeave(GtkEventControllerMotion *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    hoverChart(frontend, std::nullopt);
    closeChartDetails(frontend);
}

void chartPressed(GtkGestureClick *gesture, int presses, double x, double y, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    const auto modifiers = gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(gesture));
    const bool gather = presses == 1 && gatheringWithModifiers(frontend, modifiers);
    if (gather) {
        const auto id = frontend->chartModel.hitNode(x, y);
        if (id && gatherClick(frontend, *id, nullptr, true)) {
            // A second press on the item opens it (activateChartPoint).
            frontend->chartLastPress = pressTarget(frontend, *id);
            gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
            return;
        }
    }
    activateChartPoint(frontend, presses, x, y, gather);
    gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
}

void chartContextPressed(
    GtkGestureClick *gesture,
    int,
    double x,
    double y,
    gpointer userData
)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    const auto id = frontend->chartModel.hitNode(x, y);
    if (!id) return;
    selectNode(frontend, *id, false, true, false);
    showRevealContextMenu(frontend, frontend->chart, x, y);
    gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
}

gboolean chartKey(
    GtkEventControllerKey *,
    guint key,
    guint,
    GdkModifierType modifiers,
    gpointer userData
)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->chartModel.resizePending()) return FALSE;
    // The chart keyboard (D11), in both charts: the Menu key and Shift+F10
    // open the item menu; the arrows move to the next item and select it,
    // wrapping, and Home and End select the first and last; Enter opens.
    if (key == GDK_KEY_Menu || (key == GDK_KEY_F10 && (modifiers & GDK_SHIFT_MASK))) {
        if (frontend->lifecycle.selectedNode()) showRevealContextMenu(frontend, frontend->chart, 16, 16);
        return TRUE;
    }
    if (key == GDK_KEY_Left || key == GDK_KEY_Up || key == GDK_KEY_End) {
        const auto id = frontend->chartModel.moveCurrent(-1, key == GDK_KEY_End);
        selectNode(frontend, id, false);
        requestItemDetails(frontend, id, frontend->chart, 16, 16);
        return TRUE;
    }
    if (key == GDK_KEY_Right || key == GDK_KEY_Down || key == GDK_KEY_Home) {
        const auto id = frontend->chartModel.moveCurrent(1, key == GDK_KEY_Home);
        selectNode(frontend, id, false);
        requestItemDetails(frontend, id, frontend->chart, 16, 16);
        return TRUE;
    }
    // Space acts as a click on the current item: in Gather Items mode or with
    // Ctrl a Gather click, timed as the pointer's (D1), which only selects
    // what cannot be gathered; Shift does not gather.
    if (key == GDK_KEY_space || key == GDK_KEY_KP_Space) {
        const auto id = frontend->chartModel.current();
        const bool gather = (modifiers & GDK_CONTROL_MASK) != 0
            || gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(frontend->gatherMode));
        if (gather && gatherClick(frontend, id)) return TRUE;
        if (frontend->treeWorkspace.enabled()) frontend->treeWorkspace.command(7, id);
        else selectNode(frontend, id, false);
        return TRUE;
    }
    if (key == GDK_KEY_Return || key == GDK_KEY_KP_Enter) {
        selectNode(frontend, frontend->chartModel.current(), true);
        return TRUE;
    }
    return FALSE;
}

void chartFocusEnter(GtkEventControllerFocus *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    frontend->chartModel.setFocused(true);
    chartKeyboardDetails(frontend, true);
    gtk_widget_queue_draw(frontend->chart);
}

void chartFocusLeave(GtkEventControllerFocus *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    frontend->chartModel.setFocused(false);
    if (frontend->detailAnchor == frontend->chart) clearItemDetails(frontend);
    gtk_widget_queue_draw(frontend->chart);
}

void drawRowSwatch(GtkDrawingArea *area, cairo_t *context, int width, int height, gpointer)
{
    const int branch = GPOINTER_TO_INT(
        g_object_get_data(G_OBJECT(area), "diskit-row-branch")
    ) - 1;
    if (branch < 0) {
        cairo_set_source_rgba(context, 0.5, 0.5, 0.5, 0.35);
    } else {
        const double hue = std::fmod(0.08 + branch * 0.137, 1.0);
        const auto channel = [hue](double phase) {
            return std::clamp(0.52 + 0.22 * std::cos(2.0 * 3.141592653589793 * (hue + phase)), 0.0, 1.0);
        };
        cairo_set_source_rgb(context, channel(0.0), channel(2.0 / 3.0), channel(1.0 / 3.0));
    }
    cairo_rectangle(context, 0, 2, width, std::max(0, height - 4));
    cairo_fill(context);
}

bool activateRankedRow(
    ProductFrontend *frontend,
    guint position,
    int presses
)
{
    if (presses < 2) return false;
    const std::uint32_t id = rowIDAt(frontend, position);
    if (id == 0) return false;
    const gint64 now = g_get_monotonic_time();
    if (frontend->rankedLastActivationNode == id
        && frontend->rankedLastActivationMicros > 0
        && now - frontend->rankedLastActivationMicros <= 100'000) {
        return true;
    }
    frontend->rankedLastActivationNode = id;
    frontend->rankedLastActivationMicros = now;
    selectNode(frontend, id, true);
    return true;
}

guint rankedDoubleClickInterval()
{
    guint interval = 250;
    GtkSettings *settings = gtk_settings_get_default();
    if (settings != nullptr) {
        g_object_get(settings, "gtk-double-click-time", &interval, nullptr);
    }
    return std::max(1U, interval);
}

bool handleRankedRowPress(
    ProductFrontend *frontend,
    guint position,
    int presses,
    bool gather
)
{
    if (position == GTK_INVALID_LIST_POSITION) return false;
    const gint64 now = g_get_monotonic_time();
    const guint interval = rankedDoubleClickInterval();
    // A press repeats the last one, by GTK's count or by time, only on the
    // same item in the same scan and folder; otherwise it is a first press.
    const std::uint32_t id = rowIDAt(frontend, position);
    const auto target = pressTarget(frontend, id);
    const bool sameItem = id != 0 && frontend->rankedLastPress == target;
    const bool repeatedPress = sameItem && (presses >= 2
        || (frontend->rankedLastPressMicros > 0
            && now - frontend->rankedLastPressMicros
                <= static_cast<gint64>(interval) * 1'000));
    if (repeatedPress) {
        // The item stays the last press, so GTK's third press activates it again.
        frontend->rankedLastPressMicros = 0;
        return activateRankedRow(frontend, position, 2);
    }

    frontend->rankedLastPress = target;
    frontend->rankedLastPressMicros = now;
    if (gtk_single_selection_get_selected(frontend->selection) != position) {
        if (presses >= 2 && id != 0) {
            // GTK's row would activate on its own count of this press:
            // select the item here and claim the press instead.
            selectNode(frontend, id, false);
            return true;
        }
        return false;
    }

    // A plain press on the selected row unselects it, unless a second press
    // opens it. One with Gather input, on a row that cannot be gathered, only
    // selects, so it keeps the row.
    if (!gather && id != 0) deselectAfterClick(frontend, id);
    return true;
}

void rowSetup(GtkSignalListItemFactory *, GtkListItem *item, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    GtkWidget *swatch = gtk_drawing_area_new();
    gtk_widget_set_size_request(swatch, 4, 24);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(swatch), drawRowSwatch, nullptr, nullptr);
    GtkWidget *name = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(name), 0.0F);
    gtk_label_set_ellipsize(GTK_LABEL(name), PANGO_ELLIPSIZE_MIDDLE);
    gtk_widget_set_hexpand(name, TRUE);
    GtkWidget *kind = gtk_label_new("");
    gtk_widget_add_css_class(kind, "dim-label");
    GtkWidget *size = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(size), 1.0F);
    gtk_box_append(GTK_BOX(row), swatch);
    gtk_box_append(GTK_BOX(row), name);
    gtk_box_append(GTK_BOX(row), kind);
    gtk_box_append(GTK_BOX(row), size);
    g_object_set_data(G_OBJECT(row), "diskit-row-name", name);
    g_object_set_data(G_OBJECT(row), "diskit-row-kind", kind);
    g_object_set_data(G_OBJECT(row), "diskit-row-size", size);
    g_object_set_data(G_OBJECT(row), "diskit-row-swatch", swatch);
    gtk_list_item_set_activatable(item, TRUE);
    gtk_list_item_set_child(item, row);
    // Hovering a row highlights its item in the chart shown and shows its name
    // and path (D14); the row's hover style stays native.
    g_object_set_data(G_OBJECT(row), "diskit-row-item", item);
    gtk_widget_set_has_tooltip(row, TRUE);
    g_signal_connect(row, "query-tooltip", G_CALLBACK(+[](GtkWidget *widget, int, int, gboolean, GtkTooltip *tooltip, gpointer data) -> gboolean {
        auto *owner = static_cast<ProductFrontend *>(data);
        auto *listItem = GTK_LIST_ITEM(g_object_get_data(G_OBJECT(widget), "diskit-row-item"));
        const auto text = rowHoverText(owner, rowIDAt(owner, gtk_list_item_get_position(listItem)));
        if (text.empty()) return FALSE;
        gtk_tooltip_set_text(tooltip, text.c_str());
        return TRUE;
    }), frontend);
    GtkEventController *hover = gtk_event_controller_motion_new();
    g_signal_connect(hover, "enter", G_CALLBACK(+[](GtkEventControllerMotion *motion, double, double, gpointer data) {
        auto *owner = static_cast<ProductFrontend *>(data);
        auto *listItem = GTK_LIST_ITEM(g_object_get_data(
            G_OBJECT(gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(motion))), "diskit-row-item"));
        const std::uint32_t id = rowIDAt(owner, gtk_list_item_get_position(listItem));
        hoverChart(owner, id != 0 ? std::optional(id) : std::nullopt);
    }), frontend);
    g_signal_connect(hover, "leave", G_CALLBACK(+[](GtkEventControllerMotion *, gpointer data) {
        hoverChart(static_cast<ProductFrontend *>(data), std::nullopt);
    }), frontend);
    gtk_widget_add_controller(row, hover);
}

void rowBind(GtkSignalListItemFactory *, GtkListItem *item, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    GtkWidget *row = gtk_list_item_get_child(item);
    auto *object = GTK_STRING_OBJECT(gtk_list_item_get_item(item));
    const auto &fields = frontend->rowFields;
    if (splitRow(gtk_string_object_get_string(object), frontend->rowFields) < 8) return;
    GtkWidget *name = GTK_WIDGET(g_object_get_data(G_OBJECT(row), "diskit-row-name"));
    GtkWidget *kind = GTK_WIDGET(g_object_get_data(G_OBJECT(row), "diskit-row-kind"));
    GtkWidget *size = GTK_WIDGET(g_object_get_data(G_OBJECT(row), "diskit-row-size"));
    GtkWidget *swatch = GTK_WIDGET(g_object_get_data(G_OBJECT(row), "diskit-row-swatch"));
    const std::uint32_t id = static_cast<std::uint32_t>(g_ascii_strtoull(fields[0].c_str(), nullptr, 10));
    const std::uint32_t parent = static_cast<std::uint32_t>(g_ascii_strtoull(fields[1].c_str(), nullptr, 10));
    const DiskitHierarchyItem *chartItem = frontend->chartModel.item(id);
    if (chartItem == nullptr) chartItem = frontend->chartModel.item(parent);
    g_object_set_data(
        G_OBJECT(swatch),
        "diskit-row-branch",
        GINT_TO_POINTER(chartItem != nullptr ? chartItem->branch + 1 : 0)
    );
    gtk_widget_queue_draw(swatch);
    const std::string isolatedName = "\xE2\x81\xA8" + fields[2] + "\xE2\x81\xA9";
    gtk_label_set_text(GTK_LABEL(name), isolatedName.c_str());
    std::string kindText = diskit_item_kind(fields[3]);
    if (fields[5] == "1") kindText += T_("item.incomplete.suffix");
    if (fields[6] == "1") {
        kindText = F_("list.join-dot", {{"first", kindText},
            {"second", diskit_count("items.count", g_ascii_strtoull(fields[7].c_str(), nullptr, 10))}});
    }
    const auto &gathered = frontend->lifecycle.gathered();
    const bool included = gatherContains(gathered.covered, id);
    const bool exact = gatherContains(gathered.itemIDs, id);
    const char *includedLabel = exact ? T_("gathered.item") : T_("gathered.included");
    if (included) {
        gtk_widget_add_css_class(row, "diskit-gathered-row");
        kindText = F_("list.join-dot", {{"first", kindText}, {"second", includedLabel}});
    } else gtk_widget_remove_css_class(row, "diskit-gathered-row");
    gtk_accessible_update_property(GTK_ACCESSIBLE(row), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
        included ? includedLabel : "", -1);
    gtk_label_set_text(GTK_LABEL(kind), kindText.c_str());
    char *formatted = g_format_size(g_ascii_strtoull(fields[4].c_str(), nullptr, 10));
    gtk_label_set_text(GTK_LABEL(size), formatted);
    g_free(formatted);
}

void listSelectionChanged(GObject *, GParamSpec *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->applyingSelection) return;
    const guint position = gtk_single_selection_get_selected(frontend->selection);
    const std::uint32_t id = rowIDAt(frontend, position);
    if (id != 0) {
        selectNode(frontend, id, false);
    } else if (frontend->selectedNode != 0) {
        clearRankedSelection(frontend, true);
    }
}

void rankedRowActivated(GtkColumnView *, guint position, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    activateRankedRow(frontend, position, 2);
}

// The box rowSetup made for the Results row holding keyboard focus, or
// nullptr. Focus is on a row widget, whose cell holds the box.
GtkWidget *focusedRankedBox(ProductFrontend *frontend)
{
    auto *root = gtk_widget_get_root(frontend->columnView);
    auto *focus = root ? gtk_root_get_focus(root) : nullptr;
    if (!focus || !gtk_widget_is_ancestor(focus, frontend->columnView)) return nullptr;
    for (auto *widget = focus; widget != frontend->columnView; widget = gtk_widget_get_parent(widget))
        for (auto *probe = widget; probe; probe = gtk_widget_get_first_child(probe))
            if (g_object_get_data(G_OBJECT(probe), "diskit-row-item")) return probe;
    return nullptr;
}

// The place of the Results row holding keyboard focus, or
// GTK_INVALID_LIST_POSITION.
guint focusedRankedPosition(ProductFrontend *frontend)
{
    auto *box = focusedRankedBox(frontend);
    return box ? gtk_list_item_get_position(GTK_LIST_ITEM(g_object_get_data(G_OBJECT(box), "diskit-row-item")))
        : GTK_INVALID_LIST_POSITION;
}

// The ID of the Results row holding keyboard focus, which the list's keys act
// on (F5.3, F5.4), or 0.
std::uint32_t focusedRankedRow(ProductFrontend *frontend)
{
    return rowIDAt(frontend, focusedRankedPosition(frontend));
}

// The position of the Results row under a point of the list, its cell's
// padding included.
guint rankedPositionAt(ProductFrontend *frontend, double x, double y)
{
    for (auto *widget = gtk_widget_pick(frontend->columnView, x, y, GTK_PICK_DEFAULT);
         widget && widget != frontend->columnView; widget = gtk_widget_get_parent(widget)) {
        auto *probe = widget;
        for (int depth = 0; probe && depth < 3; ++depth, probe = gtk_widget_get_first_child(probe))
            if (auto *item = g_object_get_data(G_OBJECT(probe), "diskit-row-item")) return gtk_list_item_get_position(GTK_LIST_ITEM(item));
    }
    return GTK_INVALID_LIST_POSITION;
}

void rankedPressed(GtkGestureClick *gesture, int presses, double x, double y, gpointer data)
{
    auto *owner = static_cast<ProductFrontend *>(data);
    const guint position = rankedPositionAt(owner, x, y);
    if (position == GTK_INVALID_LIST_POSITION) return;
    const auto modifiers = gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(gesture));
    const std::uint32_t id = rowIDAt(owner, position);
    // A press on the item of a pending Gather click is the second
    // press of a double-click, by time: it opens the item.
    if (presses == 1 && gatheringWithModifiers(owner, modifiers)
        && !(owner->gatherClickSource != 0 && owner->gatherClickNode == id) && gatherClick(owner, id)) {
        owner->rankedLastPress = pressTarget(owner, id);
        owner->rankedLastPressMicros = g_get_monotonic_time();
        gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
        return;
    }
    if (handleRankedRowPress(owner, position, presses, gatheringWithModifiers(owner, modifiers)))
        gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
}

void rankedContextPressed(GtkGestureClick *gesture, int, double x, double y, gpointer data)
{
    auto *owner = static_cast<ProductFrontend *>(data);
    const guint position = rankedPositionAt(owner, x, y);
    const std::uint32_t id = rowIDAt(owner, position);
    if (id == 0) return;
    selectNode(owner, id, false, true, false);
    // The row takes keyboard focus, so the list's keys go on from it once the
    // menu closes. The menu is the list's: a selected row's would take the
    // row's text color.
    gtk_widget_grab_focus(owner->columnView);
    gtk_column_view_scroll_to(GTK_COLUMN_VIEW(owner->columnView), position, nullptr, GTK_LIST_SCROLL_FOCUS, nullptr);
    showRevealContextMenu(owner, owner->columnView, x, y);
    gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
}

GtkWidget *makeColumnView(ProductFrontend *frontend)
{
    frontend->rows = gtk_string_list_new(nullptr);
    frontend->selection = gtk_single_selection_new(G_LIST_MODEL(frontend->rows));
    gtk_single_selection_set_autoselect(frontend->selection, FALSE);
    gtk_single_selection_set_can_unselect(frontend->selection, TRUE);
    g_signal_connect(
        frontend->selection,
        "notify::selected",
        G_CALLBACK(listSelectionChanged),
        frontend
    );
    GtkWidget *view = gtk_column_view_new(GTK_SELECTION_MODEL(frontend->selection));
    frontend->columnView = view;
    // The list keyboard (D15), on the focused row: arrows and paging keys move
    // and select natively and never gather; Space acts as a click, which
    // native selection gives, and is a Gather click in Gather Items mode or
    // with Ctrl, Shift aside, which only selects what cannot be gathered; the
    // Menu key and Shift+F10 open the row's menu, selecting it, at the row's
    // leading edge, wherever the list has scrolled it. Capture comes before
    // the row's own Space and Ctrl+Space, which would unselect it: plain
    // Space on a row already selected keeps it selected.
    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(+[](GtkEventControllerKey *, guint key, guint, GdkModifierType modifiers, gpointer data) -> gboolean {
        auto *owner = static_cast<ProductFrontend *>(data);
        const std::uint32_t id = focusedRankedRow(owner);
        if (key == GDK_KEY_Menu || (key == GDK_KEY_F10 && (modifiers & GDK_SHIFT_MASK))) {
            if (id == 0) return TRUE;
            selectNode(owner, id, false, true, false);
            // The menu stays the list's, which takes focus back to the row when
            // it closes; the list's corner stands in if selecting moved focus
            // off the row.
            auto *row = focusedRankedBox(owner);
            graphene_rect_t bounds;
            double x = 16;
            double y = 16;
            if (row && gtk_widget_compute_bounds(row, owner->columnView, &bounds)) {
                x = gtk_widget_get_direction(row) == GTK_TEXT_DIR_RTL ? bounds.origin.x + bounds.size.width - 16 : bounds.origin.x + 16;
                y = bounds.origin.y + bounds.size.height / 2;
            }
            showRevealContextMenu(owner, owner->columnView, x, y);
            return TRUE;
        }
        if (key != GDK_KEY_space && key != GDK_KEY_KP_Space) return FALSE;
        if (!(modifiers & GDK_CONTROL_MASK) && !gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(owner->gatherMode)))
            return id != 0 && gtk_single_selection_get_selected(owner->selection) == focusedRankedPosition(owner);
        if (id != 0 && !gatherClick(owner, id)) selectNode(owner, id, false);
        return TRUE;
    }), frontend);
    gtk_widget_add_controller(view, keys);
    // On the list, before GTK's own row press: a row's child would miss the
    // presses in its cell's padding.
    auto *press = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(press), GDK_BUTTON_PRIMARY);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(press), GTK_PHASE_CAPTURE);
    g_signal_connect(press, "pressed", G_CALLBACK(rankedPressed), frontend);
    gtk_widget_add_controller(view, GTK_EVENT_CONTROLLER(press));
    auto *contextPress = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(contextPress), GDK_BUTTON_SECONDARY);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(contextPress), GTK_PHASE_CAPTURE);
    g_signal_connect(contextPress, "pressed", G_CALLBACK(rankedContextPressed), frontend);
    gtk_widget_add_controller(view, GTK_EVENT_CONTROLLER(contextPress));
    g_signal_connect(
        view,
        "activate",
        G_CALLBACK(rankedRowActivated),
        frontend
    );
    GtkListItemFactory *factory = gtk_signal_list_item_factory_new();
    g_signal_connect(factory, "setup", G_CALLBACK(rowSetup), frontend);
    g_signal_connect(factory, "bind", G_CALLBACK(rowBind), frontend);
    GtkColumnViewColumn *column = gtk_column_view_column_new(
        T_("ranked.column"),
        factory
    );
    gtk_column_view_column_set_expand(column, TRUE);
    gtk_column_view_append_column(GTK_COLUMN_VIEW(view), column);
    g_object_unref(column);
    return view;
}

// The widest of `texts` in `label`'s font. simplified: read when the row is
// made; a font change reaches rows made after it.
int widestText(GtkWidget *label, std::initializer_list<std::string> texts)
{
    int widest = 0;
    for (const auto &text : texts) {
        auto *layout = gtk_widget_create_pango_layout(label, text.c_str());
        int width = 0;
        pango_layout_get_pixel_size(layout, &width, nullptr);
        g_object_unref(layout);
        widest = std::max(widest, width);
    }
    return widest;
}

std::string formattedSize(std::uint64_t bytes)
{
    char *text = g_format_size(bytes);
    std::string result = text;
    g_free(text);
    return result;
}

void fileTypeRowSetup(
    GtkSignalListItemFactory *,
    GtkListItem *item,
    gpointer
)
{
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    GtkWidget *indicator = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_size_request(indicator, 3, 24);
    gtk_widget_add_css_class(indicator, "diskit-selection-indicator");
    GtkWidget *type = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(type), 0.0F);
    gtk_label_set_ellipsize(GTK_LABEL(type), PANGO_ELLIPSIZE_END);
    gtk_widget_set_hexpand(type, TRUE);
    GtkWidget *percentage = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(percentage), 1.0F);
    gtk_widget_add_css_class(percentage, "numeric");
    GtkWidget *size = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(size), 1.0F);
    gtk_widget_add_css_class(size, "numeric");
    // Each column keeps its widest value, so the rows' values line up.
    char *wholePercentage = g_strdup_printf(T_("file-type.percentage"), 100.0);
    gtk_widget_set_size_request(percentage, widestText(percentage, {wholePercentage}), -1);
    g_free(wholePercentage);
    gtk_widget_set_size_request(size, widestText(size, {formattedSize(999), formattedSize(999949),
        formattedSize(std::uint64_t(999949) * 1000), formattedSize(std::uint64_t(999949) * 1000000),
        formattedSize(std::uint64_t(999949) * 1000000000), formattedSize(std::uint64_t(999949) * 1000000000000),
        formattedSize(std::numeric_limits<std::uint64_t>::max())}), -1);
    gtk_box_append(GTK_BOX(row), indicator);
    gtk_box_append(GTK_BOX(row), type);
    gtk_box_append(GTK_BOX(row), percentage);
    gtk_box_append(GTK_BOX(row), size);
    g_object_set_data(G_OBJECT(row), "diskit-type-label", type);
    g_object_set_data(G_OBJECT(row), "diskit-type-percentage", percentage);
    g_object_set_data(G_OBJECT(row), "diskit-type-size", size);
    gtk_list_item_set_child(item, row);
}

void fileTypeRowBind(
    GtkSignalListItemFactory *,
    GtkListItem *item,
    gpointer userData
)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (!*frontend->alive) return;
    GtkWidget *row = gtk_list_item_get_child(item);
    auto *object = GTK_STRING_OBJECT(gtk_list_item_get_item(item));
    const auto &fields = frontend->rowFields;
    if (splitRow(gtk_string_object_get_string(object), frontend->rowFields) < 3) return;
    GtkWidget *type = GTK_WIDGET(g_object_get_data(
        G_OBJECT(row),
        "diskit-type-label"
    ));
    GtkWidget *percentage = GTK_WIDGET(g_object_get_data(
        G_OBJECT(row),
        "diskit-type-percentage"
    ));
    GtkWidget *size = GTK_WIDGET(g_object_get_data(
        G_OBJECT(row),
        "diskit-type-size"
    ));
    gtk_label_set_text(GTK_LABEL(type), diskit_file_type(fields[0]).c_str());
    // The type's description on hover (D14).
    if (frontend->treemapPane) gtk_widget_set_tooltip_text(row, frontend->treemapPane->typeDescription(fields[0]).c_str());
    const double value = g_ascii_strtod(fields[1].c_str(), nullptr);
    char *formattedPercentage = g_strdup_printf(T_("file-type.percentage"), value);
    gtk_label_set_text(GTK_LABEL(percentage), formattedPercentage);
    g_free(formattedPercentage);
    const guint64 bytes = g_ascii_strtoull(fields[2].c_str(), nullptr, 10);
    char *formattedSize = g_format_size(bytes);
    gtk_label_set_text(GTK_LABEL(size), formattedSize);
    g_free(formattedSize);
    // The size rounds; assistive technology also gets it exact.
    char *exactSize = g_format_size_full(bytes, G_FORMAT_SIZE_LONG_FORMAT);
    gtk_accessible_update_property(GTK_ACCESSIBLE(size), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, exactSize, -1);
    g_free(exactSize);
}

// A click or arrow key selects the type and emphasises it in the chart; the
// view's activation, a double-click or Enter, opens its group page (D12).
void fileTypeSelectionChanged(GObject *, GParamSpec *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->applyingFileTypeSelection) return;
    frontend->selectedFileType = fileTypeAt(
        frontend,
        gtk_single_selection_get_selected(frontend->fileTypeSelection)
    );
    updateFileTypeChartEmphasis(frontend);
}

void fileTypeRowActivated(GtkColumnView *, guint position, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    const auto type = fileTypeAt(frontend, position);
    if (frontend->session != nullptr && !type.empty()) du_frontend_file_type_group(frontend->session, type.c_str(), 0);
}

// People cannot unselect a type (D12), but the window clears it when the type
// leaves the list; GTK 4.24 refuses an unset that can-unselect forbids.
void setFileTypeSelection(ProductFrontend *frontend, guint position)
{
    gtk_single_selection_set_can_unselect(frontend->fileTypeSelection, TRUE);
    gtk_single_selection_set_selected(frontend->fileTypeSelection, position);
    gtk_single_selection_set_can_unselect(frontend->fileTypeSelection, FALSE);
}

GtkWidget *makeFileTypeView(ProductFrontend *frontend)
{
    frontend->fileTypeRows = gtk_string_list_new(nullptr);
    frontend->fileTypeSelection = gtk_single_selection_new(
        G_LIST_MODEL(frontend->fileTypeRows)
    );
    gtk_single_selection_set_autoselect(frontend->fileTypeSelection, FALSE);
    // A repeat or modified click keeps the selected type (D12).
    gtk_single_selection_set_can_unselect(frontend->fileTypeSelection, FALSE);
    g_signal_connect(
        frontend->fileTypeSelection,
        "notify::selected",
        G_CALLBACK(fileTypeSelectionChanged),
        frontend
    );
    GtkWidget *view = gtk_column_view_new(
        GTK_SELECTION_MODEL(frontend->fileTypeSelection)
    );
    frontend->fileTypeView = view;
    g_signal_connect(view, "activate", G_CALLBACK(fileTypeRowActivated), frontend);
    GtkListItemFactory *factory = gtk_signal_list_item_factory_new();
    g_signal_connect(factory, "setup", G_CALLBACK(fileTypeRowSetup), frontend);
    g_signal_connect(factory, "bind", G_CALLBACK(fileTypeRowBind), frontend);
    GtkColumnViewColumn *column = gtk_column_view_column_new("", factory);
    gtk_column_view_column_set_expand(column, TRUE);
    gtk_column_view_append_column(GTK_COLUMN_VIEW(view), column);
    g_object_unref(column);
    return view;
}

void listModeChanged(GObject *object, GParamSpec *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->applyingListMode) return;
    const bool fileType = gtk_drop_down_get_selected(GTK_DROP_DOWN(object)) == 1;
    gtk_stack_set_visible_child_name(
        GTK_STACK(frontend->listStack),
        fileType ? "file-type" : "ranked"
    );
    gtk_widget_set_visible(frontend->sort, !fileType);
    if (!fileType) {
        frontend->selectedFileType.clear();
        updateFileTypeChartEmphasis(frontend);
    }
    if (frontend->session != nullptr) {
        du_frontend_file_type_mode(frontend->session, fileType);
    }
}

void modeChanged(GtkToggleButton *button, gpointer userData)
{
    if (!gtk_toggle_button_get_active(button)) return;
    auto *frontend = static_cast<ProductFrontend *>(userData);
    frontend->chartModel.setMode(
        GTK_WIDGET(button) == frontend->sunburst
            ? DiskitHierarchyChart::Mode::sunburst
            : DiskitHierarchyChart::Mode::treemap
    );
    if (frontend->groupingControls != nullptr) {
        gtk_widget_set_visible(
            frontend->groupingControls,
            gtk_widget_get_visible(frontend->results)
        );
    }
    // The description names the mode: publish it now, with the selection the
    // last lifecycle update published, rather than at the next update.
    if (gtk_widget_get_visible(frontend->results))
        publishChartDescription(frontend, frontend->lifecycle.selectedNode().value_or(0));
    gtk_widget_queue_draw(frontend->chart);
    updateTreePresentation(frontend);
}

void updateTreePresentation(ProductFrontend *frontend)
{
    if (!frontend->treePane) return;
    const bool treemap = gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(frontend->treemap));
    frontend->treeWorkspace.setEnabled(treemap);
    if (frontend->selectionDisclosure) gtk_widget_set_visible(frontend->selectionDisclosure, treemap);
    const auto &lifecycle = frontend->lifecycle;
    frontend->treePane->setActive(treemap && frontend->treeWorkspace.state().has_value());
    const bool member = lifecycle.fileTypeGraphActive() && !lifecycle.fileTypeGroup().empty();
    gtk_stack_set_visible_child_name(GTK_STACK(frontend->listStack),
        lifecycle.listMode() == "fileType" && !member ? "file-type" : "ranked");
    if (frontend->rankedRowsHeld && !rankedRowsDormant(frontend)) {
        presentRankedRows(frontend);
        syncRankedSelection(frontend, frontend->selectedNode);
    }
    gtk_widget_set_visible(frontend->sort, !treemap && lifecycle.listMode() != "fileType" && lifecycle.aggregatePage().pages == 0);
    gtk_widget_set_visible(frontend->listMode, !treemap);
    if (!frontend->treemapPane) return;
    if (treemap != frontend->treemapMounted) {
        auto *root = gtk_widget_get_root(frontend->chart);
        auto *focused = root ? gtk_root_get_focus(root) : nullptr;
        if (focused) g_object_ref(focused);
        // Leave the virtualized chart/list container rooted across mode changes.
        // Only the small control rows move into their Treemap presentation hosts.
        for (auto *widget : {frontend->details, frontend->selectionActions, frontend->gatherMode, frontend->groupingControls}) g_object_ref(widget);
        for (auto *widget : {frontend->details, frontend->selectionActions, frontend->gatherMode, frontend->groupingControls})
            gtk_box_remove(GTK_BOX(gtk_widget_get_parent(widget)), widget);
        gtk_box_append(GTK_BOX(treemap ? frontend->treemapFooter : frontend->listBox), frontend->details);
        gtk_box_append(GTK_BOX(treemap ? frontend->treemapFooter : frontend->listBox), frontend->selectionActions);
        gtk_box_append(GTK_BOX(treemap ? frontend->groupingControls : frontend->listHeader), frontend->gatherMode);
        gtk_box_prepend(GTK_BOX(treemap ? frontend->resultsOuter : frontend->chartBox), frontend->groupingControls);
        gtk_label_set_wrap(GTK_LABEL(frontend->details), !treemap);
        gtk_label_set_ellipsize(GTK_LABEL(frontend->details), treemap ? PANGO_ELLIPSIZE_END : PANGO_ELLIPSIZE_NONE);
        gtk_widget_set_hexpand(frontend->details, treemap);
        for (auto *widget : {frontend->details, frontend->selectionActions, frontend->gatherMode, frontend->groupingControls}) g_object_unref(widget);
        frontend->treemapPane->setActive(treemap);
        if (treemap) {
            frontend->sunburstGatherShrinkStart = gtk_paned_get_shrink_start_child(GTK_PANED(frontend->gatherSplit));
            frontend->sunburstGatherShrinkEnd = gtk_paned_get_shrink_end_child(GTK_PANED(frontend->gatherSplit));
            gtk_paned_set_shrink_start_child(GTK_PANED(frontend->gatherSplit), TRUE);
            gtk_paned_set_shrink_end_child(GTK_PANED(frontend->gatherSplit), FALSE);
        } else {
            gtk_paned_set_shrink_start_child(GTK_PANED(frontend->gatherSplit), frontend->sunburstGatherShrinkStart);
            gtk_paned_set_shrink_end_child(GTK_PANED(frontend->gatherSplit), frontend->sunburstGatherShrinkEnd);
        }
        gtk_widget_set_visible(frontend->treemapFooter, treemap);
        frontend->treemapMounted = treemap;
        gtk_widget_queue_resize(frontend->chart); // Its need follows the mode.
        gtk_widget_set_margin_top(frontend->chartBox, treemap ? 0 : 2);
        gtk_widget_set_margin_bottom(frontend->chartBox, treemap ? 0 : 2);
        gtk_widget_set_visible(frontend->details, TRUE);
        gtk_widget_set_visible(frontend->selectionActions, TRUE);
        if (focused) {
            if (gtk_widget_is_visible(focused)) gtk_widget_grab_focus(focused);
            else gtk_widget_grab_focus(frontend->chart);
            g_object_unref(focused);
        }
    }
    const bool pages = lifecycle.listMode() == "fileType" || lifecycle.aggregatePage().pages > 0;
    const bool gathered = !lifecycle.gathered().items.empty() || !lifecycle.gathered().error.empty();
    auto *root = gtk_widget_get_root(frontend->chart);
    auto *focus = root ? gtk_root_get_focus(root) : nullptr;
    const bool hiddenFocus = treemap && focus && ((!pages && gtk_widget_is_ancestor(focus, frontend->listStack))
        || (!pages && !gathered && gtk_widget_is_ancestor(focus, frontend->listBox)));
    gtk_widget_set_visible(frontend->listBox, !treemap || pages || gathered);
    gtk_widget_set_visible(frontend->listStack, !treemap || pages);
    gtk_widget_set_visible(frontend->listHeader, !treemap);
    if (hiddenFocus) gtk_widget_grab_focus(frontend->chart);
    frontend->treemapPane->update(frontend->treeWorkspace.types());
}

void groupingChanged(GtkToggleButton *button, gpointer userData)
{
    if (!gtk_toggle_button_get_active(button)) return;
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->applyingGrouping) return;
    clearItemDetails(frontend);
    const bool types = GTK_WIDGET(button) == frontend->fileTypeGrouping;
    if (frontend->listMode != nullptr) gtk_drop_down_set_selected(GTK_DROP_DOWN(frontend->listMode), types ? 1 : 0);
    if (frontend->session != nullptr) du_frontend_file_type_mode(frontend->session, types);
    gtk_widget_queue_draw(frontend->chart);
}

void sortChanged(GtkToggleButton *button, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    const bool ascending = gtk_toggle_button_get_active(button);
    gtk_button_set_label(
        GTK_BUTTON(button),
        ascending
            ? T_("sort.smallest")
            : T_("sort.largest")
    );
    if (frontend->applyingSort) return;
    if (frontend->session != nullptr) du_frontend_sort(frontend->session, ascending);
}

void navigateBack(GtkButton *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->session != nullptr) du_frontend_back(frontend->session);
}

void navigateForward(GtkButton *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->session != nullptr) du_frontend_forward(frontend->session);
}

void navigateParent(GtkButton *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    requestParentNavigation(frontend);
}

// Volumes releases the scan: nothing is monitored
// while it shows, so a scan started there asks for current data. The shared
// reset keeps the session's preferences; scan, query and Gather state go.
void releaseScan(ProductFrontend *frontend)
{
    if (frontend->session == nullptr) return;
    void *previous = std::exchange(frontend->session, nullptr);
    // The bridge needs the old contexts until the replacement returns.
    const auto previousDelivery = std::exchange(frontend->delivery,
        std::make_shared<BridgeDelivery>(frontend));
    const auto previousTreeDelivery = frontend->treeWorkspace.attach(nullptr);
    clearItemDetails(frontend);
    cancelGatherClick(frontend);
    frontend->chartModel.setCapacity({});
    ++frontend->inspectionRequest;
    clearLaunchFailure(frontend);
    frontend->pendingReveal.reset();
    frontend->pendingOpen.reset();
    frontend->selectedNode = 0;
    // The new lifetime publishes from revision zero.
    frontend->lifecycle.beginSession();
    frontend->session = du_frontend_create_replacing(previous, snapshotCallback, frontend->delivery.get());
    frontend->treeWorkspace.attach(frontend->session);
}

void showVolumes(GtkButton *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->lifecycle.gathered().running) return;
    releaseScan(frontend);
    frontend->browsingVolumes = true;
    gtk_widget_set_sensitive(frontend->gatherMode, FALSE); // No results on the overview (D19).
    // A root check still pending no longer starts a scan, but keeps the
    // window's one worker until it answers.
    if (frontend->rootCheck) frontend->rootCheck->accepted = true;
    gtk_widget_set_visible(frontend->modeSwitcher, FALSE);
    gtk_widget_set_visible(frontend->groupingControls, FALSE);
    gtk_widget_set_visible(frontend->rescan, FALSE);
    gtk_widget_set_visible(frontend->cancel, FALSE);
    listOverviewVolumes(frontend);
    gtk_stack_set_visible_child_name(GTK_STACK(frontend->stack), "overview");
    gtk_widget_grab_focus(frontend->overviewChooser); // D22
}

// Shows the current crumb, the row's logical end: the physical left in RTL,
// where the box mirrors its children but the viewport still offsets them by
// the adjustment value.
void revealCurrentBreadcrumb(GtkAdjustment *adjustment, gpointer breadcrumb)
{
    gtk_adjustment_set_value(
        adjustment,
        gtk_widget_get_direction(GTK_WIDGET(breadcrumb)) == GTK_TEXT_DIR_RTL
            ? gtk_adjustment_get_lower(adjustment)
            : gtk_adjustment_get_upper(adjustment) - gtk_adjustment_get_page_size(adjustment)
    );
}

// Allocation changed the row's range; in RTL the viewport keeps the value's
// distance from the right end. The viewport reports the range while it
// allocates the row, when a new value no longer moves the row, so the reveal
// waits until layout is done.
void breadcrumbRangeChanged(GtkAdjustment *, gpointer breadcrumb)
{
    g_idle_add_full(
        G_PRIORITY_DEFAULT,
        +[](gpointer data) -> gboolean {
            GtkWidget *viewport = gtk_widget_get_parent(GTK_WIDGET(data));
            if (GTK_IS_SCROLLABLE(viewport)) {
                revealCurrentBreadcrumb(gtk_scrollable_get_hadjustment(GTK_SCROLLABLE(viewport)), data);
            }
            return G_SOURCE_REMOVE;
        },
        g_object_ref(breadcrumb),
        g_object_unref
    );
}

void breadcrumbRequested(GtkButton *button, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    const std::uint32_t id = GPOINTER_TO_UINT(
        g_object_get_data(G_OBJECT(button), "diskit-breadcrumb-id")
    );
    if (frontend->session != nullptr) du_frontend_navigate(frontend->session, id);
}

GtkWidget *makeNavigationBar(ProductFrontend *frontend)
{
    GtkWidget *navigation = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_widget_set_margin_start(navigation, 12);
    gtk_widget_set_margin_end(navigation, 12);
    frontend->volumes = gtk_button_new();
    GtkWidget *volumesContent = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_box_append(
        GTK_BOX(volumesContent),
        gtk_image_new_from_icon_name("go-previous-symbolic")
    );
    gtk_box_append(
        GTK_BOX(volumesContent),
        gtk_label_new(T_("navigation.volumes"))
    );
    gtk_button_set_child(GTK_BUTTON(frontend->volumes), volumesContent);
    gtk_widget_add_css_class(frontend->volumes, "flat");
    gtk_widget_set_tooltip_text(
        frontend->volumes,
        T_("navigation.volumes.tooltip")
    );
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(frontend->volumes),
        GTK_ACCESSIBLE_PROPERTY_LABEL,
        T_("navigation.volumes"),
        -1
    );
    g_signal_connect(frontend->volumes, "clicked", G_CALLBACK(showVolumes), frontend);
    gtk_box_append(GTK_BOX(navigation), frontend->volumes);
    GtkWidget *overviewSeparator = gtk_separator_new(GTK_ORIENTATION_VERTICAL);
    gtk_widget_set_margin_top(overviewSeparator, 10);
    gtk_widget_set_margin_bottom(overviewSeparator, 10);
    gtk_box_append(GTK_BOX(navigation), overviewSeparator);
    frontend->back = gtk_button_new_from_icon_name("go-previous-symbolic");
    gtk_widget_add_css_class(frontend->back, "flat");
    gtk_widget_set_tooltip_text(frontend->back, T_("navigation.back"));
    g_signal_connect(frontend->back, "clicked", G_CALLBACK(navigateBack), frontend);
    frontend->forward = gtk_button_new_from_icon_name("go-next-symbolic");
    gtk_widget_add_css_class(frontend->forward, "flat");
    gtk_widget_set_tooltip_text(frontend->forward, T_("navigation.forward"));
    g_signal_connect(frontend->forward, "clicked", G_CALLBACK(navigateForward), frontend);
    frontend->parent = gtk_button_new_from_icon_name("go-up-symbolic");
    gtk_widget_add_css_class(frontend->parent, "flat");
    gtk_widget_set_tooltip_text(frontend->parent, T_("navigation.parent"));
    g_signal_connect(frontend->parent, "clicked", G_CALLBACK(navigateParent), frontend);
    gtk_box_append(GTK_BOX(navigation), frontend->back);
    gtk_box_append(GTK_BOX(navigation), frontend->forward);
    gtk_box_append(GTK_BOX(navigation), frontend->parent);
    GtkWidget *separator = gtk_separator_new(GTK_ORIENTATION_VERTICAL);
    gtk_widget_set_margin_top(separator, 10);
    gtk_widget_set_margin_bottom(separator, 10);
    gtk_box_append(GTK_BOX(navigation), separator);
    frontend->breadcrumbScroll = gtk_scrolled_window_new();
    gtk_widget_set_hexpand(frontend->breadcrumbScroll, TRUE);
    gtk_scrolled_window_set_policy(
        GTK_SCROLLED_WINDOW(frontend->breadcrumbScroll),
        GTK_POLICY_EXTERNAL,
        GTK_POLICY_NEVER
    );
    gtk_scrolled_window_set_propagate_natural_width(
        GTK_SCROLLED_WINDOW(frontend->breadcrumbScroll),
        FALSE
    );
    frontend->breadcrumb = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2);
    gtk_widget_set_halign(frontend->breadcrumb, GTK_ALIGN_START);
    gtk_scrolled_window_set_child(
        GTK_SCROLLED_WINDOW(frontend->breadcrumbScroll),
        frontend->breadcrumb
    );
    // Bound to the row, not the frontend: the window can outlive the frontend.
    g_signal_connect_object(
        gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(frontend->breadcrumbScroll)),
        "changed",
        G_CALLBACK(breadcrumbRangeChanged),
        frontend->breadcrumb,
        GConnectFlags(0)
    );
    // The path scrolls sideways and keeps its current crumb, the last.
    GtkWidget *path = diskit_need_bin_new(frontend->breadcrumbScroll, [crumbs = frontend->breadcrumb](GtkOrientation orientation) {
        auto *current = gtk_widget_get_last_child(crumbs);
        int minimum = 0;
        if (orientation == GTK_ORIENTATION_HORIZONTAL && current)
            gtk_widget_measure(current, orientation, -1, &minimum, nullptr, nullptr, nullptr);
        return minimum;
    });
    gtk_widget_set_hexpand(path, TRUE);
    gtk_box_append(GTK_BOX(navigation), path);
    GtkWidget *choose = gtk_button_new_with_label(T_("scan-folder.compact"));
    gtk_actionable_set_action_name(GTK_ACTIONABLE(choose), "win.scan-folder");
    gtk_widget_add_css_class(choose, "flat");
    gtk_box_append(GTK_BOX(navigation), choose);
    frontend->reveal = diskit_identified_button("item.reveal", T_("reveal.label"));
    gtk_widget_set_tooltip_text(
        frontend->reveal,
        T_("reveal.tooltip")
    );
    gtk_widget_add_css_class(frontend->reveal, "flat");
    gtk_widget_set_sensitive(frontend->reveal, FALSE);
    g_signal_connect(frontend->reveal, "clicked", G_CALLBACK(revealRequested), frontend);
    gtk_box_append(GTK_BOX(navigation), frontend->reveal);
    return navigation;
}

GtkWidget *makeResultsSurface(ProductFrontend *frontend)
{
    GtkWidget *outer = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_name(outer, "diskit-results-surface");
    frontend->resultsOuter = outer;
    gtk_widget_set_vexpand(outer, TRUE);

    GtkWidget *paned = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL);
    frontend->resultsPaned = paned;
    gtk_paned_set_resize_start_child(GTK_PANED(paned), TRUE);
    gtk_paned_set_shrink_start_child(GTK_PANED(paned), FALSE);
    gtk_paned_set_resize_end_child(GTK_PANED(paned), TRUE);
    gtk_paned_set_shrink_end_child(GTK_PANED(paned), FALSE);
    gtk_widget_set_vexpand(paned, TRUE);

    GtkWidget *chartBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    frontend->chartBox = chartBox;
    gtk_widget_set_margin_top(chartBox, 2);
    gtk_widget_set_margin_bottom(chartBox, 2);
    gtk_widget_set_margin_start(chartBox, 12);
    gtk_widget_set_margin_end(chartBox, 12);
    GtkWidget *modeRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    frontend->modeSwitcher = modeRow;
    gtk_widget_add_css_class(modeRow, "linked");
    frontend->sunburst = gtk_toggle_button_new();
    GtkWidget *sunburstImage = gtk_image_new_from_resource(sunburstIconPath);
    gtk_image_set_pixel_size(GTK_IMAGE(sunburstImage), 24);
    gtk_button_set_child(GTK_BUTTON(frontend->sunburst), sunburstImage);
    gtk_widget_set_tooltip_text(frontend->sunburst, T_("chart.sunburst"));
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(frontend->sunburst),
        GTK_ACCESSIBLE_PROPERTY_LABEL,
        T_("chart.sunburst"),
        -1
    );
    frontend->treemap = gtk_toggle_button_new();
    GtkWidget *treemapImage = gtk_image_new_from_resource(treemapIconPath);
    gtk_image_set_pixel_size(GTK_IMAGE(treemapImage), 24);
    gtk_button_set_child(GTK_BUTTON(frontend->treemap), treemapImage);
    gtk_widget_set_tooltip_text(frontend->treemap, T_("chart.treemap"));
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(frontend->treemap),
        GTK_ACCESSIBLE_PROPERTY_LABEL,
        T_("chart.treemap"),
        -1
    );
    gtk_toggle_button_set_group(
        GTK_TOGGLE_BUTTON(frontend->treemap),
        GTK_TOGGLE_BUTTON(frontend->sunburst)
    );
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(frontend->sunburst), TRUE);
    g_signal_connect(frontend->sunburst, "toggled", G_CALLBACK(modeChanged), frontend);
    g_signal_connect(frontend->treemap, "toggled", G_CALLBACK(modeChanged), frontend);
    gtk_box_append(GTK_BOX(modeRow), frontend->sunburst);
    gtk_box_append(GTK_BOX(modeRow), frontend->treemap);
    gtk_widget_set_visible(modeRow, FALSE);

    GtkWidget *groupingControls = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    frontend->groupingControls = groupingControls;
    GtkWidget *treemapLabel = gtk_label_new(T_("graph.grouping"));
    gtk_widget_add_css_class(treemapLabel, "dim-label");
    gtk_box_append(GTK_BOX(groupingControls), treemapLabel);
    GtkWidget *colorButtons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_add_css_class(colorButtons, "linked");
    frontend->hierarchyGrouping = gtk_toggle_button_new_with_label(
        T_("treemap.colors.hierarchy")
    );
    frontend->fileTypeGrouping = gtk_toggle_button_new_with_label(
        T_("graph.grouping.file-type")
    );
    gtk_toggle_button_set_group(
        GTK_TOGGLE_BUTTON(frontend->fileTypeGrouping),
        GTK_TOGGLE_BUTTON(frontend->hierarchyGrouping)
    );
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(frontend->hierarchyGrouping), TRUE);
    g_signal_connect(
        frontend->hierarchyGrouping,
        "toggled",
        G_CALLBACK(groupingChanged),
        frontend
    );
    g_signal_connect(
        frontend->fileTypeGrouping,
        "toggled",
        G_CALLBACK(groupingChanged),
        frontend
    );
    gtk_box_append(GTK_BOX(colorButtons), frontend->hierarchyGrouping);
    gtk_box_append(GTK_BOX(colorButtons), frontend->fileTypeGrouping);
    gtk_box_append(GTK_BOX(groupingControls), colorButtons);
    frontend->fileTypeGroupLabel = gtk_label_new("");
    gtk_label_set_ellipsize(GTK_LABEL(frontend->fileTypeGroupLabel), PANGO_ELLIPSIZE_END);
    gtk_widget_set_hexpand(frontend->fileTypeGroupLabel, TRUE);
    gtk_box_append(GTK_BOX(groupingControls), frontend->fileTypeGroupLabel);
    frontend->fileTypeAll = gtk_button_new_with_label(T_("graph.types.all"));
    frontend->fileTypePrevious = gtk_button_new_from_icon_name("go-previous-symbolic");
    frontend->fileTypeNext = gtk_button_new_from_icon_name("go-next-symbolic");
    gtk_widget_set_tooltip_text(frontend->fileTypePrevious, T_("graph.page.previous"));
    gtk_widget_set_tooltip_text(frontend->fileTypeNext, T_("graph.page.next"));
    for (auto *button : {frontend->fileTypeAll, frontend->fileTypePrevious, frontend->fileTypeNext}) {
        gtk_box_append(GTK_BOX(groupingControls), button);
        gtk_widget_set_visible(button, FALSE);
        g_signal_connect(button, "clicked", G_CALLBACK(+[](GtkButton *button, gpointer data) {
            auto *owner = static_cast<ProductFrontend *>(data);
            if (owner->session == nullptr) return;
            const auto &state = owner->lifecycle;
            const bool all = GTK_WIDGET(button) == owner->fileTypeAll;
            const int page = state.fileTypePage() + (GTK_WIDGET(button) == owner->fileTypeNext ? 1 : -1);
            du_frontend_file_type_group(owner->session, all ? "" : state.fileTypeGroup().c_str(), all ? 0 : page);
        }), frontend);
    }
    gtk_widget_set_visible(groupingControls, FALSE);
    gtk_box_append(GTK_BOX(chartBox), groupingControls);

    frontend->chart = diskit_chart_area_new();
    frontend->chartModel.enableResizePreview([frontend] { gtk_widget_queue_draw(frontend->chart); });
    gtk_widget_set_name(frontend->chart, "diskit-hierarchy-chart");
    gtk_widget_set_focusable(frontend->chart, TRUE);
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(frontend->chart),
        GTK_ACCESSIBLE_PROPERTY_LABEL,
        T_("chart.accessible-name"),
        -1
    );
    g_object_set_data(G_OBJECT(frontend->chart), "diskit-chart-model", &frontend->chartModel);
    gtk_widget_set_vexpand(frontend->chart, TRUE);
    gtk_drawing_area_set_draw_func(
        GTK_DRAWING_AREA(frontend->chart),
        drawChart,
        frontend,
        nullptr
    );
    GtkEventController *motion = gtk_event_controller_motion_new();
    g_signal_connect(motion, "enter", G_CALLBACK(chartEnter), frontend);
    g_signal_connect(motion, "motion", G_CALLBACK(chartMotion), frontend);
    g_signal_connect(motion, "leave", G_CALLBACK(chartLeave), frontend);
    gtk_widget_add_controller(frontend->chart, motion);
    // The Sunburst callout is a native tooltip; tooltip-text stays unset.
    gtk_widget_set_has_tooltip(frontend->chart, TRUE);
    g_signal_connect(frontend->chart, "query-tooltip", G_CALLBACK(chartQueryTooltip), frontend);
    GtkEventController *wheel = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
    g_signal_connect(wheel, "scroll", G_CALLBACK(+[](GtkEventControllerScroll *, double, double, gpointer data) -> gboolean {
        closeChartDetails(static_cast<ProductFrontend *>(data));
        return FALSE;
    }), frontend);
    gtk_widget_add_controller(frontend->chart, wheel);
    GtkGesture *click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(
        GTK_GESTURE_SINGLE(click),
        GDK_BUTTON_PRIMARY
    );
    g_signal_connect(click, "pressed", G_CALLBACK(chartPressed), frontend);
    gtk_widget_add_controller(frontend->chart, GTK_EVENT_CONTROLLER(click));
    GtkGesture *contextClick = gtk_gesture_click_new();
    gtk_gesture_single_set_button(
        GTK_GESTURE_SINGLE(contextClick),
        GDK_BUTTON_SECONDARY
    );
    g_signal_connect(
        contextClick,
        "pressed",
        G_CALLBACK(chartContextPressed),
        frontend
    );
    gtk_widget_add_controller(
        frontend->chart,
        GTK_EVENT_CONTROLLER(contextClick)
    );
    GtkEventController *keys = gtk_event_controller_key_new();
    g_signal_connect(keys, "key-pressed", G_CALLBACK(chartKey), frontend);
    gtk_widget_add_controller(frontend->chart, keys);
    GtkEventController *focus = gtk_event_controller_focus_new();
    g_signal_connect(focus, "enter", G_CALLBACK(chartFocusEnter), frontend);
    g_signal_connect(focus, "leave", G_CALLBACK(chartFocusLeave), frontend);
    gtk_widget_add_controller(frontend->chart, focus);
    gtk_box_append(GTK_BOX(chartBox), frontend->chart);
    frontend->selectionDisclosure = gtk_label_new("");
    gtk_label_set_wrap(GTK_LABEL(frontend->selectionDisclosure), TRUE);
    // Break inside a long unbroken name too, so the note never widens the chart box.
    gtk_label_set_wrap_mode(GTK_LABEL(frontend->selectionDisclosure), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_xalign(GTK_LABEL(frontend->selectionDisclosure), 0);
    gtk_widget_set_visible(frontend->selectionDisclosure, FALSE);
    gtk_box_append(GTK_BOX(chartBox), frontend->selectionDisclosure);
    gtk_paned_set_start_child(GTK_PANED(paned), chartBox);

    GtkWidget *listBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    frontend->listBox = listBox;
    gtk_widget_set_margin_top(listBox, 6);
    gtk_widget_set_margin_bottom(listBox, 6);
    gtk_widget_set_margin_start(listBox, 12);
    gtk_widget_set_margin_end(listBox, 12);
    GtkWidget *listHeader = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    frontend->listHeader = listHeader;
    const char *listModes[] = {
        T_("results.mode"),
        T_("results.mode.file-type"),
        nullptr
    };
    frontend->listMode = gtk_drop_down_new_from_strings(listModes);
    gtk_widget_set_halign(frontend->listMode, GTK_ALIGN_START);
    gtk_widget_set_hexpand(frontend->listMode, TRUE);
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(frontend->listMode),
        GTK_ACCESSIBLE_PROPERTY_LABEL,
        T_("results.mode.label"),
        -1
    );
    g_signal_connect(
        frontend->listMode,
        "notify::selected",
        G_CALLBACK(listModeChanged),
        frontend
    );
    gtk_box_append(GTK_BOX(listHeader), frontend->listMode);
    frontend->sort = gtk_toggle_button_new_with_label(T_("sort.largest"));
    g_signal_connect(frontend->sort, "toggled", G_CALLBACK(sortChanged), frontend);
    // The button takes its wider label's width, read in its own font whenever
    // GTK measures, so a sort switch leaves the panes' widths alone.
    GtkWidget *sortNeed = diskit_need_bin_new(frontend->sort, [sort = frontend->sort](GtkOrientation orientation) {
        if (orientation != GTK_ORIENTATION_HORIZONTAL) return 0;
        auto *label = gtk_button_get_child(GTK_BUTTON(sort));
        int button = 0, shown = 0;
        gtk_widget_measure(sort, orientation, -1, &button, nullptr, nullptr, nullptr);
        gtk_widget_measure(label, orientation, -1, &shown, nullptr, nullptr, nullptr);
        return button - shown + widestText(label, {T_("sort.largest"), T_("sort.smallest")});
    });
    g_object_bind_property(frontend->sort, "visible", sortNeed, "visible", G_BINDING_SYNC_CREATE);
    gtk_box_append(GTK_BOX(listHeader), sortNeed);
    gtk_box_append(GTK_BOX(listBox), listHeader);
    frontend->gatherMode = gtk_toggle_button_new_with_label(T_("gathered.mode"));
    gtk_widget_set_halign(frontend->gatherMode, GTK_ALIGN_END);
    gtk_widget_set_tooltip_text(frontend->gatherMode, T_("gathered.mode.help"));
    g_signal_connect(frontend->gatherMode, "toggled", G_CALLBACK(+[](GtkToggleButton *button, gpointer data) {
        auto *frontend = static_cast<ProductFrontend *>(data);
        if (!frontend->applyingGatherMode && frontend->session != nullptr) du_frontend_gather_mode(frontend->session, gtk_toggle_button_get_active(button));
    }), frontend);
    gtk_box_append(GTK_BOX(listHeader), frontend->gatherMode);

    frontend->aggregateControls = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    auto *aggregateClose = gtk_button_new_with_label(T_("aggregate.close"));
    frontend->aggregateClose = aggregateClose;
    g_signal_connect(aggregateClose, "clicked", G_CALLBACK(+[](GtkButton *, gpointer data) {
        auto *owner = static_cast<ProductFrontend *>(data);
        if (owner->session) du_frontend_aggregate_page(owner->session, 0, -1);
    }), frontend);
    gtk_box_append(GTK_BOX(frontend->aggregateControls), aggregateClose);
    frontend->aggregatePrevious = gtk_button_new_from_icon_name("go-previous-symbolic");
    frontend->aggregateNext = gtk_button_new_from_icon_name("go-next-symbolic");
    gtk_widget_set_tooltip_text(frontend->aggregatePrevious, T_("graph.page.previous"));
    gtk_widget_set_tooltip_text(frontend->aggregateNext, T_("graph.page.next"));
    for (auto *button : {frontend->aggregatePrevious, frontend->aggregateNext}) {
        g_signal_connect(button, "clicked", G_CALLBACK(+[](GtkButton *button, gpointer data) {
            auto *owner = static_cast<ProductFrontend *>(data);
            const auto &page = owner->lifecycle.aggregatePage();
            if (owner->session) du_frontend_aggregate_page(owner->session, page.id,
                page.page + (GTK_WIDGET(button) == owner->aggregateNext ? 1 : -1));
        }), frontend);
        gtk_box_append(GTK_BOX(frontend->aggregateControls), button);
    }
    frontend->aggregateLabel = gtk_label_new("");
    gtk_label_set_wrap(GTK_LABEL(frontend->aggregateLabel), TRUE);
    gtk_box_append(GTK_BOX(frontend->aggregateControls), frontend->aggregateLabel);
    gtk_box_append(GTK_BOX(listBox), frontend->aggregateControls);
    gtk_widget_set_visible(frontend->aggregateControls, FALSE);

    frontend->listStack = gtk_stack_new();
    gtk_stack_set_transition_type(
        GTK_STACK(frontend->listStack),
        GTK_STACK_TRANSITION_TYPE_CROSSFADE
    );
    gtk_widget_set_vexpand(frontend->listStack, TRUE);
    GtkWidget *listScroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(
        GTK_SCROLLED_WINDOW(listScroll),
        GTK_POLICY_NEVER,
        GTK_POLICY_AUTOMATIC
    );
    gtk_widget_set_vexpand(listScroll, TRUE);
    gtk_scrolled_window_set_child(
        GTK_SCROLLED_WINDOW(listScroll),
        makeColumnView(frontend)
    );
    // Each list keeps one row in view and scrolls the rest inside itself.
    gtk_stack_add_named(GTK_STACK(frontend->listStack),
        diskit_need_bin_new(listScroll, [view = frontend->columnView](GtkOrientation orientation) {
            return orientation == GTK_ORIENTATION_VERTICAL ? diskit_first_row_height(view) : 0;
        }), "ranked");
    frontend->treeWorkspace.presentationChanged = [frontend] {
        const auto &state = frontend->treeWorkspace.state();
        if (!state || !frontend->chartContext || !state->sameContext(*frontend->chartContext)) {
            // The projection resets when a context gives way to another or
            // to none. The first state after none keeps it: it was reset when
            // the last state went, and the chart's items follow the
            // lifecycle's projection, which setItems compares.
            if (frontend->chartContext) frontend->chartModel.resetProjection();
            clearItemDetails(frontend);
        }
        frontend->chartContext = state;
        queueChartDraw(frontend);
    };
    frontend->treePane = std::make_unique<DiskitTreePane>(frontend->treeWorkspace);
    frontend->treeWorkspace.detailsChanged = [frontend] { updateItemDetails(frontend); };
    frontend->treePane->detailsRequested = [frontend](auto node, auto *anchor, double x, double y, bool retry, bool hover) {
        if (hover) hoverItemDetails(frontend, node, anchor, x, y, retry);
        else requestItemDetails(frontend, node, anchor, x, y, retry);
    };
    // A click or Space on a row in Gather Items mode or with Ctrl is a Gather
    // click, timed as on the chart (D1, D15); where nothing can be gathered it
    // returns false, so the click only selects. Opening the row, by a
    // double-click or Enter, drops its pending toggle. A pointer Gather click
    // takes the selection with it; Ctrl+Space and Space take none.
    frontend->treePane->gatherClicked = [frontend](const DiskitTreeItem &item, GdkModifierType modifiers, bool pointer) {
        return gatheringWithModifiers(frontend, modifiers) && gatherClick(frontend, item.id, item.kind.c_str(), false, pointer);
    };
    frontend->treePane->selectedClicked = [frontend](std::uint32_t node, GdkModifierType modifiers) {
        if (!gatheringWithModifiers(frontend, modifiers)) deselectAfterClick(frontend, node);
    };
    frontend->treePane->opening = [frontend](std::uint32_t node) { cancelGatherClick(frontend, node); };
    frontend->treeWorkspace.actionsChanged = [frontend] {
        if (frontend->acceptingSnapshot) frontend->snapshotActionsChanged = true;
        else updateItemActions(frontend);
    };
    // A row's menu selects the row's node through selectionRequested, leaving
    // the actions and details to the menu, which sets them as it opens.
    frontend->treePane->contextRequested = [frontend](std::uint32_t node, GtkWidget *anchor, double x, double y) {
        frontend->openingItemMenu = true;
        const bool selected = frontend->treeWorkspace.command(2, node);
        frontend->openingItemMenu = false;
        if (selected) showRevealContextMenu(frontend, anchor, x, y);
    };
    frontend->treeWorkspace.selectionChanging = [frontend] {
        // Cancel old native action delivery immediately after the common core
        // accepts a tree choice, before its snapshot reaches the GTK queue.
        ++frontend->inspectionRequest;
        frontend->pendingOpen.reset(); frontend->pendingReveal.reset();
    };
    frontend->treeWorkspace.selectionRequested = [frontend](std::optional<std::uint32_t> node) {
        g_clear_handle_id(&frontend->deselectClickSource, g_source_remove);
        frontend->selectedNode = node.value_or(0);
        if (!node) closeItemMenu(frontend);
        if (node && frontend->openingItemMenu) selectNode(frontend, *node, false, false, false);
        else if (node && *node != 0) selectNode(frontend, *node, false, false);
        else {
            clearRankedSelection(frontend, false);
            for (auto *button : {frontend->open, frontend->reveal, frontend->revealSecondary})
                if (button) gtk_widget_set_sensitive(button, FALSE);
        }
    };
    frontend->treemapPane = std::make_unique<DiskitTreemapPane>(frontend->treePane->widget(), paned);
    frontend->treemapPane->detailsEntered = [frontend] { clearItemDetails(frontend); };
    frontend->treemapPane->saveFailed = [frontend](const std::string &path, const std::string &reason) {
        showRequestRejection(frontend, rootCheckMessage("workspace.layout-save-failed", path, reason.c_str()).c_str());
    };
    frontend->treemapPane->loadFailed = [frontend](const std::string &path, const std::string &reason) {
        showRequestRejection(frontend, rootCheckMessage("workspace.layout-load-failed", path, reason.c_str()).c_str());
    };
    frontend->treemapPane->emphasisRequested = [frontend](std::optional<std::string> type) {
        frontend->treeWorkspace.emphasize(type);
    };
    // The bridge has no file-type retry entry point. Re-enabling the
    // workspace, as re-entering Treemap does, is the shared route that retries
    // a failed summary (FileTypeState.setWorkspaceEnabled), as on Windows; the
    // tree reloads its retained expansion and selection with it.
    frontend->treemapPane->retryRequested = [frontend] {
        const auto &types = frontend->treeWorkspace.types();
        if (!types || types->phase != "failed" || !frontend->treeWorkspace.enabled()) return;
        frontend->treeWorkspace.setEnabled(false);
        frontend->treeWorkspace.setEnabled(true);
    };
    GtkWidget *fileTypeBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    frontend->fileTypeStatus = gtk_label_new(
        T_("file-type.computing")
    );
    gtk_label_set_xalign(GTK_LABEL(frontend->fileTypeStatus), 0.0F);
    gtk_widget_add_css_class(frontend->fileTypeStatus, "dim-label");
    gtk_box_append(GTK_BOX(fileTypeBox), frontend->fileTypeStatus);
    GtkWidget *fileTypeScroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(
        GTK_SCROLLED_WINDOW(fileTypeScroll),
        GTK_POLICY_NEVER,
        GTK_POLICY_AUTOMATIC
    );
    gtk_widget_set_vexpand(fileTypeScroll, TRUE);
    gtk_scrolled_window_set_child(
        GTK_SCROLLED_WINDOW(fileTypeScroll),
        makeFileTypeView(frontend)
    );
    gtk_box_append(GTK_BOX(fileTypeBox),
        diskit_need_bin_new(fileTypeScroll, [view = frontend->fileTypeView](GtkOrientation orientation) {
            return orientation == GTK_ORIENTATION_VERTICAL ? diskit_first_row_height(view) : 0;
        }));
    gtk_stack_add_named(
        GTK_STACK(frontend->listStack),
        fileTypeBox,
        "file-type"
    );
    gtk_stack_set_visible_child_name(GTK_STACK(frontend->listStack), "ranked");
    GtkWidget *gatherSplit = gtk_paned_new(GTK_ORIENTATION_VERTICAL);
    frontend->gatherSplit = gatherSplit;
    gtk_widget_set_vexpand(gatherSplit, TRUE);
    gtk_paned_set_start_child(GTK_PANED(gatherSplit), frontend->listStack);
    gtk_paned_set_end_child(GTK_PANED(gatherSplit), makeGatheredPane(frontend));
    gtk_paned_set_resize_start_child(GTK_PANED(gatherSplit), TRUE);
    gtk_paned_set_resize_end_child(GTK_PANED(gatherSplit), FALSE);
    frontend->gatherFit = std::make_unique<DiskitFrameWatch>(gatherSplit, [frontend] { return fitGatheredPane(frontend); });
    frontend->gatherFit->armOn(frontend->gatherStatus, "notify::visible");
    frontend->gatherFit->armOn(frontend->listStack, "map");
    gtk_box_append(GTK_BOX(listBox), gatherSplit);
    frontend->details = gtk_label_new(T_("selection.none"));
    gtk_label_set_xalign(GTK_LABEL(frontend->details), 0.0F);
    gtk_label_set_wrap(GTK_LABEL(frontend->details), TRUE);
    gtk_widget_add_css_class(frontend->details, "dim-label");
    gtk_box_append(GTK_BOX(listBox), frontend->details);
    GtkWidget *actions = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_widget_set_halign(actions, GTK_ALIGN_END);
    frontend->open = diskit_identified_button("item.open", T_("open.label"));
    gtk_widget_set_tooltip_text(
        frontend->open,
        T_("open.tooltip")
    );
    gtk_widget_set_sensitive(frontend->open, FALSE);
    g_signal_connect(frontend->open, "clicked", G_CALLBACK(openRequested), frontend);
    gtk_box_append(GTK_BOX(actions), frontend->open);
    frontend->revealSecondary = gtk_button_new_with_label(
        T_("reveal.label")
    );
    gtk_widget_set_sensitive(frontend->revealSecondary, FALSE);
    g_signal_connect(
        frontend->revealSecondary,
        "clicked",
        G_CALLBACK(revealRequested),
        frontend
    );
    gtk_box_append(GTK_BOX(actions), frontend->revealSecondary);
    frontend->selectionActions = actions;
    gtk_box_append(GTK_BOX(listBox), actions);
    gtk_paned_set_end_child(GTK_PANED(paned), listBox);
    gtk_box_append(GTK_BOX(outer), frontend->treemapPane->widget());
    frontend->treemapFooter = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_widget_set_margin_start(frontend->treemapFooter, 12);
    gtk_widget_set_margin_end(frontend->treemapFooter, 12);
    gtk_box_append(GTK_BOX(outer), frontend->treemapFooter);
    gtk_widget_set_visible(frontend->treemapFooter, FALSE);
    return outer;
}

// The Treemap shows ranked rows only for an aggregate or file-type member page.
bool rankedRowsDormant(const ProductFrontend *frontend)
{
    const auto &lifecycle = frontend->lifecycle;
    return gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(frontend->treemap))
        && lifecycle.aggregatePage().pages == 0
        && !(lifecycle.fileTypeGraphActive() && !lifecycle.fileTypeGroup().empty());
}

void presentRankedRows(ProductFrontend *frontend)
{
    const auto &lifecycle = frontend->lifecycle;
    if (rankedRowsDormant(frontend)) {
        frontend->rankedRowsHeld = true;
        frontend->rankedRowsView.reset();
        return;
    }
    frontend->rankedRowsHeld = false;
    // While a scan runs, rows already shown keep their places as their values
    // update, and new rows follow in the scan's order; the scan's own order
    // applies when it ends, and at once for another scan, folder, sort, list,
    // member page or group page. A
    // shown row the scan no longer lists drops out.
    const RankedRowsView view{frontend->delivery, lifecycle.focusedNode(), lifecycle.ascending(), lifecycle.listMode(),
        lifecycle.aggregatePage().id, lifecycle.aggregatePage().page, lifecycle.fileTypeGroup(), lifecycle.fileTypePage()};
    const bool running = lifecycle.state() == "scanning" || lifecycle.state() == "cancelling";
    const bool keepPlaces = running && frontend->rankedRowsView == view;
    frontend->rankedRowsView = running ? std::optional(view) : std::nullopt;
    // The rows are the list's, each with its coverage, in the list's order or
    // kept in place, and only this function changes them. When the list (by
    // its version), the coverage and the ordering are those the shown rows
    // were made from, so are the rows: kept places repeat themselves, the
    // shown rows holding the list's IDs, distinct in the core's lists, in
    // their kept order.
    auto &shownFrom = frontend->rankedRowsInputs;
    const auto &covered = lifecycle.gathered().covered;
    if (shownFrom.listVersion == lifecycle.listVersion() && shownFrom.keptPlaces == keepPlaces && shownFrom.covered == covered) {
        return;
    }
    shownFrom.listVersion = lifecycle.listVersion();
    shownFrom.covered = covered;
    shownFrom.keptPlaces = keepPlaces;
    auto &ordered = frontend->rankedOrder;
    ordered.clear();
    for (const auto &item : lifecycle.list()) ordered.emplace_back(G_MAXUINT, &item);
    if (keepPlaces) {
        // A row shown twice keeps its first place.
        auto &shown = frontend->shownRows;
        shown.clear();
        for (guint position = 0; position < g_list_model_get_n_items(G_LIST_MODEL(frontend->rows)); ++position)
            shown.emplace_back(rowIDAt(frontend, position), position);
        std::sort(shown.begin(), shown.end());
        for (auto &[place, item] : ordered) {
            const auto found = std::lower_bound(shown.begin(), shown.end(), std::pair<std::uint32_t, guint>(item->id, 0));
            if (found != shown.end() && found->first == item->id) place = found->second;
        }
        // By place, then by the list's order, which the pointers follow.
        std::sort(ordered.begin(), ordered.end());
    }
    auto &encoded = frontend->encodedRows;
    auto &pointers = frontend->rowPointers;
    encoded.resize(ordered.size());
    for (std::size_t index = 0; index < ordered.size(); ++index) {
        encodeRow(encoded[index], *ordered[index].second);
        encoded[index] += gatherContains(lifecycle.gathered().covered, ordered[index].second->id) ? "\t1" : "\t0";
    }
    pointers.clear();
    for (const auto &row : encoded) pointers.push_back(row.c_str());
    pointers.push_back(nullptr);
    // Only the rows whose shown values changed are replaced, one splice per
    // run of them, as the File Types rows are, so the other rows keep their
    // binding. A replaced row binds again: a list item cannot change in place.
    // simplified: rows are matched by place, so a row added or removed
    // mid-list replaces every row after it; upgrade path: match rows by ID.
    const guint shown = g_list_model_get_n_items(G_LIST_MODEL(frontend->rows));
    const guint kept = std::min<guint>(shown, encoded.size());
    auto rowChanged = [&](guint position) {
        return encoded[position] != gtk_string_list_get_string(frontend->rows, position);
    };
    // The focused row keeps keyboard focus, by identity and without
    // scrolling: a replaced row would hand it to another row (F5.4). Only
    // the splice that replaces it reads its ID; other splices leave focus.
    std::uint32_t focused = 0;
    guint focusedAt = GTK_INVALID_LIST_POSITION;
    bool unchanged = true;
    auto replace = [&](guint position, guint removed) {
        if (unchanged) focusedAt = focusedRankedPosition(frontend);
        if (position <= focusedAt && focusedAt < position + removed) focused = rowIDAt(frontend, focusedAt);
        unchanged = false;
        frontend->applyingSelection = true;
        gtk_string_list_splice(frontend->rows, position, removed, pointers.data() + position);
        frontend->applyingSelection = false;
    };
    // A run that reaches the last kept row is replaced in one splice with the
    // rows added or removed after it.
    guint tail = kept;
    for (guint position = 0; position < kept; ++position) {
        if (!rowChanged(position)) continue;
        guint end = position + 1;
        while (end < kept && rowChanged(end)) ++end;
        if (end == kept) { tail = position; break; }
        // The splice reads its rows up to a null.
        pointers[end] = nullptr;
        replace(position, end - position);
        pointers[end] = encoded[end].c_str();
        position = end;
    }
    if (tail < kept || shown != encoded.size()) replace(tail, shown - tail);
    if (!unchanged) {
        for (std::size_t position = 0; focused != 0 && position < ordered.size(); ++position) {
            if (ordered[position].second->id != focused) continue;
            GtkScrollInfo *still = gtk_scroll_info_new();
            gtk_scroll_info_set_enable_horizontal(still, FALSE);
            gtk_scroll_info_set_enable_vertical(still, FALSE);
            gtk_column_view_scroll_to(GTK_COLUMN_VIEW(frontend->columnView), static_cast<guint>(position), nullptr,
                GTK_LIST_SCROLL_FOCUS, still);
            break;
        }
        ++frontend->rankedModelReplacements;
        // A content-only replacement keeps the last press: it is checked
        // against node, scan and folder when used, so a double-click
        // straddling a refresh during a scan still opens.
    }
}

// The chart's accessible description: the mode shown, the result, the selected
// item and the capacity. Each lifecycle update publishes it, and so does a mode
// change, so its mode word follows the mode at once.
std::string describeChart(const ProductFrontend *frontend, std::uint32_t selected)
{
    const auto &lifecycle = frontend->lifecycle;
    const DiskitHierarchyItem *selectedItem = frontend->chartModel.item(selected);
    const char *mode = gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(frontend->treemap))
        ? T_("chart.mode")
        : T_("chart.mode.sunburst");
    char *chartDescription = nullptr;
    if (selectedItem != nullptr) {
        // While the chart holds this visualization version, its items are the
        // visualization, and the chart's index gives the item's place in it.
        const auto selectedPosition = frontend->chartItemsVersion == lifecycle.visualizationVersion()
            ? lifecycle.visualization().begin() + static_cast<std::ptrdiff_t>(frontend->chartModel.indexFor(selected))
            : std::find_if(
            lifecycle.visualization().begin(),
            lifecycle.visualization().end(),
            [selected](const DiskitHierarchyItem &item) { return item.id == selected; }
        );
        const std::size_t position = selectedPosition == lifecycle.visualization().end()
            ? 0
            : static_cast<std::size_t>(
                std::distance(lifecycle.visualization().begin(), selectedPosition) + 1
            );
        char *selectedBytes = g_format_size(selectedItem->bytes);
        // Names isolated as F_ isolates them, so each keeps its order right to
        // left.
        chartDescription = g_strdup_printf(
            T_("chart.accessible-description.selected"),
            mode,
            diskit_isolate(lifecycle.rootName()).c_str(),
            lifecycle.visualization().size(),
            lifecycle.isIncomplete()
                ? T_("chart.completeness")
                : T_("chart.completeness.complete"),
            position,
            lifecycle.visualization().size(),
            diskit_isolate(selectedItem->name).c_str(),
            diskit_item_kind(selectedItem->kind),
            diskit_isolate(selectedBytes).c_str(),
            selectedItem->incomplete
                ? T_("chart.item-state")
                : T_("chart.item-state.complete"),
            selectedItem->aggregate
                ? T_("chart.item-state.aggregate")
                : T_("chart.item-state.ordinary-item")
        );
        g_free(selectedBytes);
    } else {
        chartDescription = g_strdup_printf(
            T_("chart.accessible-description.empty-selection"),
            mode,
            diskit_isolate(lifecycle.rootName()).c_str(),
            lifecycle.visualization().size(),
            lifecycle.isIncomplete()
                ? T_("chart.completeness")
                : T_("chart.completeness.complete")
        );
    }
    if (!lifecycle.visualization().empty()) {
        // The chart centre draws the scope's size rounded; assistive
        // technology also gets it exact, in GLib's long size format.
        char *exact = g_format_size_full(lifecycle.visualization().front().bytes, G_FORMAT_SIZE_LONG_FORMAT);
        // Isolated as F_ isolates a size.
        const std::string combined = F_("list.join-sentence", {{"first", chartDescription}, {"second", diskit_isolate(exact)}});
        g_free(chartDescription); g_free(exact);
        chartDescription = g_strdup(combined.c_str());
    }
    if (lifecycle.capacity().capacityBytes > 0) {
        const auto &capacity = lifecycle.capacity();
        char *accounted = g_format_size(capacity.accountedBytes);
        char *unfinished = g_format_size(capacity.unfinishedBytes);
        char *unaccounted = g_format_size(capacity.unaccountedBytes);
        char *free = g_format_size(capacity.freeBytes);
        const std::string capacityDescription = F_("capacity.accessible-description",
            {{"accounted", accounted}, {"unfinished", unfinished}, {"unaccounted", unaccounted}, {"free", free}});
        const std::string combined = F_("list.join-sentence", {{"first", chartDescription}, {"second", capacityDescription}});
        g_free(chartDescription);
        chartDescription = g_strdup(combined.c_str());
        g_free(accounted); g_free(unfinished); g_free(unaccounted); g_free(free);
    }
    std::string description = chartDescription;
    g_free(chartDescription);
    return description;
}

void publishChartDescription(ProductFrontend *frontend, std::uint32_t selected)
{
    const auto description = describeChart(frontend, selected);
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(frontend->chart),
        GTK_ACCESSIBLE_PROPERTY_LABEL,
        T_("chart.accessible-name"),
        GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
        description.c_str(),
        -1
    );
}

void updateResults(ProductFrontend *frontend)
{
    const auto &lifecycle = frontend->lifecycle;
    const bool visible = !lifecycle.visualization().empty() || !lifecycle.list().empty();
    gtk_widget_set_visible(frontend->results, visible);
    if (!visible) return;

    frontend->chartModel.setCapacity(lifecycle.capacity());
    const auto &aggregate = lifecycle.aggregatePage();
    gtk_widget_set_visible(frontend->aggregateControls, aggregate.pages > 0);
    gtk_widget_set_sensitive(frontend->aggregatePrevious, aggregate.page > 0);
    gtk_widget_set_sensitive(frontend->aggregateNext, aggregate.page + 1 < aggregate.pages);
    const std::string aggregateText = aggregate.state == "loading" ? T_("aggregate.loading")
        : aggregate.state == "failed" ? T_("aggregate.failed")
        : F_("aggregate.page", {{"page", diskit_integer(static_cast<std::uint64_t>(aggregate.page) + 1)},
            {"pages", diskit_integer(static_cast<std::uint64_t>(aggregate.pages))}});
    gtk_label_set_text(GTK_LABEL(frontend->aggregateLabel), aggregateText.c_str());
    // Each change to the visualization bumps its version, so an unchanged
    // version means the chart already holds these items, and setItems would
    // copy them only to find them equal.
    if (frontend->chartItemsVersion != lifecycle.visualizationVersion()) {
        frontend->chartModel.setItems(lifecycle.visualization());
        frontend->chartItemsVersion = lifecycle.visualizationVersion();
    }
    const bool fileTypeMode = lifecycle.listMode() == "fileType";
    // Accepted shared selection is authoritative. A recycled native row can
    // still name the previous scope after navigation has cleared selection.
    const std::uint32_t rankedSelected = lifecycle.selectedNode().value_or(0);
    const bool memberView = lifecycle.fileTypeGraphActive() && !lifecycle.fileTypeGroup().empty();
    const std::uint32_t selected = fileTypeMode && !memberView ? lifecycle.selectedNode().value_or(0) : rankedSelected;
    // A node not yet selected takes the chart's selection and its draw from
    // selectNode, below, so the chart's selection is set once.
    const bool selecting = selected != 0 && selected != frontend->selectedNode;
    if (!selecting) frontend->chartModel.setSelected(selected);
    publishChartDescription(frontend, selected);
    if (!selecting) queueChartDraw(frontend);

    const unsigned replacements = frontend->rankedModelReplacements;
    presentRankedRows(frontend);
    if (selected != 0) {
        // Reveal and Open are set once, below, after the updates between. A
        // node already selected is not selected again: a snapshot can change
        // only its details, from its data, and its Results row, which replaced
        // rows drop.
        if (selecting) selectNode(frontend, selected, false, false, false);
        else if (frontend->rankedModelReplacements != replacements) syncRankedSelection(frontend, selected);
        updateSelectionDetails(frontend, selected);
    } else if (frontend->treeWorkspace.enabled()) {
        // The workspace has an independent optional identity. Selecting root
        // zero must not leave the legacy chart/action controls on the old item.
        if (frontend->selectedNode != 0 || !lifecycle.selectedNode()) {
            ++frontend->inspectionRequest;
            frontend->pendingReveal.reset(); frontend->pendingOpen.reset();
        }
        clearRankedSelection(frontend, false, false);
        if (lifecycle.selectedNode())
            gtk_label_set_text(GTK_LABEL(frontend->details), lifecycle.rootName().c_str());
    } else {
        clearRankedSelection(frontend, false, false);
    }

    auto &encodedTypes = frontend->encodedTypeRows;
    auto &typePointers = frontend->rowPointers;
    // The rows change only with their version, so an unchanged one encodes and
    // compares none of them.
    const bool typeRowsChanged = frontend->fileTypeRowsVersion != lifecycle.fileTypesVersion();
    if (typeRowsChanged) {
        encodedTypes.resize(lifecycle.fileTypes().size());
        for (std::size_t index = 0; index < encodedTypes.size(); ++index) {
            encodeFileTypeRow(encodedTypes[index], lifecycle.fileTypes()[index]);
        }
        typePointers.clear();
        for (const auto &row : encodedTypes) typePointers.push_back(row.c_str());
        typePointers.push_back(nullptr);
    }
    // A selected type stays selected while it is listed (D12); an open group
    // page selects its own type.
    const std::string selectedType = memberView ? lifecycle.fileTypeGroup() : frontend->selectedFileType;
    guint selectedTypePosition = GTK_INVALID_LIST_POSITION;
    for (guint i = 0; i < lifecycle.fileTypes().size(); ++i)
        if (lifecycle.fileTypes()[i].type == selectedType) selectedTypePosition = i;
    frontend->applyingFileTypeSelection = true;
    // Only the rows whose shown values changed are replaced, one splice per
    // run of them, so the other rows keep their binding, selection and focus.
    // A replaced row binds again: a list item cannot change in place.
    // simplified: rows are matched by place, so a type added or removed
    // mid-list replaces every row after it; upgrade path: match rows by type.
    const guint shownTypes = typeRowsChanged ? g_list_model_get_n_items(G_LIST_MODEL(frontend->fileTypeRows)) : 0;
    const guint keptTypes = typeRowsChanged ? std::min<guint>(shownTypes, encodedTypes.size()) : 0;
    auto typeRowChanged = [&](guint position) {
        return encodedTypes[position] != gtk_string_list_get_string(frontend->fileTypeRows, position);
    };
    // A run that reaches the last kept row is replaced in one splice with the
    // rows added or removed after it.
    guint typeTail = keptTypes;
    for (guint position = 0; position < keptTypes; ++position) {
        if (!typeRowChanged(position)) continue;
        guint end = position + 1;
        while (end < keptTypes && typeRowChanged(end)) ++end;
        if (end == keptTypes) { typeTail = position; break; }
        // The splice reads its rows up to a null.
        typePointers[end] = nullptr;
        gtk_string_list_splice(frontend->fileTypeRows, position, end - position, typePointers.data() + position);
        typePointers[end] = encodedTypes[end].c_str();
        position = end;
    }
    if (typeTail < keptTypes || (typeRowsChanged && shownTypes != encodedTypes.size()))
        gtk_string_list_splice(frontend->fileTypeRows, typeTail, shownTypes - typeTail, typePointers.data() + typeTail);
    frontend->fileTypeRowsVersion = lifecycle.fileTypesVersion();
    setFileTypeSelection(frontend, selectedTypePosition);
    frontend->applyingFileTypeSelection = false;
    frontend->selectedFileType = selectedTypePosition == GTK_INVALID_LIST_POSITION ? std::string() : selectedType;
    frontend->applyingListMode = true;
    gtk_drop_down_set_selected(
        GTK_DROP_DOWN(frontend->listMode),
        fileTypeMode ? 1 : 0
    );
    frontend->applyingListMode = false;
    gtk_stack_set_visible_child_name(
        GTK_STACK(frontend->listStack),
        fileTypeMode && !memberView ? "file-type" : "ranked"
    );
    gtk_widget_set_visible(frontend->sort, !fileTypeMode && aggregate.pages == 0);
    const std::string &fileTypeState = lifecycle.fileTypeState();
    const bool fileTypeReady = fileTypeState == "ready";
    gtk_widget_set_visible(frontend->fileTypeView, fileTypeReady);
    gtk_widget_set_visible(frontend->fileTypeStatus, !fileTypeReady);
    const char *fileTypeMessage = T_("file-type.computing");
    if (fileTypeState == "empty") {
        fileTypeMessage = T_("file-type.empty");
    } else if (fileTypeState == "failed") {
        fileTypeMessage = lifecycle.fileTypeError().empty()
            ? T_("file-type.failed")
            : lifecycle.fileTypeError().c_str();
    } else if (fileTypeState == "unavailable") {
        fileTypeMessage = T_("file-type.unavailable");
    }
    gtk_label_set_text(GTK_LABEL(frontend->fileTypeStatus), fileTypeMessage);
    frontend->applyingGrouping = true;
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(fileTypeMode ? frontend->fileTypeGrouping : frontend->hierarchyGrouping), TRUE);
    frontend->applyingGrouping = false;
    for (auto *button : {frontend->fileTypeAll, frontend->fileTypePrevious, frontend->fileTypeNext}) gtk_widget_set_visible(button, memberView);
    gtk_widget_set_sensitive(frontend->fileTypePrevious, lifecycle.fileTypePage() > 0);
    gtk_widget_set_sensitive(frontend->fileTypeNext, lifecycle.fileTypePage() + 1 < lifecycle.fileTypePages());
    const std::string pageLabel = memberView ? F_("graph.page", {{"type", diskit_file_type(lifecycle.fileTypeGroup())}, {"page", diskit_integer(static_cast<std::uint64_t>(lifecycle.fileTypePage()) + 1)}, {"pages", diskit_integer(static_cast<std::uint64_t>(lifecycle.fileTypePages()))}}) : fileTypeMode ? T_("graph.types.select") : "";
    gtk_label_set_text(GTK_LABEL(frontend->fileTypeGroupLabel), pageLabel.c_str());
    updateFileTypeChartEmphasis(frontend);
    frontend->applyingSort = true;
    gtk_toggle_button_set_active(
        GTK_TOGGLE_BUTTON(frontend->sort),
        lifecycle.ascending()
    );
    frontend->applyingSort = false;
    gtk_widget_set_sensitive(frontend->back, lifecycle.capabilities().canGoBack);
    gtk_widget_set_sensitive(frontend->forward, lifecycle.capabilities().canGoForward);
    gtk_widget_set_sensitive(frontend->parent, lifecycle.capabilities().canGoToParent);
    gtk_widget_set_sensitive(frontend->volumes, lifecycle.isTerminal() && !lifecycle.gathered().running); // D23

    // Rebuild only when a crumb's identity or label (their version) or its
    // sensitivity (the focused node) changed, so a routine snapshot leaves a
    // keyboard-focused crumb in place, and builds no key to find so.
    const std::pair breadcrumbInputs{lifecycle.breadcrumbsVersion(), lifecycle.focusedNode()};
    if (breadcrumbInputs != frontend->breadcrumbShown) {
        frontend->breadcrumbShown = breadcrumbInputs;
        GtkRoot *root = gtk_widget_get_root(frontend->breadcrumb);
        GtkWidget *focus = root != nullptr ? gtk_root_get_focus(root) : nullptr;
        std::optional<std::uint32_t> focusedCrumb;
        if (focus != nullptr && gtk_widget_is_ancestor(focus, frontend->breadcrumb)) {
            focusedCrumb = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(focus), "diskit-breadcrumb-id"));
        }
        GtkWidget *child = gtk_widget_get_first_child(frontend->breadcrumb);
        while (child != nullptr) {
            GtkWidget *next = gtk_widget_get_next_sibling(child);
            gtk_box_remove(GTK_BOX(frontend->breadcrumb), child);
            child = next;
        }
        GtkWidget *sameCrumb = nullptr;
        GtkWidget *deepestEnabled = nullptr;
        for (std::size_t index = 0; index < lifecycle.breadcrumbs().size(); ++index) {
            const auto &crumb = lifecycle.breadcrumbs()[index];
            GtkWidget *button = gtk_button_new_with_label(crumb.name.c_str());
            // A long name elides inside its crumb (M12).
            gtk_label_set_ellipsize(GTK_LABEL(gtk_button_get_child(GTK_BUTTON(button))), PANGO_ELLIPSIZE_MIDDLE);
            gtk_widget_add_css_class(button, "flat");
            const bool enabled = crumb.id != lifecycle.focusedNode();
            gtk_widget_set_sensitive(button, enabled);
            if (enabled) deepestEnabled = button;
            if (enabled && focusedCrumb == crumb.id) sameCrumb = button;
            g_object_set_data(
                G_OBJECT(button),
                "diskit-breadcrumb-id",
                GUINT_TO_POINTER(crumb.id)
            );
            g_signal_connect(button, "clicked", G_CALLBACK(breadcrumbRequested), frontend);
            gtk_box_append(GTK_BOX(frontend->breadcrumb), button);
            if (index + 1 < lifecycle.breadcrumbs().size()) {
                GtkWidget *separator = gtk_image_new_from_icon_name("go-next-symbolic");
                gtk_widget_add_css_class(separator, "dim-label");
                gtk_box_append(GTK_BOX(frontend->breadcrumb), separator);
            }
        }
        // Keyboard focus follows the focused crumb's node. When that node is
        // gone or is now the current folder, it moves to the deepest enabled
        // crumb, the nearest ancestor of the current folder, else to the chart.
        if (focusedCrumb.has_value()) {
            gtk_widget_grab_focus(
                sameCrumb != nullptr ? sameCrumb
                    : deepestEnabled != nullptr ? deepestEnabled
                    : frontend->chart
            );
        }
        revealCurrentBreadcrumb(
            gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(frontend->breadcrumbScroll)),
            frontend->breadcrumb
        );
    }
    // One answer for Reveal and Open (Open's check is Reveal's).
    std::optional<std::uint32_t> looked;
    const bool inspect = canRequestReveal(frontend, &looked);
    gtk_widget_set_sensitive(frontend->reveal, inspect);
    gtk_widget_set_sensitive(frontend->revealSecondary, inspect);
    gtk_widget_set_sensitive(frontend->open, inspect);
    // A snapshot's held actions announcement: the rest of updateItemActions,
    // the open menu, from the same answer.
    if (std::exchange(frontend->snapshotActionsChanged, false)) updateItemMenu(frontend, inspect, looked);
    if (frontend->session == nullptr && frontend->pendingReveal.has_value()
        && frontend->pendingReveal
            == lifecycle.validatedInspectionNode().value_or(0)) {
        const std::uint32_t pending = *frontend->pendingReveal;
        frontend->pendingReveal.reset();
        if (frontend->selectedNode == pending) dispatchValidatedReveal(frontend);
    }
    if (frontend->session == nullptr && frontend->pendingOpen.has_value()
        && frontend->pendingOpen
            == lifecycle.validatedInspectionNode().value_or(0)) {
        const std::uint32_t pending = *frontend->pendingOpen;
        frontend->pendingOpen.reset();
        if (frontend->selectedNode == pending) dispatchValidatedOpen(frontend);
    }
}

void updateLifecycle(ProductFrontend *frontend)
{
    DiskitLifecycle &lifecycle = frontend->lifecycle;
    if (frontend->browsingVolumes) {
        gtk_widget_set_visible(frontend->modeSwitcher, FALSE);
        gtk_widget_set_visible(frontend->groupingControls, FALSE);
        gtk_widget_set_visible(frontend->rescan, FALSE);
        gtk_widget_set_visible(frontend->cancel, FALSE);
        gtk_stack_set_visible_child_name(GTK_STACK(frontend->stack), "overview");
        return;
    }
    if (lifecycle.state() == "idle") {
        gtk_widget_set_visible(frontend->modeSwitcher, FALSE);
        gtk_widget_set_visible(frontend->groupingControls, FALSE);
        gtk_widget_set_visible(frontend->rescan, FALSE);
        gtk_widget_set_visible(frontend->cancel, FALSE);
        gtk_stack_set_visible_child_name(GTK_STACK(frontend->stack), "overview");
        return;
    }
    if (lifecycle.isSuccessfulEmpty()) {
        gtk_widget_set_visible(frontend->modeSwitcher, FALSE);
        gtk_widget_set_visible(frontend->groupingControls, FALSE);
        gtk_widget_set_visible(frontend->rescan, TRUE);
        gtk_widget_set_visible(frontend->cancel, FALSE);
        gtk_stack_set_visible_child_name(GTK_STACK(frontend->stack), "empty");
        gtk_widget_set_sensitive(frontend->rescan, lifecycle.capabilities().canRescan);
        gtk_widget_set_sensitive(frontend->cancel, FALSE);
        return;
    }

    gtk_stack_set_visible_child_name(GTK_STACK(frontend->stack), "lifecycle");
    gtk_widget_set_visible(frontend->rescan, lifecycle.capabilities().canRescan);
    gtk_widget_set_visible(
        frontend->cancel,
        lifecycle.capabilities().canCancel || lifecycle.state() == "cancelling"
    );
    gtk_widget_set_visible(
        frontend->modeSwitcher,
        !lifecycle.visualization().empty() || !lifecycle.list().empty()
    );
    gtk_widget_set_visible(
        frontend->groupingControls,
        !lifecycle.visualization().empty() || !lifecycle.list().empty()
    );
    gtk_image_set_from_icon_name(GTK_IMAGE(frontend->statusIcon), stateIcon(lifecycle));
    const bool staleRescan = lifecycle.state() == "stale"
        && lifecycle.capabilities().canRescan;
    gtk_widget_set_sensitive(frontend->statusAction, staleRescan);
    gtk_widget_set_focusable(frontend->statusAction, staleRescan);
    gtk_widget_set_tooltip_text(
        frontend->statusAction,
        staleRescan
            ? T_("status.stale.rescan")
            : nullptr
    );
    gtk_accessible_update_property(
        GTK_ACCESSIBLE(frontend->statusAction),
        GTK_ACCESSIBLE_PROPERTY_LABEL,
        staleRescan
            ? T_("status.stale.rescan")
            : T_("status.icon"),
        -1
    );
    std::string title = localizedStateTitle(lifecycle);
    gtk_label_set_text(GTK_LABEL(frontend->statusTitle), title.c_str());
    // A stale cause can name a long path: keep both ends of the line, and
    // repeat the cause with its explanation in the tooltip and description.
    const bool staleCause = lifecycle.state() == "stale" && !lifecycle.staleCauseText().empty();
    gtk_label_set_ellipsize(
        GTK_LABEL(frontend->statusTitle),
        staleCause ? PANGO_ELLIPSIZE_MIDDLE : PANGO_ELLIPSIZE_END
    );
    const std::string staleHelp = staleCause
        ? lifecycle.staleCauseText() + "\n" + T_("status.stale-help")
        : std::string();
    gtk_widget_set_tooltip_text(frontend->statusTitle, staleCause ? staleHelp.c_str() : nullptr);
    if (staleCause) {
        gtk_accessible_update_property(
            GTK_ACCESSIBLE(frontend->statusTitle),
            GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
            staleHelp.c_str(),
            -1
        );
    } else {
        gtk_accessible_reset_property(
            GTK_ACCESSIBLE(frontend->statusTitle),
            GTK_ACCESSIBLE_PROPERTY_DESCRIPTION
        );
    }
    showStatusDescription(frontend);

    const bool busy = lifecycle.state() == "scanning"
        || lifecycle.state() == "cancelling";
    gtk_widget_set_visible(frontend->progress, busy);
    if (busy) gtk_spinner_start(GTK_SPINNER(frontend->progress));
    else gtk_spinner_stop(GTK_SPINNER(frontend->progress));

    char *bytes = g_format_size(lifecycle.progress().bytes);
    char *summary = g_strdup_printf(
        T_("status.summary"),
        diskit_isolate(bytes).c_str(),
        static_cast<unsigned long long>(lifecycle.progress().nodes),
        static_cast<unsigned long long>(lifecycle.progress().completedContainers),
        static_cast<unsigned long long>(
            lifecycle.progress().completedContainers + lifecycle.progress().pendingContainers
        ),
        static_cast<unsigned long long>(lifecycle.revision())
    );
    gtk_label_set_text(GTK_LABEL(frontend->summary), diskit_lead_direction(summary).c_str());
    g_free(summary);
    g_free(bytes);
    updateIssuePopover(frontend);

    gtk_widget_set_sensitive(frontend->cancel, lifecycle.capabilities().canCancel);
    gtk_widget_set_sensitive(frontend->rescan, lifecycle.capabilities().canRescan);
    gtk_widget_set_visible(
        frontend->failure,
        lifecycle.isFailedWithoutResults()
    );
    if (lifecycle.state() == "failed") {
        gtk_label_set_text(
            GTK_LABEL(frontend->failureDescription),
            lifecycle.error().empty()
                ? T_("guidance.failed")
                : lifecycle.error().c_str()
        );
    }
    updateResults(frontend);
}

void cancelRequested(GtkButton *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    frontend->lifecycle.requestCancel();
    updateLifecycle(frontend);
}

void rescanRequested(GtkButton *, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    if (frontend->lifecycle.gathered().running) return;
    // An open folder is read again into the results shown; at the top, the
    // scan starts anew.
    if (frontend->session != nullptr && du_frontend_rescan_folder(frontend->session,
            scanFollowsLinks(frontend), scanCrossesVolumes(frontend))) {
        clearLaunchFailure(frontend);
        return;
    }
    if (frontend->authorizedRoot != nullptr && beginScannerLifetime(frontend)) {
        clearLaunchFailure(frontend);
        frontend->browsingVolumes = false;
        frontend->lifecycle.beginSession();
        du_frontend_start(frontend->session, frontend->rootPath.c_str(),
            scanFollowsLinks(frontend), scanCrossesVolumes(frontend));
    }
}

GtkWidget *makeLifecyclePage(ProductFrontend *frontend)
{
    GtkWidget *outer = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_name(outer, "diskit-lifecycle-result");

    gtk_box_append(GTK_BOX(outer), makeNavigationBar(frontend));
    gtk_box_append(GTK_BOX(outer), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL));

    GtkWidget *statusRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    frontend->statusRow = statusRow;
    gtk_widget_set_margin_start(statusRow, 16);
    gtk_widget_set_margin_end(statusRow, 16);
    GtkWidget *statusPrimary = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_set_hexpand(statusPrimary, TRUE);
    frontend->statusAction = gtk_button_new();
    gtk_widget_add_css_class(frontend->statusAction, "flat");
    gtk_widget_add_css_class(frontend->statusAction, "diskit-status-action");
    gtk_widget_set_sensitive(frontend->statusAction, FALSE);
    gtk_widget_set_focusable(frontend->statusAction, FALSE);
    g_signal_connect(
        frontend->statusAction,
        "clicked",
        G_CALLBACK(rescanRequested),
        frontend
    );
    frontend->statusIcon = gtk_image_new_from_icon_name("content-loading-symbolic");
    gtk_image_set_pixel_size(GTK_IMAGE(frontend->statusIcon), 16);
    gtk_button_set_child(
        GTK_BUTTON(frontend->statusAction),
        frontend->statusIcon
    );
    gtk_box_append(GTK_BOX(statusPrimary), frontend->statusAction);

    frontend->statusTitle = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(frontend->statusTitle), 0.0F);
    gtk_label_set_ellipsize(GTK_LABEL(frontend->statusTitle), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(frontend->statusTitle, "heading");
    gtk_box_append(GTK_BOX(statusPrimary), frontend->statusTitle);
    frontend->statusDescription = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(frontend->statusDescription), 0.0F);
    gtk_label_set_ellipsize(GTK_LABEL(frontend->statusDescription), PANGO_ELLIPSIZE_END);
    gtk_widget_set_hexpand(frontend->statusDescription, TRUE);
    gtk_widget_add_css_class(frontend->statusDescription, "dim-label");
    gtk_box_append(GTK_BOX(statusPrimary), frontend->statusDescription);
    frontend->progress = gtk_spinner_new();
    gtk_box_append(GTK_BOX(statusPrimary), frontend->progress);
    gtk_box_append(GTK_BOX(statusRow), statusPrimary);

    frontend->summary = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(frontend->summary), 1.0F);
    gtk_label_set_ellipsize(GTK_LABEL(frontend->summary), PANGO_ELLIPSIZE_START);
    gtk_widget_set_hexpand(frontend->summary, TRUE);
    gtk_widget_add_css_class(frontend->summary, "numeric");
    gtk_box_append(GTK_BOX(statusRow), frontend->summary);

    frontend->issues = gtk_menu_button_new();
    gtk_widget_add_css_class(frontend->issues, "flat");
    gtk_widget_set_visible(frontend->issues, FALSE);
    gtk_widget_set_tooltip_text(
        frontend->issues,
        T_("issues.open")
    );
    GtkWidget *issueButtonContent = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_box_append(
        GTK_BOX(issueButtonContent),
        gtk_image_new_from_icon_name("dialog-warning-symbolic")
    );
    frontend->issueCount = gtk_label_new("");
    gtk_widget_add_css_class(frontend->issueCount, "numeric");
    gtk_box_append(GTK_BOX(issueButtonContent), frontend->issueCount);
    gtk_menu_button_set_child(GTK_MENU_BUTTON(frontend->issues), issueButtonContent);

    frontend->issuePopover = gtk_popover_new();
    GtkWidget *issueContent = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_set_margin_top(issueContent, 14);
    gtk_widget_set_margin_bottom(issueContent, 14);
    gtk_widget_set_margin_start(issueContent, 16);
    gtk_widget_set_margin_end(issueContent, 16);
    GtkWidget *issueHeading = gtk_label_new(T_("issues.heading"));
    gtk_label_set_xalign(GTK_LABEL(issueHeading), 0.0F);
    gtk_widget_add_css_class(issueHeading, "heading");
    gtk_box_append(GTK_BOX(issueContent), issueHeading);
    GtkWidget *issueExplanation = gtk_label_new(T_("issues.explanation"));
    gtk_label_set_xalign(GTK_LABEL(issueExplanation), 0.0F);
    gtk_label_set_wrap(GTK_LABEL(issueExplanation), TRUE);
    gtk_widget_add_css_class(issueExplanation, "dim-label");
    gtk_box_append(GTK_BOX(issueContent), issueExplanation);
    frontend->issueList = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_box_append(GTK_BOX(issueContent), frontend->issueList);
    gtk_popover_set_child(GTK_POPOVER(frontend->issuePopover), issueContent);
    gtk_menu_button_set_popover(
        GTK_MENU_BUTTON(frontend->issues),
        frontend->issuePopover
    );
    gtk_box_append(GTK_BOX(statusRow), frontend->issues);
    gtk_box_append(GTK_BOX(outer), statusRow);
    gtk_box_append(GTK_BOX(outer), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL));

    frontend->results = makeResultsSurface(frontend);
    gtk_box_append(GTK_BOX(outer), frontend->results);
    frontend->failure = makeFailurePage(frontend);
    gtk_box_append(GTK_BOX(outer), frontend->failure);

    return outer;
}

void loadProductStyle()
{
    GdkDisplay *display = gdk_display_get_default();
    if (display == nullptr) return;

    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_resource(
        provider,
        "/io/github/funk8bit/Diskit/style.css"
    );
    gtk_style_context_add_provider_for_display(
        display,
        GTK_STYLE_PROVIDER(provider),
        GTK_STYLE_PROVIDER_PRIORITY_APPLICATION
    );
    g_object_unref(provider);

    GtkIconTheme *icons = gtk_icon_theme_get_for_display(display);
    gtk_icon_theme_add_resource_path(
        icons,
        "/io/github/funk8bit/Diskit/icons"
    );
}

gboolean acceptPending(gpointer userData)
{
    std::unique_ptr<PendingSnapshot> pending(
        static_cast<PendingSnapshot *>(userData)
    );
    if (!*pending->alive) return G_SOURCE_REMOVE;
    ProductFrontend *frontend = pending->frontend;
    if (pending->delivery != frontend->delivery) return G_SOURCE_REMOVE;
    const auto previousGroup = frontend->lifecycle.fileTypeGroup();
    const auto previousMode = frontend->lifecycle.listMode();
    const auto previousPage = frontend->lifecycle.fileTypePage();
    const auto previousProjection = frontend->lifecycle.visualizationVersion();
    std::string diagnostic;
    // One parse serves the lifecycle and the tree workspace.
    JsonParser parser;
    const bool applied = frontend->lifecycle.apply(&parser, pending->json, &diagnostic);
    if (applied && (previousGroup != frontend->lifecycle.fileTypeGroup()
        || previousMode != frontend->lifecycle.listMode() || previousPage != frontend->lifecycle.fileTypePage()
        || previousProjection != frontend->lifecycle.visualizationVersion())
        // A hovered tree row's card closes only on scroll or leave (D14).
        && hasChartDetails(frontend)) clearItemDetails(frontend);
    if (!applied) {
        g_warning("Rejected bridge snapshot: %s", diagnostic.c_str());
    }
    // A control-only snapshot (a cancellation's, revision 0) carries no
    // workspace or type summary; the workspace keeps its own, as the
    // lifecycle keeps the presentation.
    if (applied && !frontend->lifecycle.controlOnly()) {
        frontend->acceptingSnapshot = true;
        frontend->treeWorkspace.acceptSnapshot(json_parser_get_root(&parser));
        frontend->acceptingSnapshot = false;
    }
    updateLifecycle(frontend);
    // A held actions announcement that updateResults did not present.
    if (std::exchange(frontend->snapshotActionsChanged, false)) updateItemActions(frontend);
    // updateGathered presents the tree first; without its pane, it is presented here.
    if (frontend->gatherPane == nullptr) updateTreePresentation(frontend);
    updateGathered(frontend);
    if (applied && frontend->lifecycle.state() == "complete"
        && frontend->session != nullptr) {
        du_frontend_snapshot_presented(frontend->session);
    }
    return G_SOURCE_REMOVE;
}

void snapshotCallback(void *context, const std::uint8_t *bytes, std::size_t count)
{
    if (context == nullptr || bytes == nullptr) return;
    auto *delivery = static_cast<BridgeDelivery *>(context);
    auto *pending = new PendingSnapshot{
        delivery->frontend,
        delivery->frontend->alive,
        std::string(reinterpret_cast<const char *>(bytes), count),
        delivery->shared_from_this()
    };
    // Always queue: invoke can run inline inside a synchronous bridge callback.
    // UI updates may enable the workspace and must not reenter bridge locks.
    g_idle_add_full(G_PRIORITY_DEFAULT, acceptPending, pending, nullptr);
}

// Escape in a chart or the Results list, outside a menu, closes an open member
// page before any other Escape meaning (D6).
bool closeMemberPageOnEscape(ProductFrontend *frontend)
{
    auto *focus = gtk_root_get_focus(GTK_ROOT(frontend->window));
    if (!frontend->session || frontend->lifecycle.aggregatePage().pages == 0 || !focus
        || gtk_widget_get_ancestor(focus, GTK_TYPE_POPOVER)
        || (focus != frontend->chart && focus != frontend->columnView && !gtk_widget_is_ancestor(focus, frontend->columnView)))
        return false;
    du_frontend_aggregate_page(frontend->session, 0, -1);
    return true;
}

// Whether the Sunburst's callout, the chart's native tooltip (D14), shows: GTK
// parents a shown tooltip to the window, and the pointer is on the chart.
bool chartTooltipShown(ProductFrontend *frontend)
{
    if (!(gtk_widget_get_state_flags(frontend->chart) & GTK_STATE_FLAG_PRELIGHT)) return false;
    for (auto *child = gtk_widget_get_first_child(frontend->window); child; child = gtk_widget_get_next_sibling(child))
        if (g_str_equal(gtk_widget_get_css_name(child), "tooltip") && gtk_widget_get_mapped(child)) return true;
    return false;
}

// The window-wide keys act from any focused control (D9, D10), so they run in
// the capture phase, before the focused control and its ancestors take them:
// a GtkPaned's own F6 cycles focus among its children, and the chart's arrows
// move its current item. Escape alone waits for the bubble phase, after a
// menu, a member page or a details card has had it.
gboolean windowKey(
    GtkEventControllerKey *controller,
    guint key,
    guint,
    GdkModifierType modifiers,
    gpointer userData
)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    const bool alternate = (modifiers & GDK_ALT_MASK) != 0;
    const bool control = (modifiers & GDK_CONTROL_MASK) != 0;
    const bool capture = gtk_event_controller_get_propagation_phase(GTK_EVENT_CONTROLLER(controller)) == GTK_PHASE_CAPTURE;
    if (key == GDK_KEY_Escape && !capture && gtk_widget_is_sensitive(frontend->cancel)) {
        cancelRequested(nullptr, frontend);
        return TRUE;
    }
    // With no member page, details card or scan for it, Escape on the focused
    // chart, Results list or tree deselects.
    auto *focus = gtk_root_get_focus(GTK_ROOT(frontend->window));
    const auto within = [focus](GtkWidget *list) {
        return focus && (focus == list || gtk_widget_is_ancestor(focus, list)) && !gtk_widget_get_ancestor(focus, GTK_TYPE_POPOVER);
    };
    if (key == GDK_KEY_Escape && !capture && chartSelection(frontend)
        && (focus == frontend->chart || within(frontend->columnView) || within(GTK_WIDGET(frontend->treePane->view())))) {
        deselectChart(frontend);
        return TRUE;
    }
    if (!capture) return FALSE;
    if (alternate && key == GDK_KEY_Left && gtk_widget_is_sensitive(frontend->back)) {
        navigateBack(nullptr, frontend);
        return TRUE;
    }
    if (alternate && key == GDK_KEY_Right && gtk_widget_is_sensitive(frontend->forward)) {
        navigateForward(nullptr, frontend);
        return TRUE;
    }
    if (alternate && key == GDK_KEY_Up && gtk_widget_is_sensitive(frontend->parent)) {
        navigateParent(nullptr, frontend);
        return TRUE;
    }
    // The overview offers no chart choice (D26).
    if (control && (key == GDK_KEY_1 || key == GDK_KEY_2)
        && g_strcmp0(gtk_stack_get_visible_child_name(GTK_STACK(frontend->stack)), "overview") == 0) return TRUE;
    if (control && key == GDK_KEY_1) {
        gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(frontend->sunburst), TRUE);
        return TRUE;
    }
    if (control && key == GDK_KEY_2) {
        gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(frontend->treemap), TRUE);
        return TRUE;
    }
    if (control && (key == GDK_KEY_r || key == GDK_KEY_R)
        && gtk_widget_is_sensitive(frontend->rescan)) {
        rescanRequested(nullptr, frontend);
        return TRUE;
    }
    if (key == GDK_KEY_F6 && gtk_widget_get_visible(frontend->chart)) {
        gtk_widget_grab_focus(frontend->chart);
        return TRUE;
    }
    return FALSE;
}

// The mouse Back and Forward buttons, GDK buttons 8 and 9, run history Back
// and Forward anywhere in the window, each only when its toolbar button is
// enabled, and cancel a pending Gather click, as on Windows.
void historyButtonPressed(GtkGestureClick *gesture, int, double, double, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(userData);
    cancelGatherClick(frontend);
    if (gtk_gesture_single_get_button(GTK_GESTURE_SINGLE(gesture)) == 8) {
        if (gtk_widget_is_sensitive(frontend->back)) navigateBack(nullptr, frontend);
    } else if (gtk_widget_is_sensitive(frontend->forward)) {
        navigateForward(nullptr, frontend);
    }
    gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
}

GtkWidget *buildWindow(ProductFrontend *frontend)
{
    GtkWidget *window = gtk_application_window_new(frontend->application);
    frontend->window = window;
    gtk_widget_set_name(window, "diskit-product-window");
    gtk_window_set_title(GTK_WINDOW(window), T_("window.title"));
    gtk_window_set_icon_name(GTK_WINDOW(window), diskitApplicationId);
    // The window's minimum is its content's own (no breakpoint or size
    // request overrides it) and it opens at its content's natural size, which
    // GTK caps at the screen's work area.
    installWindowActions(frontend);
    GtkDropTarget *drop = gtk_drop_target_new(GDK_TYPE_FILE_LIST, GDK_ACTION_COPY);
    g_signal_connect(drop, "drop", G_CALLBACK(folderDropped), frontend);
    gtk_widget_add_controller(window, GTK_EVENT_CONTROLLER(drop));
    for (const auto phase : {GTK_PHASE_CAPTURE, GTK_PHASE_BUBBLE}) {
        GtkEventController *windowKeys = gtk_event_controller_key_new();
        gtk_event_controller_set_propagation_phase(windowKeys, phase);
        g_signal_connect(windowKeys, "key-pressed", G_CALLBACK(windowKey), frontend);
        gtk_widget_add_controller(window, windowKeys);
    }
    // In capture, before any widget's own press handling.
    for (const guint button : {8U, 9U}) {
        GtkGesture *history = gtk_gesture_click_new();
        gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(history), button);
        gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(history), GTK_PHASE_CAPTURE);
        g_signal_connect(history, "pressed", G_CALLBACK(historyButtonPressed), frontend);
        gtk_widget_add_controller(window, GTK_EVENT_CONTROLLER(history));
    }
    // GTK 4.24 moves the focus out of a removed widget only at the next
    // frame's after-paint. The window's focus returning before then rebuilds
    // the focus chain through the removed widgets, and a removed Results row
    // crashes there: gtk_column_view_row_widget_set_focus_child reads the
    // column view it no longer has. In capture, before the window
    // handles the focus change, a focus left outside the window is released.
    GtkEventController *focusGuard = gtk_event_controller_legacy_new();
    gtk_event_controller_set_propagation_phase(focusGuard, GTK_PHASE_CAPTURE);
    g_signal_connect(focusGuard, "event", G_CALLBACK(+[](GtkEventControllerLegacy *guard, GdkEvent *event, gpointer) -> gboolean {
        if (gdk_event_get_event_type(event) != GDK_FOCUS_CHANGE) return FALSE;
        auto *root = GTK_ROOT(gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(guard)));
        auto *focus = gtk_root_get_focus(root);
        if (focus && gtk_widget_get_root(focus) != root) gtk_root_set_focus(root, nullptr);
        return FALSE;
    }), nullptr);
    gtk_widget_add_controller(window, focusGuard);

    GtkWidget *header = gtk_header_bar_new();
    GtkWidget *title = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_valign(title, GTK_ALIGN_CENTER);
    for (const auto &[text, style] : {std::pair{T_("window.title"), "title"}, std::pair{T_("status.ready"), "subtitle"}}) {
        GtkWidget *label = gtk_label_new(text);
        gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(label, style);
        gtk_box_append(GTK_BOX(title), label);
    }
    gtk_header_bar_set_title_widget(GTK_HEADER_BAR(header), title);

    frontend->rescan = gtk_button_new_with_label(T_("rescan.label"));
    gtk_widget_set_tooltip_text(
        frontend->rescan,
        T_("rescan.tooltip")
    );
    g_signal_connect(frontend->rescan, "clicked", G_CALLBACK(rescanRequested), frontend);
    gtk_widget_set_sensitive(frontend->rescan, FALSE);
    gtk_widget_set_visible(frontend->rescan, FALSE);
    gtk_header_bar_pack_start(GTK_HEADER_BAR(header), frontend->rescan);

    frontend->cancel = gtk_button_new_with_label(T_("cancel.label"));
    gtk_widget_set_tooltip_text(
        frontend->cancel,
        T_("cancel.tooltip")
    );
    g_signal_connect(frontend->cancel, "clicked", G_CALLBACK(cancelRequested), frontend);
    gtk_widget_set_sensitive(frontend->cancel, FALSE);
    gtk_widget_set_visible(frontend->cancel, FALSE);
    gtk_header_bar_pack_end(GTK_HEADER_BAR(header), frontend->cancel);
    gtk_window_set_titlebar(GTK_WINDOW(window), header);

    frontend->stack = gtk_stack_new();
    gtk_widget_set_hexpand(frontend->stack, TRUE);
    gtk_widget_set_vexpand(frontend->stack, TRUE);
    gtk_stack_set_transition_type(
        GTK_STACK(frontend->stack),
        GTK_STACK_TRANSITION_TYPE_CROSSFADE
    );
    gtk_stack_add_named(GTK_STACK(frontend->stack), makeOverviewPage(frontend), "overview");
    gtk_stack_add_named(GTK_STACK(frontend->stack), makeEmptyResultPage(frontend), "empty");
    gtk_stack_add_named(
        GTK_STACK(frontend->stack),
        makeLifecyclePage(frontend),
        "lifecycle"
    );
    gtk_header_bar_pack_end(GTK_HEADER_BAR(header), frontend->modeSwitcher);
    frontend->itemDetails = std::make_unique<DiskitItemDetails>(frontend->stack);
    frontend->itemDetails->geometryChanged = [frontend] { clearItemDetails(frontend); };
    gtk_window_set_child(GTK_WINDOW(window), frontend->itemDetails->widget());
    auto *detailKeys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(detailKeys, GTK_PHASE_CAPTURE);
    g_signal_connect(detailKeys, "key-pressed", G_CALLBACK(+[](GtkEventControllerKey *, guint key, guint, GdkModifierType mods, gpointer data) -> gboolean {
        auto *f = static_cast<ProductFrontend *>(data);
        if (key == GDK_KEY_Escape && closeMemberPageOnEscape(f)) return TRUE;
        if (key == GDK_KEY_Escape && f->itemDetails && gtk_widget_get_visible(f->itemDetails->card())) {
            // Closed where the pointer last hovered, which for a keyboard-opened
            // card is not the card's own place.
            if (f->pointerAnchor) { f->dismissedAnchor = f->pointerAnchor; f->dismissedX = f->pointerX; f->dismissedY = f->pointerY; }
            else { f->dismissedAnchor = f->detailAnchor; f->dismissedX = f->detailX; f->dismissedY = f->detailY; }
            clearItemDetails(f);
            return TRUE;
        }
        // GTK hides a shown tooltip on any key press; Escape on the focused
        // chart stops there, keeping the selection (F3.7).
        if (key == GDK_KEY_Escape && gtk_root_get_focus(GTK_ROOT(f->window)) == f->chart && chartTooltipShown(f)) return TRUE;
        if ((mods & GDK_ALT_MASK) && f->itemDetails) return f->itemDetails->key(key);
        return FALSE;
    }), frontend);
    gtk_widget_add_controller(window, detailKeys);
    auto *detailMotion = gtk_event_controller_motion_new();
    gtk_event_controller_set_propagation_phase(detailMotion, GTK_PHASE_CAPTURE);
    g_signal_connect(detailMotion, "motion", G_CALLBACK(+[](GtkEventControllerMotion *, double x, double y, gpointer data) {
        auto *f = static_cast<ProductFrontend *>(data);
        // GTK's repeated motion at a resting pointer is no movement:
        // a card the keyboard opened stays until the pointer moves.
        const auto place = std::make_pair(x, y);
        const bool unmoved = f->overlayPointer == place;
        f->overlayPointer = place;
        if (unmoved) return;
        auto *picked = gtk_widget_pick(f->itemDetails->widget(), x, y, GTK_PICK_DEFAULT);
        for (auto *target : {f->chart, GTK_WIDGET(f->treePane->view()), f->itemDetails->card()})
            if (picked && (picked == target || gtk_widget_is_ancestor(picked, target))) return;
        clearItemDetails(f);
    }), frontend);
    g_signal_connect(detailMotion, "leave", G_CALLBACK(+[](GtkEventControllerMotion *, gpointer data) {
        static_cast<ProductFrontend *>(data)->overlayPointer.reset();
        clearItemDetails(static_cast<ProductFrontend *>(data));
    }), frontend);
    gtk_widget_add_controller(frontend->itemDetails->widget(), detailMotion);

    return window;
}

} // namespace

void diskit_product_activate(GtkApplication *application, gpointer userData)
{
    auto *frontend = static_cast<ProductFrontend *>(g_object_get_data(
        G_OBJECT(application),
        "diskit-product-frontend"
    ));
    if (frontend == nullptr) {
        const auto *options = static_cast<const DiskitProductOptions *>(userData);
        frontend = new ProductFrontend;
        frontend->application = application;
        frontend->options = *options;
        frontend->memoryMonitor = g_memory_monitor_dup_default();
        if (frontend->memoryMonitor != nullptr) {
            g_signal_connect(frontend->memoryMonitor, "low-memory-warning",
                G_CALLBACK(+[](GMemoryMonitor *, GMemoryMonitorWarningLevel level, gpointer data) {
                    auto *owner = static_cast<ProductFrontend *>(data);
                    if (owner->session != nullptr) {
                        du_frontend_memory_pressure(owner->session,
                            level >= G_MEMORY_MONITOR_WARNING_LEVEL_CRITICAL);
                    }
                }), frontend);
        }
        frontend->lifecycle.beginSession();
        frontend->lifecycle.setCancelHandler([frontend] {
            if (frontend->session != nullptr) du_frontend_cancel(frontend->session);
        });
        loadProductStyle();
        buildWindow(frontend);
        if (frontend->options.initialTreemap) {
            gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(frontend->treemap), TRUE);
        }
        g_object_set_data(
            G_OBJECT(application),
            "diskit-product-frontend",
            frontend
        );

        if (ensureScannerSession(frontend) && !frontend->options.scanPath.empty()) {
            GFile *initialRoot = g_file_new_for_path(frontend->options.scanPath.c_str());
            startAuthorizedRoot(frontend, initialRoot);
            g_object_unref(initialRoot);
        }
    }

    updateGathered(frontend);
    g_signal_connect(frontend->window, "close-request", G_CALLBACK(windowCloseRequested), frontend);
    g_signal_connect(application, "window-removed", G_CALLBACK(windowRemoved), frontend);
    GtkEventController *gatherKeys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(gatherKeys, GTK_PHASE_CAPTURE);
    g_signal_connect(gatherKeys, "key-pressed", G_CALLBACK(+[](GtkEventControllerKey *, guint key, guint, GdkModifierType modifiers, gpointer data) -> gboolean {
        auto *frontend = static_cast<ProductFrontend *>(data);
        if ((key == GDK_KEY_g || key == GDK_KEY_G) && (modifiers & GDK_CONTROL_MASK) && (modifiers & GDK_SHIFT_MASK)) {
            if (!gtk_widget_get_sensitive(frontend->gatherMode)) return TRUE; // As the toggle (D19).
            gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(frontend->gatherMode), !gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(frontend->gatherMode)));
            return TRUE;
        }
        return FALSE;
    }), frontend);
    gtk_widget_add_controller(frontend->window, gatherKeys);
    gtk_window_present(GTK_WINDOW(frontend->window));
    gtk_widget_grab_focus(frontend->overviewChooser); // D22
}

void diskit_product_shutdown(GtkApplication *application, gpointer)
{
    auto *frontend = static_cast<ProductFrontend *>(g_object_get_data(
        G_OBJECT(application),
        "diskit-product-frontend"
    ));
    if (frontend == nullptr) return;
    // Quitting can leave the window open.
    endWindowLifetime(frontend);
    g_signal_handlers_disconnect_by_data(application, frontend);
    if (frontend->overviewQueries != nullptr) g_cancellable_cancel(frontend->overviewQueries);
    g_clear_object(&frontend->overviewQueries);
    g_clear_object(&frontend->folderChoosers);
    frontend->chartModel.enableResizePreview({});
    if (frontend->memoryMonitor != nullptr) {
        g_signal_handlers_disconnect_by_data(frontend->memoryMonitor, frontend);
        g_clear_object(&frontend->memoryMonitor);
    }
    if (frontend->session != nullptr) {
        du_frontend_destroy(frontend->session);
        frontend->session = nullptr;
    }
    frontend->itemDetails.reset();
    frontend->treeWorkspace.attach(nullptr);
    // Each pane finalizes its subtree, the window's or not, while it exists.
    frontend->treemapPane.reset();
    frontend->treePane.reset();
    g_clear_object(&frontend->authorizedRoot);
    g_object_set_data(G_OBJECT(application), "diskit-product-frontend", nullptr);
    delete frontend;
}
