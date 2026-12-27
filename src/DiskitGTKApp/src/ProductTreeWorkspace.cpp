#include "ProductTreeWorkspace.h"
#include "ProductStrings.h"
#include "DiskitProduct.h"
#include "DiskitFrontendBridge.h"
#include "ProductJson.h"
#include <charconv>
#include <utility>

namespace {
JsonNode *member(JsonObject *o, const char *key) {
    return o && json_object_has_member(o, key) ? json_object_get_member(o, key) : nullptr;
}
JsonObject *object(JsonNode *n) { return n && JSON_NODE_HOLDS_OBJECT(n) ? json_node_get_object(n) : nullptr; }
std::string text(JsonObject *o, const char *key) {
    auto *n = member(o, key);
    return n && json_node_get_value_type(n) == G_TYPE_STRING ? json_node_get_string(n) : "";
}
bool boolean(JsonObject *o, const char *key) {
    auto *n = member(o, key);
    return n && json_node_get_value_type(n) == G_TYPE_BOOLEAN && json_node_get_boolean(n);
}
std::optional<std::uint64_t> exact(JsonObject *o, const char *key) {
    const auto s = text(o, key);
    std::uint64_t value = 0;
    const auto result = std::from_chars(s.data(), s.data() + s.size(), value);
    if (s.empty() || result.ec != std::errc() || result.ptr != s.data() + s.size()) return {};
    return value;
}
std::optional<std::uint32_t> identity(JsonObject *o, const char *key) {
    auto *n = member(o, key);
    if (!n || json_node_get_value_type(n) != G_TYPE_INT64) return {};
    auto value = json_node_get_int(n);
    if (value < 0 || value > UINT32_MAX) return {};
    return static_cast<std::uint32_t>(value);
}
std::optional<DiskitTreeState> state(JsonObject *o) {
    auto root = identity(o, "root");
    auto revision = exact(o, "revision"), generation = exact(o, "generation"), version = exact(o, "version");
    if (!root || !revision || !generation || !version || text(o, "scan").empty()) return {};
    DiskitTreeState value;
    value.root = *root; value.revision = *revision; value.generation = *generation; value.version = *version;
    value.scan = text(o, "scan"); value.sort = text(o, "sort"); value.selected = identity(o, "selected");
    value.ascending = boolean(o, "ascending"); value.revealSelection = boolean(o, "revealSelection");
    auto *n = member(o, "expanded");
    if (!n || !JSON_NODE_HOLDS_ARRAY(n)) return {};
    auto *array = json_node_get_array(n);
    for (guint i = 0; i < json_array_get_length(array); ++i) {
        auto *entry = json_array_get_element(array, i);
        if (json_node_get_value_type(entry) != G_TYPE_INT64) return {};
        auto id = json_node_get_int(entry);
        if (id < 0 || id > UINT32_MAX) return {};
        value.expanded.insert(static_cast<std::uint32_t>(id));
    }
    return value;
}
std::optional<DiskitTreeItem> item(JsonObject *o) {
    auto id = identity(o, "id");
    if (!id) return {};
    DiskitTreeItem result;
    result.id = *id; result.parent = identity(o, "parent");
    result.name = text(o, "name"); result.kind = text(o, "kind");
    result.completeness = text(o, "completeness"); result.bytes = exact(o, "aggregateBytes");
    result.hasChildren = boolean(o, "hasChildren");
    if (auto *n = member(o, "fractionOfParent"); n && JSON_NODE_HOLDS_VALUE(n)) result.fraction = json_node_get_double(n);
    return result;
}
std::unique_ptr<JsonParser> parse(const std::string &json) {
    auto parser = std::make_unique<JsonParser>();
    if (!json_parser_load_from_data(parser.get(), json.data(), json.size())) return nullptr;
    return parser;
}
}

