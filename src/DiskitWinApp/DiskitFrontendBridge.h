#ifndef DISKIT_FRONTEND_BRIDGE_H
#define DISKIT_FRONTEND_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*du_frontend_snapshot_callback)(void *context, const uint8_t *bytes, size_t count);

void *du_frontend_create(du_frontend_snapshot_callback callback, void *context);
/* Consume/stop previous and create a new scanner/callback lifetime in the same
 * application session. Shared reset retains preferences and clears scan state.
 * Null previous is a fresh session. The old handle must not be reused/destroyed.
 * Serialize with all handle use; never call from a callback. Keep the old
 * callback context alive until return. The new callback may run before return. */
void *du_frontend_create_replacing(void *previous, du_frontend_snapshot_callback callback, void *context);
void du_frontend_destroy(void *session);
void du_frontend_start(void *session, const char *path, bool follow_links, bool cross_volumes);
/* An MFT root is NUL-terminated UTF-16, passed unchanged, so a name with an
 * unpaired surrogate still names its own folder. */
void du_frontend_start_mft(void *session, const wchar_t *path);
void du_frontend_start_mft_with_options(
    void *session,
    const wchar_t *path,
    uint32_t maximum_read_size,
    bool reuse_read_buffer,
    bool avoid_common_attribute_copy,
    bool use_contiguous_display_name_decoding,
    bool collect_tree_store_attribution,
    bool use_single_probe_name_interning,
    bool collect_edge_attribution);
void du_frontend_cancel(void *session);
void du_frontend_snapshot_presented(void *session);
void du_frontend_select(void *session, uint32_t node, bool activate);
void du_frontend_clear_selection(void *session);
void du_frontend_navigate(void *session, uint32_t node);
void du_frontend_back(void *session);
void du_frontend_forward(void *session);
void du_frontend_parent(void *session);
void du_frontend_sort(void *session, bool ascending);
void du_frontend_file_type_mode(void *session, bool enabled);
/* Type page in File Type grouping; an empty type returns to all types. */
void du_frontend_file_type_group(void *session, const char *type, int32_t page);
/* Ranked members of a Smaller Objects aggregate: page 0 opens it, a negative
 * page closes it. The snapshot's aggregatePage reports the open group. */
void du_frontend_aggregate_page(void *session, uint32_t id, int32_t page);
/* Synchronous borrowed JSON callback with the shared volume capacity rule.
 * Negative native sizes mean unknown. Free is filesystem free, not
 * caller-available; no filesystem access. Its location is unknown on Windows. */
void du_frontend_volume_overview(int64_t total, int64_t free, int64_t available,
    const char *filesystem_type, du_frontend_snapshot_callback callback, void *context);
/* Evicts reproducible scanner caches; the current scan and presentation stay. */
void du_frontend_memory_pressure(void *session, bool critical);
/* Gathered Items. Targets are retained node IDs; the Windows adapter binds each
 * to the scanned object and acts through the handle that passed revalidation.
 * Run's action is "move", "trash" (the Recycle Bin, never a permanent-delete
 * fallback) or "delete"; Move takes a UTF-8 destination folder. Prompts arrive
 * in the snapshot's gathered.prompt and are answered with decide: "replace",
 * "skip", "keepBoth", "delete" or "cancel". */
void du_frontend_gather_mode(void *session, bool enabled);
void du_frontend_gather_toggle(void *session, uint32_t node);
/* Delayed native click completion; preserve any selection made after the click. */
void du_frontend_gather_toggle_preserving_selection(void *session, uint32_t node);
void du_frontend_gather_remove(void *session, uint32_t node);
void du_frontend_gather_clear(void *session);
void du_frontend_gather_run(void *session, const char *action, const char *destination);
void du_frontend_gather_cancel(void *session);
/* Synchronous shared run state for native shutdown before queued snapshots arrive.
 * False only once the coordinator is idle, including completed staging cleanup.
 * Null returns false; callers must serialize this with session destruction. */
bool du_frontend_gather_running(void *session);
void du_frontend_gather_decide(void *session, uint64_t prompt, const char *choice, bool apply_all);
/* Process-wide: the UI language's copy suffixes (UTF-8 operation.copy-suffix and
 * operation.copy-number text, `{number}` substituted), which Keep Both names follow. */
void du_frontend_copy_names(const char *suffix, const char *number);
/* Stateless shared item eligibility. Flags: 1 inspect, 2 gather. */
uint32_t du_frontend_item_actions(uint32_t node, const char *kind, bool synthetic, bool gathering);
/* Additive flags: 1 inspect, 2 gather, 4 directly gathered, 8 included by ancestor. */
uint32_t du_frontend_item_actions_with_coverage(uint32_t node, const char *kind, bool synthetic,
    bool gathering, bool directly_gathered, bool covered);
void du_frontend_validate_inspection(void *session, uint32_t node);
/* Request-scoped identity validation. Completion JSON contains request, node,
 * path or errorMessage. Borrowed callback bytes; destroy synchronizes callbacks.
 * No completion is delivered after teardown or for a replaced scan. */
void du_frontend_inspect(void *session, uint32_t node, uint64_t request,
                         du_frontend_snapshot_callback callback, void *context);
/* Descriptive retained path/metrics only; never authorizes filesystem actions.
   Borrowed JSON contains request/workspace tokens, node, path and exact item metrics. */
bool du_frontend_tree_item_details(void *session, uint32_t node, uint64_t generation,
    uint64_t request, du_frontend_snapshot_callback callback, void *context);
/* Selected retained tree item, guarded by workspace generation and scope. Borrowed JSON
   callback bytes contain exact request/workspace tokens, node, flags and openView.
   Flags: 1 inspect, 2 gather. This is presentation eligibility; operations still
   validate retained identities. */
bool du_frontend_tree_item_actions(void *session, uint32_t node, uint64_t generation,
    uint64_t request, du_frontend_snapshot_callback callback, void *context);
/* Stateless navigation eligibility for retained native presentation metadata. */
bool du_frontend_can_open_view(uint32_t node, uint32_t parent, bool has_parent,
                               const char *kind, uint32_t focus, bool synthetic);

#ifdef __cplusplus
}
#endif

#endif
