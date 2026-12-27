#ifndef DISKIT_PRODUCT_H
#define DISKIT_PRODUCT_H
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Rescan: reads the folder in view again and puts what is there now in place of
   its contents in the shown results. Returns false, having done nothing, when no
   folder is open (the root is in view, or there are no results): start the scan
   again then, as any scan. True, but ignored, while a scan or a gathered
   operation runs (capabilities.canRescan is false).
   Focus, history, selection and the items gathered outside the folder stay;
   history entries and a selection that are gone, and items gathered inside the
   folder, leave. The snapshots keep the earlier results while state is
   "scanning", with progress for the folder alone; du_frontend_cancel cancels.
   Then state is the results' own again ("complete", or "stale" when something
   outside the folder changed). Cancelled or failed, results and state are as
   before; a failure sets errorMessage and guidanceMessage, also while state is
   "complete". */
bool du_frontend_rescan_folder(void *session, bool follow_links, bool cross_volumes);

/* Opt-in Treemap workspace on a du_frontend_create session. Disabling cancels
   tree requests, preserving same-scan expansion/selection. Existing navigation,
   back/forward/parent and explicit du_frontend_navigate commands remain shared.
   Snapshot treeWorkspace contains scan/root/revision/generation/version, selected,
   expanded, sort and ascending. UInt64 tokens/bytes are decimal JSON strings.
   Commands: 0 collapse, 1 expand, 2 select (repeat retains), 3 clear selection,
   4 name sort, 5 size sort, 6 percent-of-parent sort, 7 pointer click (repeat retains).
   Sort affects only the tree. Keyboard/context selection uses command 2.
   Supply generation from the latest treeWorkspace. False means rejected.
   Query returns at most 200 children (next=true uses the last continuation),
   or the selected ancestor chain (reveal=true; node/next ignored). Its borrowed
   JSON reply contains request, workspace, parent, rows, totalCount, hasNext,
   reveal, error. A new page replaces the previous page for that parent.
   Selection/reveal does not change the view root or type scope.
   Native adapters discard old pages on generation changes, compare request IDs
   before applying queued replies, and check selection before scrolling a reveal.
   Apply workspace state only when its version is >= the last applied version;
   snapshot/reply delivery may be queued in different orders on the UI thread.
   Superseded replies are dropped, including after disable, scan reset or destroy.
   Callback may run off-thread; context must live until destroy. As with snapshot
   callbacks, do not destroy/reenter callback-producing APIs within the callback. */
void du_frontend_tree_workspace(void *session, bool enabled);
bool du_frontend_tree_command(void *session, int32_t command, uint32_t node,
                              bool ascending, uint64_t generation);
bool du_frontend_tree_query(void *session, uint32_t node, bool next, bool reveal,
    uint64_t generation, uint64_t request,
    void (*callback)(void *context, const uint8_t *bytes, size_t count), void *context);
/* Automatic selection reveal uses the same reply schema/guards. A newer
   collapse suppresses it across sort, revision and chart suspension; a changed
   selection re-enables it. treeWorkspace.revealSelection exposes this state.
   Explicit du_frontend_tree_query(... reveal=true ...) remains available. */
bool du_frontend_tree_reveal_selection(void *session, uint64_t generation, uint64_t request,
    void (*callback)(void *context, const uint8_t *bytes, size_t count), void *context);

/* Opt-in workspace snapshots also carry treemapTypes: scan/root/revision,
   generation/version, phase, emphasizedType, fileBytes/hierarchyBytes/incomplete,
   rows(type/bytes/count/fraction), and, only while the phase is ready and a type
   is emphasized, regions(id/match/matchingBytes/fileBytes). Tokens and exact
   bytes/counts are decimal strings.
   Fractions use scoped regular-file contributed bytes, not hierarchy weight;
   omitted fraction means a zero denominator. Directory allocation/other entries
   can make hierarchyBytes differ. Counts include zero-contribution files.
   Supply the latest treemapTypes generation; NULL clears emphasis. Repeating a
   canonical row key retains it; unknown keys and obsolete generations reject.
   Apply only current scan/root/revision and nondecreasing type version. Clear
   native metadata on context/phase changes. Disabled workspace emits no types;
   enabling it must correspond to Treemap, never Sunburst. Geometry is immutable
   across emphasis; retain the layout handle. Match is inactive/unknown/none/
   partial/match; partial regions must disclose mixed coverage, never paint them
   as wholly matching. Style only leaf blocks; preserve independent outlines.
   Grouping, member pages and filesystem selection are independent commands.
   Native icons/text/tooltips are presentation; no file content access is needed. */
