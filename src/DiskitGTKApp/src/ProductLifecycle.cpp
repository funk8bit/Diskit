#include "ProductLifecycle.h"
#include "ProductStrings.h"

#include "ProductJson.h"

#include <algorithm>
#include <cstring>
#include <memory>
#include <utility>

namespace {

std::uint64_t unsignedMember(JsonObject *object, const char *name)
{
    if (object == nullptr || !json_object_has_member(object, name)) return 0;
    JsonNode *node = json_object_get_member(object, name);
    return node != nullptr && !JSON_NODE_HOLDS_NULL(node)
        ? static_cast<std::uint64_t>(json_node_get_int(node)) : 0;
}

bool booleanMember(JsonObject *object, const char *name)
{
    if (object == nullptr || !json_object_has_member(object, name)) return false;
    JsonNode *node = json_object_get_member(object, name);
    return node != nullptr && !JSON_NODE_HOLDS_NULL(node)
        && json_node_get_boolean(node);
}

// The member's text, or "" when it is absent or null. The parser owns it, so
// assigning it to a held string reuses that string's storage.
const char *memberText(JsonObject *object, const char *name)
{
    if (object == nullptr || !json_object_has_member(object, name)) return "";
    JsonNode *node = json_object_get_member(object, name);
    const char *text = node != nullptr && !JSON_NODE_HOLDS_NULL(node)
        ? json_node_get_string(node) : nullptr;
    return text != nullptr ? text : "";
}

std::string textMember(JsonObject *object, const char *name)
{
    return memberText(object, name);
}

// A bridge message member in the UI language: empty when absent, and the text
// of the `fallback` key when it is not a message. The bridge's parallel English
// fields are diagnostics and never shown.
std::string localizedMember(JsonObject *object, const char *metadata, const char *fallback = nullptr)
{
    JsonNode *node = object != nullptr && json_object_has_member(object, metadata)
        ? json_object_get_member(object, metadata) : nullptr;
    if (node == nullptr || JSON_NODE_HOLDS_NULL(node)) return {};
    return diskit_message(node, fallback != nullptr ? T_(fallback) : "");
}

// Sets target to the item's name in the UI language; a plain name reuses
// target's storage. `type`, when given, receives the canonical type that a
// file-type group's or type page's name translates, and is empty otherwise.
void assignItemName(std::string &target, JsonObject *object, std::string *type = nullptr)
{
    if (type != nullptr) type->clear();
    // Never translate a real filename merely because its spelling matches a
    // product message. Synthetic names carry explicit presentation metadata.
    if (auto name = localizedMember(object, "nameMessage", "item.kind.other"); !name.empty()) target = std::move(name);
    else if (std::strcmp(memberText(object, "kind"), "aggregate") == 0) target = T_("graph.smaller-items");
    else if (booleanMember(object, "aggregate")) {
        if (type != nullptr) *type = memberText(object, "name");
        target = diskit_file_type(memberText(object, "name"));
    }
    else target = memberText(object, "name");
}

bool requiredMembersPresent(JsonObject *object)
{
    static constexpr const char *required[] = {
        "schema", "state", "stateText", "rootName", "revision", "progress",
        "visualization", "list", "totalListCount", "capabilities"
    };
    for (const char *name : required) {
        if (!json_object_has_member(object, name)) return false;
    }
    return true;
}

} // namespace

void DiskitLifecycle::beginSession()
{
    gathered_ = {};
    state_ = "idle";
    bridgeStateText_.clear();
    error_.clear();
    rootName_.clear();
    revision_ = 0;
    previousRevision_ = 0;
    progress_ = {};
    successfulEmpty_ = false;
    failedWithoutResults_ = false;
    issueCounts_.clear();
    capabilities_ = {};
    visualizationCount_ = 0;
    listCount_ = 0;
    totalListCount_ = 0;
    stale_ = false;
    statusText_.clear();
    guidanceText_.clear();
    staleStatusText_.clear();
    staleCauseText_.clear();
    controlOnly_ = false;
    cancelRequested_ = false;
    if (!breadcrumbs_.empty()) ++breadcrumbsVersion_;
    breadcrumbs_.clear();
    if (!visualization_.empty()) ++visualizationVersion_;
    visualization_.clear();
    if (!list_.empty()) ++listVersion_;
    list_.clear();
    listIndex_.clear();
    selectedNode_.reset();
    validatedInspectionNode_.reset();
    validatedInspectionPath_.clear();
    capacity_ = {}; aggregatePage_ = {};
    fileTypeGraphActive_ = false; fileTypeGroup_.clear(); fileTypePage_ = 0; fileTypePages_ = 1;
    focusedNode_ = 0;
    ascending_ = false;
    listMode_ = "ranked";
    fileTypeState_ = "inactive";
    fileTypeError_.clear();
    fileTypeTotalBytes_ = 0;
    if (!fileTypes_.empty()) ++fileTypesVersion_;
    fileTypes_.clear();
}