bool DiskitTreeState::sameContext(const DiskitTreeState &other) const {
    return scan == other.scan && root == other.root && revision == other.revision && generation == other.generation;
}
struct DiskitTreeWorkspace::Delivery : std::enable_shared_from_this<Delivery> {
    explicit Delivery(DiskitTreeWorkspace *value) : owner(value) {}
    DiskitTreeWorkspace *owner;
    GMainContext *context = g_main_context_ref_thread_default();
    ~Delivery() { g_main_context_unref(context); }
};
DiskitTreeWorkspace::DiskitTreeWorkspace() : delivery_(std::make_shared<Delivery>(this)) {}
DiskitTreeWorkspace::~DiskitTreeWorkspace() { delivery_->owner = nullptr; }
std::shared_ptr<void> DiskitTreeWorkspace::attach(void *session) {
    if (session_ == session) return nullptr;
    delivery_->owner = nullptr;
    auto previous = std::exchange(delivery_, std::make_shared<Delivery>(this));
    session_ = session;
    state_.reset(); types_.reset(); pending_.clear(); version_ = generationFloor_ = 0;
    typesVersion_ = typesGenerationFloor_ = 0;
    ancestry_.clear();
    clearDetails();
    clearActions();
    if (presentationChanged) presentationChanged();
    if (invalidated) invalidated();
    if (changed) changed();
    if (session_ && enabled_) du_frontend_tree_workspace(session_, true);
    return previous;
}
void DiskitTreeWorkspace::setEnabled(bool enabled) {
    if (enabled_ == enabled) return;
    enabled_ = enabled;
    if (types_) typesGenerationFloor_ = types_->generation + 1;
    types_.reset();
    if (state_) generationFloor_ = state_->generation + 1;
    state_.reset(); pending_.clear();
    ancestry_.clear();
    clearDetails();
    clearActions();
    if (presentationChanged) presentationChanged();
    if (invalidated) invalidated();
    if (changed) changed();
    if (session_) du_frontend_tree_workspace(session_, enabled);
}
void DiskitTreeWorkspace::cancelReveal() {
    std::erase_if(pending_, [](const auto &entry) { return entry.second.reveal; });
}
void DiskitTreeWorkspace::track(std::uint64_t request, std::uint32_t parent, bool reveal) {
    if (!state_) return;
    std::erase_if(pending_, [=](const auto &entry) { return reveal ? entry.second.reveal : !entry.second.reveal && entry.second.parent == parent; });
    pending_.insert_or_assign(request, Pending{parent, reveal, *state_});
}
bool DiskitTreeWorkspace::applyState(const DiskitTreeState &value, bool *clearedActions) {
    if (!enabled_ || value.version < version_ || value.generation < generationFloor_) return false;
    bool reset = !state_ || !state_->sameContext(value);
    if (reset || state_->selected != value.selected) {
        ancestry_.clear(); clearActions(!clearedActions);
        if (clearedActions) *clearedActions = true;
    }
    if (reset) { pending_.clear(); clearDetails(); }
    else {
        if (state_->selected != value.selected) cancelReveal();
        for (auto id : state_->expanded) if (!value.expanded.contains(id)) {
            std::erase_if(pending_, [id](const auto &entry) { return entry.second.reveal || entry.second.parent == id; });
        }
    }
    bool different = !state_ || *state_ != value;
    version_ = value.version; state_ = value;
    if (reset && invalidated) invalidated();
    if (different && changed) changed();
    if (different && presentationChanged) presentationChanged();
    return true;
}
void DiskitTreeWorkspace::acceptSnapshot(JsonNode *snapshot) {
    auto *root = object(snapshot);
    const auto value = ::state(object(member(root, "treeWorkspace")));
    if (!value) { types_.reset(); return; }
    auto metric = text(root, "metric");
    if (!metric.empty()) metric_ = metric;
    // A changed selection's old actions clear unannounced here; refreshActions
    // announces them once, with the new state.
    bool cleared = false;
    if (!applyState(*value, &cleared)) return;
    auto *gathered = object(member(root, "gathered"));
    std::string membership = boolean(gathered, "running") ? "running:" : "idle:";
    auto *members = member(gathered, "items");
    if (members && JSON_NODE_HOLDS_ARRAY(members)) {
        auto *array = json_node_get_array(members);
        for (guint i = 0; i < json_array_get_length(array); ++i)
            if (auto id = identity(object(json_array_get_element(array, i)), "id")) membership += std::to_string(*id) + ",";
    }
    refreshActions(membership, cleared);
    auto *summary = object(member(root, "treemapTypes"));
    auto revision = exact(summary, "revision"), generation = exact(summary, "generation"), version = exact(summary, "version");
    if (!summary || text(summary, "scan") != state_->scan || identity(summary, "root") != state_->root
        || revision != state_->revision) { types_.reset(); return; }
    if (!generation || !version || *generation < typesGenerationFloor_ || *version < typesVersion_) {
        if (types_ && (types_->scan != state_->scan || types_->root != state_->root || types_->revision != state_->revision)) types_.reset();
        return;
    }
    DiskitTypeSummary result;
    result.scan = state_->scan; result.root = state_->root; result.revision = *revision;
    result.generation = *generation; result.version = *version; result.phase = text(summary, "phase");
    result.fileBytes = exact(summary, "fileBytes").value_or(0);
    result.hierarchyBytes = exact(summary, "hierarchyBytes").value_or(0);
    if (auto *type = member(summary, "emphasizedType"); type && json_node_get_value_type(type) == G_TYPE_STRING)
        result.emphasizedType = text(summary, "emphasizedType");
    auto *regions = member(summary, "regions");
    if (result.phase == "ready" && result.emphasizedType && regions && JSON_NODE_HOLDS_ARRAY(regions)) {
        auto *array = json_node_get_array(regions);
        for (guint i = 0; i < json_array_get_length(array); ++i) {
            auto *region = object(json_array_get_element(array, i));
            auto id = identity(region, "id");
            if (!id) continue;
            result.regions[*id] = text(region, "match");
            auto matching = exact(region, "matchingBytes"), total = exact(region, "fileBytes");
            if (matching && total) result.regionTotals[*id] = {*matching, *total};
        }
    }
    auto *rows = member(summary, "rows");
    if (result.phase == "ready" && rows && JSON_NODE_HOLDS_ARRAY(rows)) {
        auto *array = json_node_get_array(rows);
        for (guint i = 0; i < json_array_get_length(array); ++i) {
            auto *row = object(json_array_get_element(array, i));
            auto bytes = exact(row, "bytes"), count = exact(row, "count");
            auto *fraction = member(row, "fraction");
            if (!bytes || !count) { types_.reset(); return; }
            result.rows.push_back({text(row, "type"), *bytes, *count, fraction && JSON_NODE_HOLDS_VALUE(fraction) ? std::optional<double>(json_node_get_double(fraction)) : std::nullopt});
        }
    }
    typesVersion_ = result.version; types_ = std::move(result);
}
void DiskitTreeWorkspace::acceptReply(const std::string &json) {
    auto parser = parse(json);
    if (!parser) return;
    auto *root = object(json_parser_get_root(parser.get()));
    auto request = exact(root, "request");
    if (!enabled_ || !request || !state_) return;
    if (identity(root, "node") && !member(root, "flags")) {
        auto context = ::state(object(member(root, "workspace")));
        auto node = identity(root, "node");
        auto row = item(object(member(root, "item")));
        if (*request != detailsRequest_ || !detailsContext_ || !context || node != detailsNode_
            || !context->sameContext(*state_) || !context->sameContext(*detailsContext_)) return;
        details_.reset(); detailsFailed_ = true;
        if (row && row->id == node && !text(root, "path").empty()) {
            auto *metadata = object(member(root, "item"));
            details_ = DiskitTreeDetails{*node, text(root, "path"), *row,
                exact(metadata, "reportedBytes"), exact(metadata, "contributedBytes")};
            detailsFailed_ = false;
        }
        if (detailsChanged) detailsChanged();
        return;
    }
    if (member(root, "flags")) {
        auto context = ::state(object(member(root, "workspace")));
        auto node = identity(root, "node"), flags = identity(root, "flags");
        if (*request != actionsRequest_ || !actionsContext_ || !context || !node || !flags
            || !context->sameContext(*state_) || !context->sameContext(*actionsContext_)
            || state_->selected != node || actionsContext_->selected != node) return;
        actions_ = DiskitTreeActions{*node, *flags, boolean(root, "openView"), item(object(member(root, "item")))};
        if (actionsChanged) actionsChanged();
        return;
    }
    auto it = pending_.find(*request);
    if (it == pending_.end()) return;
    auto pending = it->second; pending_.erase(it);
    auto value = ::state(object(member(root, "workspace")));
    bool isReveal = boolean(root, "reveal");
    if (!value || !pending.context.sameContext(*value) || !state_->sameContext(*value) || pending.reveal != isReveal) return;
    if (isReveal && (value->selected != pending.context.selected || state_->selected != pending.context.selected)) return;
    DiskitTreeReply reply;
    reply.request = *request; reply.workspace = *value; reply.reveal = isReveal;
    reply.parent = item(object(member(root, "parent"))); reply.hasNext = boolean(root, "hasNext");
    // People read the failure's message; the bridge's English `error` is diagnostic.
    if (auto *message = member(root, "errorMessage"); message && !JSON_NODE_HOLDS_NULL(message))
        reply.error = diskit_message(message, T_("tree.failed-title"));
    auto *rows = member(root, "rows");
    if (rows && JSON_NODE_HOLDS_ARRAY(rows)) {
        auto *array = json_node_get_array(rows);
        for (guint i = 0; i < json_array_get_length(array); ++i) {
            auto row = item(object(json_array_get_element(array, i)));
            if (!row) return;
            reply.rows.push_back(*row);
        }
    }
    // Current page data can follow newer selection/expansion state; never roll
    // that metadata back merely to deliver the still-current page.
    if (value->version >= version_ && !applyState(*value)) return;
    if (isReveal) {
        ancestry_.clear();
        if (reply.error.empty()) for (const auto &row : reply.rows) ancestry_.push_back(row.id);
        if (presentationChanged) presentationChanged();
        if (revealReady && value->selected) revealReady(*value->selected, reply);
    }
    else if (childrenReady) childrenReady(pending.parent, reply);
}
bool DiskitTreeWorkspace::command(int code, std::uint32_t node, bool ascending) {
    if (!session_ || !enabled_ || !state_ || !du_frontend_tree_command(session_, code, node, ascending, state_->generation)) return false;
    // Command 7 on the selected node keeps it, so its reveal,
    // actions and pending native Open or Reveal stay current.
    const bool changing = code == 3 || ((code == 2 || code == 7) && state_->selected != node);
    if (code == 0) std::erase_if(pending_, [node](const auto &entry) { return entry.second.reveal || entry.second.parent == node; });
    else if (changing) cancelReveal();
    else if (code >= 4 && code != 7) pending_.clear();
    if ((code == 2 || changing) && selectionChanging) selectionChanging();
    // The window presents a requested selection, its actions and details
    // with it, so the old node's actions clear unannounced before it.
    const bool requested = (code == 2 || code == 3) && selectionRequested;
    if (changing) clearActions(!requested);
    if (requested) selectionRequested(code == 2 ? std::optional(node) : std::nullopt);
    return true;
}
void DiskitTreeWorkspace::received(void *context, const std::uint8_t *bytes, std::size_t count) {
    auto *delivery = static_cast<Delivery *>(context);
    // The owner remains alive until bridge destruction synchronizes callbacks.
    struct Queued { std::shared_ptr<Delivery> delivery; std::string json; };
    auto *queued = new Queued{delivery->shared_from_this(), std::string(reinterpret_cast<const char *>(bytes), count)};
    // Unlike g_main_context_invoke, an idle source never executes synchronously
    // inside a bridge callback/lock, even when called from the GTK thread.
    auto *source = g_idle_source_new();
    g_source_set_callback(source, +[](gpointer data) -> gboolean {
        auto *q = static_cast<Queued *>(data);
        if (q->delivery->owner) q->delivery->owner->acceptReply(q->json);
        return G_SOURCE_REMOVE;
    }, queued, +[](gpointer data) { delete static_cast<Queued *>(data); });
    g_source_attach(source, delivery->context);
    g_source_unref(source);
}
bool DiskitTreeWorkspace::query(std::uint32_t parent, bool next, bool isReveal) {
    if (!session_ || !enabled_ || !state_) return false;
    const auto request = ++request_;
    bool accepted = isReveal
        ? du_frontend_tree_reveal_selection(session_, state_->generation, request, received, delivery_.get())
        : du_frontend_tree_query(session_, parent, next, false, state_->generation, request, received, delivery_.get());
    if (accepted) track(request, parent, isReveal);
    return accepted;
}
bool DiskitTreeWorkspace::children(std::uint32_t parent, bool next) { return query(parent, next, false); }
bool DiskitTreeWorkspace::reveal() { return query(0, false, true); }
void DiskitTreeWorkspace::openView(std::uint32_t node) {
    // Shared activation: a folder opens itself; a file opens its parent and stays selected.
    if (session_ && state_) { cancelReveal(); clearDetails(); clearActions(); du_frontend_select(session_, node, true); }
}

