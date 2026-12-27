#pragma once
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <vector>

struct JsonNode;

struct DiskitTreeState {
    std::string scan, sort;
    std::uint64_t revision = 0, generation = 0, version = 0;
    std::uint32_t root = 0;
    std::optional<std::uint32_t> selected;
    std::set<std::uint32_t> expanded;
    bool ascending = false, revealSelection = false;
    bool sameContext(const DiskitTreeState &other) const;
    bool operator==(const DiskitTreeState &) const = default;
};
struct DiskitTreeItem {
    std::uint32_t id = 0;
    std::optional<std::uint32_t> parent;
    std::string name, kind, completeness;
    std::optional<std::uint64_t> bytes;
    std::optional<double> fraction;
    bool hasChildren = false;
    bool operator==(const DiskitTreeItem &) const = default;
};
struct DiskitTypeSummary {
    struct Row {
        std::string type;
        std::uint64_t bytes = 0, count = 0;
        std::optional<double> fraction;
        bool operator==(const Row &) const = default;
    };
    struct RegionTotals {
        std::uint64_t matching = 0, total = 0; // Emphasized type's file bytes, and all file bytes.
        bool operator==(const RegionTotals &) const = default;
    };
    std::string scan, phase;
    std::uint32_t root = 0;
    std::uint64_t revision = 0, generation = 0, version = 0, fileBytes = 0, hierarchyBytes = 0;
    std::vector<Row> rows;
    std::optional<std::string> emphasizedType;
    std::map<std::uint32_t, std::string> regions;
    std::map<std::uint32_t, RegionTotals> regionTotals;
    bool operator==(const DiskitTypeSummary &) const = default;
};
struct DiskitTreeReply {
    std::uint64_t request = 0;
    DiskitTreeState workspace;
    std::optional<DiskitTreeItem> parent;
    std::vector<DiskitTreeItem> rows;
    bool reveal = false, hasNext = false;
    std::string error;
};
struct DiskitTreeDetails {
    std::uint32_t node = 0;
    std::string path;
    DiskitTreeItem item;
    std::optional<std::uint64_t> reported, contributed;
};
struct DiskitTreeActions {
    std::uint32_t node = 0, flags = 0;
    bool openView = false;
    std::optional<DiskitTreeItem> item;
};

// GLib delivery adapter only. The common core owns expansion, sorting,
// selection, navigation and query acceptance; these guards cover the extra
// native event-queue hop. No child pages are accumulated here.
class DiskitTreeWorkspace final {
public:
    DiskitTreeWorkspace();
    ~DiskitTreeWorkspace();
    DiskitTreeWorkspace(const DiskitTreeWorkspace &) = delete;
    DiskitTreeWorkspace &operator=(const DiskitTreeWorkspace &) = delete;
    // Detach after destroying the bridge session (callbacks synchronized), or
    // hold the returned previous callback context until that session is destroyed.
    std::shared_ptr<void> attach(void *session);
    void setEnabled(bool enabled);
    bool enabled() const { return enabled_; }
    const std::optional<DiskitTreeState> &state() const { return state_; }
    const std::optional<DiskitTypeSummary> &types() const { return types_; }
    const std::vector<std::uint32_t> &selectionAncestry() const { return ancestry_; }
    std::function<void()> presentationChanged;
    const std::string &metric() const { return metric_; }
    // The parsed snapshot's root node.
    void acceptSnapshot(JsonNode *snapshot);
    void acceptReply(const std::string &json);
    const std::optional<DiskitTreeActions> &actions() const { return actions_; }
    // An actions request for the state's selection is on its way.
    bool actionsAwaited() const { return actionsContext_ && !actions_; }
    std::function<void()> actionsChanged;
    const std::optional<DiskitTreeDetails> &details() const { return details_; }
    // A failed reply stays cached for its node, so motion never re-queries it;
    // `retry` (a deliberate focus or hover entry) asks again.
    bool requestDetails(std::optional<std::uint32_t> node, bool retry = false);
    std::optional<std::uint32_t> failedDetails() const { return detailsFailed_ ? detailsNode_ : std::nullopt; }
    void clearDetails();
    std::function<void()> detailsChanged;
    bool command(int code, std::uint32_t node = 0, bool ascending = false);
    bool children(std::uint32_t parent, bool next);
    bool reveal();
    bool emphasize(const std::optional<std::string> &type);
    void openView(std::uint32_t node); // Open View Here
    // Registers a request for delivery; only one the common core accepted.
    void track(std::uint64_t request, std::uint32_t parent, bool reveal);
    std::function<void()> changed, invalidated;
    std::function<void()> selectionChanging;
    // Presents a requested selection (commands 2 and 3) with its actions and
    // details; a changed selection's old actions are cleared, unannounced, first.
    std::function<void(std::optional<std::uint32_t>)> selectionRequested;
    std::function<void(std::uint32_t, const DiskitTreeReply &)> childrenReady, revealReady;
private:
    struct Delivery;
    struct Pending { std::uint32_t parent; bool reveal; DiskitTreeState context; };
    // With clearedActions, a changed selection's old actions clear unannounced
    // and it is set, for the caller to announce.
    bool applyState(const DiskitTreeState &state, bool *clearedActions = nullptr);
    bool query(std::uint32_t parent, bool next, bool reveal);
    void cancelReveal();
    void clearActions(bool announce = true);
    // `cleared`: the actions were cleared unannounced, so they are announced here.
    void refreshActions(const std::string &membership, bool cleared);
    static void received(void *, const std::uint8_t *, std::size_t);
    void *session_ = nullptr;
    std::shared_ptr<Delivery> delivery_;
    bool enabled_ = false;
    std::optional<DiskitTreeState> state_;
    std::uint64_t version_ = 0, generationFloor_ = 0, request_ = 0;
    std::map<std::uint64_t, Pending> pending_;
    std::optional<DiskitTypeSummary> types_;
    std::uint64_t typesVersion_ = 0, typesGenerationFloor_ = 0;
    std::vector<std::uint32_t> ancestry_;
    std::string metric_ = "allocated";
    std::optional<DiskitTreeActions> actions_;
    std::optional<DiskitTreeState> actionsContext_;
    std::string actionsMembership_;
    std::uint64_t actionsRequest_ = 0;
    std::optional<DiskitTreeDetails> details_;
    std::optional<DiskitTreeState> detailsContext_;
    std::optional<std::uint32_t> detailsNode_;
    std::uint64_t detailsRequest_ = 0;
    bool detailsFailed_ = false;
};