bool DiskitLifecycle::apply(JsonParser *parser, const std::string &json, std::string *diagnostic)
{
    std::string error;
    const bool loaded = json_parser_load_from_data(parser, json.data(), json.size(), &error);
    if (!loaded || !JSON_NODE_HOLDS_OBJECT(json_parser_get_root(parser))) {
        if (diagnostic != nullptr) {
            *diagnostic = !loaded ? error : "snapshot root is not an object";
        }
        return false;
    }

    JsonObject *object = json_node_get_object(json_parser_get_root(parser));
    if (!requiredMembersPresent(object)
        || json_object_get_int_member(object, "schema") != 1) {
        if (diagnostic != nullptr) *diagnostic = "unsupported or incomplete bridge schema";
        return false;
    }

    const auto nextRevision = unsignedMember(object, "revision");
    const std::string nextState = textMember(object, "state");
    const bool controlOnly = nextRevision == 0 && previousRevision_ > 0
        && (nextState == "cancelling" || nextState == "scanning");
    if (nextRevision < previousRevision_ && !controlOnly) {
        if (diagnostic != nullptr) *diagnostic = "bridge revision regressed";
        return false;
    }

    controlOnly_ = controlOnly;
    if (!controlOnly) {
        previousRevision_ = nextRevision;
        revision_ = nextRevision;
    }
    state_ = nextState;
    // The session goes on after a cancelled rescan of a folder.
    if (isTerminal()) cancelRequested_ = false;
    successfulEmpty_ = booleanMember(object, "successfulEmpty");
    failedWithoutResults_ = booleanMember(object, "failedWithoutResults");
    statusText_ = localizedMember(object, "statusMessage");
    guidanceText_ = localizedMember(object, "guidanceMessage");
    staleStatusText_ = localizedMember(object, "staleStatusMessage");
    staleCauseText_ = localizedMember(object, "staleCauseMessage");
    bridgeStateText_ = textMember(object, "stateText");
    error_ = localizedMember(object, "errorMessage", "guidance.failed");
    rootName_ = textMember(object, "rootName");
    stale_ = booleanMember(object, "stale");
    if (!controlOnly) {
        focusedNode_ = static_cast<std::uint32_t>(unsignedMember(object, "focusedNode"));
        ascending_ = booleanMember(object, "ascending");
        JsonNode *selected = json_object_get_member(object, "selectedNode");
        selectedNode_ = selected != nullptr && !JSON_NODE_HOLDS_NULL(selected)
            ? std::optional<std::uint32_t>(static_cast<std::uint32_t>(json_node_get_int(selected)))
            : std::nullopt;
        validatedInspectionPath_ = textMember(object, "validatedInspectionPath");
        capacity_ = {}; aggregatePage_ = {};
        JsonNode *capacityNode = json_object_get_member(object, "capacity");
        if (capacityNode != nullptr && JSON_NODE_HOLDS_OBJECT(capacityNode)) {
            JsonObject *value = json_node_get_object(capacityNode);
            capacity_ = {unsignedMember(value, "capacityBytes"), unsignedMember(value, "accountedBytes"),
                unsignedMember(value, "unfinishedBytes"), unsignedMember(value, "unaccountedBytes"),
                unsignedMember(value, "freeBytes"), booleanMember(value, "isFinal"),
                booleanMember(value, "stale"), booleanMember(value, "allocationExceedsUsed")};
        }
        JsonNode *aggregateNode = json_object_get_member(object, "aggregatePage");
        if (aggregateNode != nullptr && JSON_NODE_HOLDS_OBJECT(aggregateNode)) {
            JsonObject *value = json_node_get_object(aggregateNode);
            aggregatePage_ = {static_cast<std::uint32_t>(unsignedMember(value, "id")),
                static_cast<int>(unsignedMember(value, "page")), static_cast<int>(unsignedMember(value, "pages")),
                textMember(value, "state")};
        }
        JsonNode *graphNode = json_object_get_member(object, "fileTypeGraph");
        fileTypeGraphActive_ = graphNode != nullptr && JSON_NODE_HOLDS_OBJECT(graphNode);
        fileTypeGroup_.clear(); fileTypePage_ = 0; fileTypePages_ = 1;
        if (fileTypeGraphActive_) {
            JsonObject *graph = json_node_get_object(graphNode);
            fileTypeGroup_ = textMember(graph, "selectedType");
            fileTypePage_ = static_cast<int>(unsignedMember(graph, "page"));
            fileTypePages_ = static_cast<int>(unsignedMember(graph, "pages"));
        }
        JsonNode *validated = json_object_get_member(object, "validatedInspectionNode");
        validatedInspectionNode_ = validated != nullptr && !JSON_NODE_HOLDS_NULL(validated)
            ? std::optional<std::uint32_t>(static_cast<std::uint32_t>(json_node_get_int(validated)))
            : std::nullopt;
    }

    JsonObject *progress = json_object_get_object_member(object, "progress");
    progress_ = {
        unsignedMember(progress, "nodes"),
        unsignedMember(progress, "completedContainers"),
        unsignedMember(progress, "pendingContainers"),
        unsignedMember(progress, "bytes"),
        unsignedMember(progress, "issues")
    };
    issueCounts_.clear();
    JsonArray *issueCounts = progress != nullptr
        && json_object_has_member(progress, "issueCounts")
        ? json_object_get_array_member(progress, "issueCounts") : nullptr;
    if (issueCounts != nullptr) {
        const guint count = json_array_get_length(issueCounts);
        issueCounts_.reserve(count);
        for (guint index = 0; index < count; ++index) {
            JsonObject *value = json_array_get_object_element(issueCounts, index);
            issueCounts_.push_back({
                textMember(value, "category"),
                unsignedMember(value, "count")
            });
        }
    }

    JsonObject *capabilities = json_object_get_object_member(object, "capabilities");
    capabilities_ = {
        booleanMember(capabilities, "canCancel"),
        booleanMember(capabilities, "canRescan"),
        booleanMember(capabilities, "canGoBack"),
        booleanMember(capabilities, "canGoForward"),
        booleanMember(capabilities, "canGoToParent")
    };
    if (cancelRequested_) capabilities_.canCancel = false;

    // The gathered vectors keep their buffers from snapshot to snapshot.
    auto items = std::move(gathered_.items);
    auto covered = std::move(gathered_.covered), operated = std::move(gathered_.operated), itemIDs = std::move(gathered_.itemIDs);
    items.clear(); covered.clear(); operated.clear(); itemIDs.clear();
    gathered_ = {};
    gathered_.items = std::move(items); gathered_.covered = std::move(covered); gathered_.operated = std::move(operated);
    gathered_.itemIDs = std::move(itemIDs);
    JsonObject *gathered = json_object_has_member(object, "gathered")
        ? json_object_get_object_member(object, "gathered") : nullptr;
    if (gathered != nullptr) {
        gathered_.mode = booleanMember(gathered, "mode");
        gathered_.running = booleanMember(gathered, "running");
        gathered_.canRun = booleanMember(gathered, "canRun")
            && (state_ == "complete" || state_ == "stale") && !gathered_.running;
        gathered_.completed = static_cast<unsigned>(unsignedMember(gathered, "completed"));
        gathered_.total = static_cast<unsigned>(unsignedMember(gathered, "total"));
        gathered_.error = localizedMember(gathered, "errorMessage", "notice.action-failed");
        JsonArray *members = json_object_get_array_member(gathered, "items");
        if (members != nullptr) gathered_.items.reserve(json_array_get_length(members));
        if (members != nullptr) gathered_.itemIDs.reserve(json_array_get_length(members));
        for (guint i = 0; members != nullptr && i < json_array_get_length(members); ++i) {
            JsonObject *item = json_array_get_object_element(members, i);
            gathered_.items.push_back({static_cast<std::uint32_t>(unsignedMember(item, "id")),
                textMember(item, "name"), textMember(item, "relativeParentPath"),
                unsignedMember(item, "bytes"), booleanMember(item, "directory"),
                textMember(item, "status"), localizedMember(item, "localizedMessage", "notice.action-failed")});
            gathered_.itemIDs.push_back(gathered_.items.back().id);
        }
        for (const char *key : {"covered", "operated"}) {
            JsonArray *ids = json_object_get_array_member(gathered, key);
            auto &output = std::string(key) == "covered" ? gathered_.covered : gathered_.operated;
            if (ids != nullptr) output.reserve(json_array_get_length(ids));
            for (guint i = 0; ids != nullptr && i < json_array_get_length(ids); ++i) {
                output.push_back(static_cast<std::uint32_t>(json_array_get_int_element(ids, i)));
            }
        }
        // A row's coverage and its gathered check are binary searches: the
        // coverage comes in node order (the bridge's contract), the items'
        // IDs in the collection's order, so only they are sorted.
        std::sort(gathered_.itemIDs.begin(), gathered_.itemIDs.end());
        if (json_object_has_member(gathered, "prompt")) {
            JsonObject *prompt = json_object_get_object_member(gathered, "prompt");
            if (prompt != nullptr) {
                gathered_.promptID = unsignedMember(prompt, "id");
                gathered_.promptKind = textMember(prompt, "kind");
                gathered_.promptName = textMember(prompt, "name");
                gathered_.promptDirectory = booleanMember(prompt, "directory");
                gathered_.replacementAllowed = booleanMember(prompt, "replacementAllowed");
            }
        }
    }
    if (gathered_.items.empty()) gathered_.canRun = false;

    if (controlOnly) return true;

    JsonArray *visualization = json_object_get_array_member(object, "visualization");
    JsonArray *list = json_object_get_array_member(object, "list");
    visualizationCount_ = visualization != nullptr
        ? json_array_get_length(visualization) : 0;
    listCount_ = list != nullptr ? json_array_get_length(list) : 0;
    totalListCount_ = static_cast<std::size_t>(unsignedMember(object, "totalListCount"));

    // The crumbs, the visualization's items, the list's rows and the file
    // type rows each have their fields reassigned in place, reusing their
    // strings' storage, so an unchanged snapshot builds none of their strings.
    JsonArray *breadcrumbs = json_object_get_array_member(object, "breadcrumbs");
    parsedBreadcrumbs_.resize(breadcrumbs != nullptr ? json_array_get_length(breadcrumbs) : 0);
    for (guint index = 0; index < parsedBreadcrumbs_.size(); ++index) {
        JsonObject *value = json_array_get_object_element(breadcrumbs, index);
        parsedBreadcrumbs_[index].id = static_cast<std::uint32_t>(unsignedMember(value, "id"));
        parsedBreadcrumbs_[index].name = memberText(value, "name");
    }
    if (parsedBreadcrumbs_ != breadcrumbs_) {
        breadcrumbs_.swap(parsedBreadcrumbs_);
        ++breadcrumbsVersion_;
    }

    // The visualization, as the list below, parses into a held buffer and
    // changes, with its version, only when the parsed one differs.
    parsedVisualization_.resize(visualizationCount_);
    for (guint index = 0; index < visualizationCount_; ++index) {
        JsonObject *value = json_array_get_object_element(visualization, index);
        auto &item = parsedVisualization_[index];
        item.id = static_cast<std::uint32_t>(unsignedMember(value, "id"));
        item.parent = static_cast<std::uint32_t>(unsignedMember(value, "parent"));
        assignItemName(item.name, value, &item.type);
        item.kind = memberText(value, "kind");
        item.bytes = unsignedMember(value, "bytes");
        item.depth = static_cast<int>(unsignedMember(value, "depth"));
        item.branch = static_cast<int>(unsignedMember(value, "branch"));
        item.incomplete = booleanMember(value, "incomplete");
        item.aggregate = booleanMember(value, "aggregate");
        item.aggregateMembers = static_cast<std::size_t>(unsignedMember(value, "aggregateMembers"));
        item.hiddenDepth = static_cast<int>(unsignedMember(value, "hiddenDepth"));
        item.relativeParentPath = memberText(value, "relativeParentPath");
    }
    if (parsedVisualization_ != visualization_) {
        visualization_.swap(parsedVisualization_);
        ++visualizationVersion_;
    }

    // Each row's fields are reassigned in a held row, reusing its strings'
    // storage, so a list that stays unchanged stops allocating row strings
    // after its first parse into the held buffer; the list and its index
    // change only when the parsed list differs.
    parsedList_.resize(listCount_);
    for (guint index = 0; index < listCount_; ++index) {
        JsonObject *value = json_array_get_object_element(list, index);
        auto &row = parsedList_[index];
        row.id = static_cast<std::uint32_t>(unsignedMember(value, "id"));
        row.parent = static_cast<std::uint32_t>(unsignedMember(value, "parent"));
        assignItemName(row.name, value);
        row.relativeParentPath = memberText(value, "relativeParentPath");
        row.kind = memberText(value, "kind");
        row.bytes = unsignedMember(value, "bytes");
        row.incomplete = booleanMember(value, "incomplete");
        row.aggregate = booleanMember(value, "aggregate");
        row.aggregateMembers = static_cast<std::size_t>(unsignedMember(value, "aggregateMembers"));
    }
    if (parsedList_ != list_) {
        list_.swap(parsedList_);
        ++listVersion_;
        listIndex_.clear();
        for (std::uint32_t place = 0; place < list_.size(); ++place) listIndex_.emplace_back(list_[place].id, place);
        std::sort(listIndex_.begin(), listIndex_.end());
    }
    listMode_ = textMember(object, "listMode");
    if (listMode_.empty()) listMode_ = "ranked";
    fileTypeState_ = textMember(object, "fileTypeState");
    if (fileTypeState_.empty()) fileTypeState_ = "inactive";
    fileTypeError_ = localizedMember(object, "fileTypeErrorMessage", "file-type.failed");
    fileTypeTotalBytes_ = unsignedMember(object, "fileTypeTotalBytes");
    JsonArray *fileTypes = json_object_has_member(object, "fileTypes")
        ? json_object_get_array_member(object, "fileTypes") : nullptr;
    parsedFileTypes_.resize(fileTypes != nullptr ? json_array_get_length(fileTypes) : 0);
    for (guint index = 0; index < parsedFileTypes_.size(); ++index) {
        JsonObject *value = json_array_get_object_element(fileTypes, index);
        auto &row = parsedFileTypes_[index];
        row.type = memberText(value, "type");
        row.percentage = json_object_has_member(value, "percentage")
            ? json_object_get_double_member(value, "percentage") : 0;
        row.bytes = unsignedMember(value, "bytes");
    }
    if (parsedFileTypes_ != fileTypes_) {
        fileTypes_.swap(parsedFileTypes_);
        ++fileTypesVersion_;
    }
    return true;
}