void DiskitTreeWorkspace::clearActions(bool announce) {
    actionsContext_.reset(); actions_.reset(); ++actionsRequest_;
    if (announce && actionsChanged) actionsChanged();
}
void DiskitTreeWorkspace::refreshActions(const std::string &membership, bool cleared) {
    if (!enabled_ || !state_ || !state_->selected) { if (actionsContext_ || cleared) clearActions(); return; }
    if (actionsContext_ && state_->sameContext(*actionsContext_)
        && state_->selected == actionsContext_->selected && membership == actionsMembership_) return;
    clearActions();
    actionsContext_ = state_; actionsMembership_ = membership;
    actionsRequest_ = ++request_;
    if (session_ && !du_frontend_tree_item_actions(session_, *state_->selected, state_->generation,
        actionsRequest_, received, delivery_.get())) actionsContext_.reset();
}

bool DiskitTreeWorkspace::emphasize(const std::optional<std::string> &type) {
    return session_ && enabled_ && types_
        && du_frontend_treemap_emphasis(session_, type ? type->c_str() : nullptr, types_->generation);
}

void DiskitTreeWorkspace::clearDetails() {
    details_.reset(); detailsContext_.reset(); detailsNode_.reset(); detailsRequest_ = 0; detailsFailed_ = false;
    if (detailsChanged) detailsChanged();
}
bool DiskitTreeWorkspace::requestDetails(std::optional<std::uint32_t> node, bool retry) {
    if (!enabled_ || !state_ || !node) { clearDetails(); return false; }
    if (detailsContext_ && detailsContext_->sameContext(*state_) && detailsNode_ == node
        && !(retry && detailsFailed_)) return true;
    clearDetails();
    detailsContext_ = state_; detailsNode_ = node; detailsRequest_ = ++request_;
    if (session_ && !du_frontend_tree_item_details(session_, *node, state_->generation,
        detailsRequest_, received, delivery_.get())) { clearDetails(); return false; }
    return true;
}