bool du_frontend_treemap_emphasis(void *session, const char *type, uint64_t generation);

/* Category IDs: 0 folder, 1 application, 2 image, 3 video, 4 audio,
   5 document, 6 archive, 7 code, 8 data, 9 link, 10 other, 11 smallerObjects.
   Regions include noninteractive tiny blocks (paint only) and containers
   (overlay after blocks). hidden_depth reflects the selected mode's projection. */
/* Additive, independent layout ABI. Inputs are borrowed for create only.
   Result owns geometry until destroy; copy capacity must cover count. */
typedef struct {
    uint32_t id, parent;
    int32_t depth, branch, kind, hidden_depth, aggregate_members;
    uint64_t bytes;
    const char *name;
} DUProductItem;
typedef struct {
    uint32_t id;
    uint32_t item_index;
    double x, y, width, height;
    double start, sweep, inner, outer;
    double red, green, blue, alpha;
    double type_red, type_green, type_blue, type_alpha;
    int32_t radial, container, interactive, hidden_depth, category;
} DUProductRegion;
/* mode 0 sunburst, 1 treemap. kind 0 file, 1 directory, 2 package,
   3 link, 4 other. Invalid input/viewport returns NULL. */
void *du_product_layout_create(const DUProductItem *items, size_t count,
                               int32_t mode, double width, double height);
size_t du_product_layout_count(const void *layout);
size_t du_product_layout_copy(const void *layout, DUProductRegion *output, size_t capacity);
uint32_t du_product_layout_hit(const void *layout, double x, double y);
/* Returns 1 and writes the shared center circle for a valid sunburst, even
   without descendants. Returns 0 for NULL, treemap, or a NULL output. */
typedef struct { double x, y, radius; } DUProductCircle;
int32_t du_product_layout_sunburst_center(const void *layout, DUProductCircle *output);
void du_product_layout_destroy(void *layout);

/* Opt-in Treemap workspace overlay. Legacy layout/region/hit behavior is unchanged.
   Native clients measure literal name + formatted size at their normal font size.
   Each measurement names exactly the item whose text will be painted. Labels that
   do not fit are omitted (maximum 512); native code must paint only copied labels,
   using precisely the measured text. Duplicate IDs/invalid dimensions are omitted.
   Recreate on viewport/projection/font/text changes; cache across selection/hover.
   Create borrows inputs and owns a geometry snapshot independent of layout lifetime.
   NULL for non-Treemap/invalid input; count <= 100000, NULL measurements only at 0. */
typedef struct { uint32_t id; double width, height; } DUProductLabelMeasurement;
typedef struct {
    uint32_t id;
    int32_t depth, container;
    double x, y, width, height;
} DUProductWorkspaceLabel;
void *du_product_treemap_workspace_create(const void *layout,
    const DUProductLabelMeasurement *measurements, size_t count);
size_t du_product_treemap_workspace_label_count(const void *workspace);
size_t du_product_treemap_workspace_labels(const void *workspace,
    DUProductWorkspaceLabel *output, size_t capacity);
/* Returns 1 for a hit and writes ID (including root ID zero), 0 for no hit.
   Label rectangles take precedence over borders and leaves. */
int32_t du_product_treemap_workspace_hit(const void *workspace,
    double x, double y, uint32_t *output_id);
/* representation: 0 unrepresented, 1 exact, 2 containing ancestor (must disclose).
   represented_id/bounds are valid only when representation != 0. Outline bounds
   enclose the container; draw its stroke inward after fills/labels, without
   changing block geometry. Selection is independent of labels and pane focus.
   ancestry: guarded current tree path including displayed root and selected ID,
   needed for omitted items; NULL only at count 0. Count <= 100000.
   Returns 1 for a valid query (including unrepresented), 0 for invalid arguments.
   Caller clears outlines for no selection, and discards handles on scope/revision
   change. No filesystem paths or fabricated metrics are supplied by this API. */
typedef struct {
    uint32_t selected_id, represented_id;
    int32_t representation;
    double x, y, width, height;
} DUProductSelectionOutline;
int32_t du_product_treemap_workspace_selection(const void *workspace,
    uint32_t selected_id, const uint32_t *ancestry, size_t count,
    DUProductSelectionOutline *output);
void du_product_treemap_workspace_destroy(void *workspace);
#ifdef __cplusplus
}
#endif
#endif