const DiskitListItem *DiskitLifecycle::listItem(std::uint32_t id) const
{
    // Sorted by ID, then place: the first entry for the ID is its first place.
    const auto found = std::lower_bound(listIndex_.begin(), listIndex_.end(), std::pair<std::uint32_t, std::uint32_t>{id, 0});
    return found == listIndex_.end() || found->first != id ? nullptr : &list_[found->second];
}

void DiskitLifecycle::setCancelHandler(CancelHandler handler)
{
    cancelHandler_ = std::move(handler);
}

bool DiskitLifecycle::requestCancel()
{
    if (cancelRequested_ || !capabilities_.canCancel || state_ != "scanning") {
        return false;
    }
    cancelRequested_ = true;
    capabilities_.canCancel = false;
    state_ = "cancelling";
    statusText_ = T_("status.cancelling");
    guidanceText_ = T_("guidance.cancelling");
    bridgeStateText_ = T_("bridge.cancelling");
    if (cancelHandler_) cancelHandler_();
    return true;
}

bool DiskitLifecycle::isSuccessfulEmpty() const
{
    return successfulEmpty_;
}

// Only a completed scan with issues is access-limited, as the shared status
// presentation decides; a cancelled one says it was cancelled.
bool DiskitLifecycle::isAccessLimited() const
{
    return progress_.issues > 0 && state_ == "complete";
}

bool DiskitLifecycle::isIncomplete() const
{
    // Only a finished, current result without issues or pending work is
    // complete; failed, scanning and cancelling results are not.
    return state_ != "complete" || stale_ || progress_.pendingContainers > 0
        || isAccessLimited();
}

bool DiskitLifecycle::isTerminal() const
{
    return state_ == "complete" || state_ == "cancelled"
        || state_ == "stale" || state_ == "failed";
}
