#ifndef DISKIT_FRONTEND_BRIDGE_H
#define DISKIT_FRONTEND_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*du_frontend_snapshot_callback)(
    void *context,
    const uint8_t *bytes,
    size_t count
);

void *du_frontend_create(du_frontend_snapshot_callback callback, void *context);
/* Consume/stop previous and create a new scanner/callback lifetime in the same
 * application session. Shared reset retains preferences and clears scan state.
 * Null previous is a fresh session. The old handle must not be reused/destroyed.
 * Serialize with all handle use; never call from a callback. Keep the old
 * callback context alive until return. The new callback may run before return. */
void *du_frontend_create_replacing(void *previous, du_frontend_snapshot_callback callback, void *context);
void du_frontend_destroy(void *session);
void du_frontend_start(void *session, const char *path, bool follow_links, bool cross_volumes);
void du_frontend_cancel(void *session);
void du_frontend_snapshot_presented(void *session);
void du_frontend_select(void *session, uint32_t node, bool activate);
void du_frontend_clear_selection(void *session);
void du_frontend_navigate(void *session, uint32_t node);
void du_frontend_back(void *session);
void du_frontend_forward(void *session);
void du_frontend_parent(void *session);
void du_frontend_sort(void *session, bool ascending);
void du_frontend_aggregate_page(void *session, uint32_t id, int32_t page);
void du_frontend_file_type_group(void *session, const char *type, int32_t page);
void du_frontend_file_type_mode(void *session, bool enabled);
void du_frontend_gather_mode(void *session, bool enabled);
void du_frontend_gather_toggle(void *session, uint32_t node);
// Delayed native click completion; preserve any selection made after the click.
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
void du_frontend_validate_inspection(void *session, uint32_t node);
/* Request-scoped identity validation. Completion JSON contains request, node,
 * path or errorMessage. Borrowed callback bytes; destroy synchronizes callbacks.
 * No completion is delivered after teardown or for a replaced scan. */
void du_frontend_inspect(void *session, uint32_t node, uint64_t request,
                         du_frontend_snapshot_callback callback, void *context);
/* Synchronous borrowed JSON callback. Negative native sizes mean unknown.
 * Free is filesystem free, not user-available; no filesystem access. */
void du_frontend_volume_overview(int64_t total, int64_t free, int64_t available,
    const char *filesystem_type, du_frontend_snapshot_callback callback, void *context);
bool du_frontend_mount_visible(const char *path, bool system_internal);

/* Native warning/critical signals evict reproducible caches asynchronously.
 * Retained scans and the visible presentation remain intact. */
void du_frontend_memory_pressure(void *session, bool critical);

/* Shared semantic availability; native authorization/identity checks remain required.
 * Unknown/null kinds fail closed. No session or filesystem access. */
enum { DU_ITEM_INSPECT = 1, DU_ITEM_GATHER = 2 };
uint32_t du_frontend_item_actions(uint32_t node, const char *kind, bool synthetic, bool gathering);
/* Additive flags: 1 inspect, 2 gather, 4 directly gathered, 8 included by ancestor. */
uint32_t du_frontend_item_actions_with_coverage(uint32_t node, const char *kind, bool synthetic,
    bool gathering, bool directly_gathered, bool covered);
/* Descriptive retained path/metrics only; never authorizes filesystem actions.
   Borrowed JSON contains request/workspace tokens, node, path and exact item metrics. */
bool du_frontend_tree_item_details(void *session, uint32_t node, uint64_t generation,
    uint64_t request, du_frontend_snapshot_callback callback, void *context);
/* Selected retained tree item, guarded by workspace generation and scope. Borrowed JSON
   callback bytes contain exact request/workspace tokens, node, flags and openView.
   This is presentation eligibility; operations still validate retained identities. */
bool du_frontend_tree_item_actions(void *session, uint32_t node, uint64_t generation,
    uint64_t request, du_frontend_snapshot_callback callback, void *context);
bool du_frontend_can_open_view(uint32_t node, uint32_t parent, bool has_parent,
                               const char *kind, uint32_t focus, bool synthetic);
/* Keep Both names created on disk: the UI language's operation.copy-suffix and
 * operation.copy-number text (UTF-8, copied). Null arguments are ignored. */
void du_frontend_copy_names(const char *suffix, const char *number);

#ifdef __cplusplus
}
#endif

#endif
