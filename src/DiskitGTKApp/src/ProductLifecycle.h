#ifndef DISKIT_PRODUCT_LIFECYCLE_H
#define DISKIT_PRODUCT_LIFECYCLE_H

#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <utility>
#include <vector>

struct JsonParser;

struct DiskitCapacity {
    std::uint64_t capacityBytes = 0;
    std::uint64_t accountedBytes = 0;
    std::uint64_t unfinishedBytes = 0;
    std::uint64_t unaccountedBytes = 0;
    std::uint64_t freeBytes = 0;
    bool isFinal = false;
    bool stale = false;
    bool allocationExceedsUsed = false;
    bool operator==(const DiskitCapacity &) const = default;
};
struct DiskitAggregatePage {
    std::uint32_t id = 0;
    int page = 0;
    int pages = 0;
    std::string state;
};

struct DiskitProgress {
    std::uint64_t nodes = 0;
    std::uint64_t completedContainers = 0;
    std::uint64_t pendingContainers = 0;
    std::uint64_t bytes = 0;
    std::uint64_t issues = 0;
};

struct DiskitIssueCount {
    std::string category;
    std::uint64_t count = 0;
};

struct DiskitCapabilities {
    bool canCancel = false;
    bool canRescan = false;
    bool canGoBack = false;
    bool canGoForward = false;
    bool canGoToParent = false;
};

struct DiskitBreadcrumb {
    std::uint32_t id = 0;
    std::string name;
    bool operator==(const DiskitBreadcrumb &) const = default;
};

struct DiskitHierarchyItem {
    std::uint32_t id = 0;
    std::uint32_t parent = 0;
    std::string name;
    std::string kind;
    std::uint64_t bytes = 0;
    int depth = 0;
    int branch = 0;
    bool incomplete = false;
    bool aggregate = false;
    std::size_t aggregateMembers = 0;
    int hiddenDepth = 0;
    // A type-grouped file's folder relative to the focused folder; empty for
    // every other entry.
    std::string relativeParentPath = {};
    // A file-type group's, or a type page root's, canonical type, as File
    // Types rows and the selected type carry it, where `name` is its display
    // text ("no type" against the translated No extension); empty for every
    // other entry.
    std::string type = {};
    bool operator==(const DiskitHierarchyItem &) const = default;
};

struct DiskitListItem {
    std::uint32_t id = 0;
    std::uint32_t parent = 0;
    std::string name;
    std::string relativeParentPath;
    std::string kind;
    std::uint64_t bytes = 0;
    bool incomplete = false;
    bool aggregate = false;
    std::size_t aggregateMembers = 0;
    bool operator==(const DiskitListItem &) const = default;
};

struct DiskitFileTypeRow {
    std::string type;
    double percentage = 0;
    std::uint64_t bytes = 0;
    bool operator==(const DiskitFileTypeRow &) const = default;
};

struct DiskitGatheredItem {
    std::uint32_t id = 0;
    std::string name;
    std::string relativeParentPath;
    std::uint64_t bytes = 0;
    bool directory = false;
    std::string status;
    std::string message;
};
struct DiskitGatheredState {
    std::vector<DiskitGatheredItem> items;
    std::vector<std::uint32_t> covered; // both in node order, as published
    std::vector<std::uint32_t> operated;
    std::vector<std::uint32_t> itemIDs; // the items' IDs, sorted
    bool mode = false;
    bool running = false;
    bool canRun = false;
    unsigned completed = 0;
    unsigned total = 0;
    std::uint64_t promptID = 0;
    std::string promptKind;
    std::string promptName;
    bool promptDirectory = false;
    bool replacementAllowed = false;
    std::string error;
};

class DiskitLifecycle final {
public:
    using CancelHandler = std::function<void()>;

    [[nodiscard]] const DiskitGatheredState &gathered() const { return gathered_; }
    void beginSession();
    // Loads the snapshot into parser, whose root a caller can read again after.
    bool apply(JsonParser *parser, const std::string &json, std::string *diagnostic = nullptr);
    void setCancelHandler(CancelHandler handler);
    bool requestCancel();

    [[nodiscard]] const std::string &statusText() const { return statusText_; }
    [[nodiscard]] const std::string &guidanceText() const { return guidanceText_; }
    /// The stale line with what changed, and the cause alone; set only while stale.
    [[nodiscard]] const std::string &staleStatusText() const { return staleStatusText_; }
    [[nodiscard]] const std::string &staleCauseText() const { return staleCauseText_; }
    [[nodiscard]] const std::string &state() const { return state_; }
    [[nodiscard]] const std::string &bridgeStateText() const { return bridgeStateText_; }
    [[nodiscard]] const std::string &error() const { return error_; }
    [[nodiscard]] const std::string &rootName() const { return rootName_; }
    [[nodiscard]] std::uint64_t revision() const { return revision_; }
    [[nodiscard]] const DiskitProgress &progress() const { return progress_; }
    [[nodiscard]] const std::vector<DiskitIssueCount> &issueCounts() const
    {
        return issueCounts_;
    }
    [[nodiscard]] const DiskitCapabilities &capabilities() const { return capabilities_; }
    [[nodiscard]] std::size_t listCount() const { return listCount_; }
    [[nodiscard]] std::size_t totalListCount() const { return totalListCount_; }
    [[nodiscard]] bool stale() const { return stale_; }
    [[nodiscard]] bool cancelRequested() const { return cancelRequested_; }
    // Whether the last applied snapshot was control-only: a cancellation's
    // revision 0, which keeps the presentation, the Treemap's included.
    [[nodiscard]] bool controlOnly() const { return controlOnly_; }
    [[nodiscard]] const std::vector<DiskitBreadcrumb> &breadcrumbs() const { return breadcrumbs_; }
    // Changes whenever the crumbs do.
    [[nodiscard]] std::uint64_t breadcrumbsVersion() const { return breadcrumbsVersion_; }
    [[nodiscard]] const std::vector<DiskitHierarchyItem> &visualization() const { return visualization_; }
    // Changes whenever the visualization does.
    [[nodiscard]] std::uint64_t visualizationVersion() const { return visualizationVersion_; }
    [[nodiscard]] const std::vector<DiskitListItem> &list() const { return list_; }
    // Changes whenever the list does.
    [[nodiscard]] std::uint64_t listVersion() const { return listVersion_; }
    // The list's first row with an ID, or null: a binary search of an index
    // refilled wherever the list changes, so it never answers for an old list.
    [[nodiscard]] const DiskitListItem *listItem(std::uint32_t id) const;
    [[nodiscard]] std::optional<std::uint32_t> selectedNode() const { return selectedNode_; }
    const DiskitCapacity &capacity() const { return capacity_; }
    const DiskitAggregatePage &aggregatePage() const { return aggregatePage_; }
    bool fileTypeGraphActive() const { return fileTypeGraphActive_; }
    const std::string &fileTypeGroup() const { return fileTypeGroup_; }
    int fileTypePage() const { return fileTypePage_; }
    int fileTypePages() const { return fileTypePages_; }
    [[nodiscard]] const std::string &validatedInspectionPath() const { return validatedInspectionPath_; }
    [[nodiscard]] std::optional<std::uint32_t> validatedInspectionNode() const
    {
        return validatedInspectionNode_;
    }
    [[nodiscard]] std::uint32_t focusedNode() const { return focusedNode_; }
    [[nodiscard]] bool ascending() const { return ascending_; }
    [[nodiscard]] const std::string &listMode() const { return listMode_; }
    [[nodiscard]] const std::string &fileTypeState() const { return fileTypeState_; }
    [[nodiscard]] const std::string &fileTypeError() const { return fileTypeError_; }
    [[nodiscard]] std::uint64_t fileTypeTotalBytes() const
    {
        return fileTypeTotalBytes_;
    }
    [[nodiscard]] const std::vector<DiskitFileTypeRow> &fileTypes() const
    {
        return fileTypes_;
    }
    // Changes whenever the file type rows do.
    [[nodiscard]] std::uint64_t fileTypesVersion() const { return fileTypesVersion_; }
    [[nodiscard]] bool isSuccessfulEmpty() const;
    [[nodiscard]] bool isFailedWithoutResults() const { return failedWithoutResults_; }
    [[nodiscard]] bool isAccessLimited() const;
    [[nodiscard]] bool isIncomplete() const;
    [[nodiscard]] bool isTerminal() const;

private:
    DiskitGatheredState gathered_;
    std::string state_ = "idle";
    std::string bridgeStateText_;
    std::string error_;
    std::string rootName_;
    std::uint64_t revision_ = 0;
    std::uint64_t previousRevision_ = 0;
    DiskitProgress progress_;
    std::vector<DiskitIssueCount> issueCounts_;
    DiskitCapabilities capabilities_;
    std::size_t visualizationCount_ = 0;
    std::size_t listCount_ = 0;
    std::size_t totalListCount_ = 0;
    bool stale_ = false;
    bool successfulEmpty_ = false;
    bool failedWithoutResults_ = false;
    bool controlOnly_ = false;
    std::string statusText_;
    std::string guidanceText_;
    std::string staleStatusText_;
    std::string staleCauseText_;
    bool cancelRequested_ = false;
    CancelHandler cancelHandler_;
    std::vector<DiskitBreadcrumb> breadcrumbs_;
    // The next crumbs, and below the next file type rows, parse into held
    // vectors, swapped in with a new version when they differ.
    std::vector<DiskitBreadcrumb> parsedBreadcrumbs_;
    std::uint64_t breadcrumbsVersion_ = 0;
    std::vector<DiskitHierarchyItem> visualization_;
    // The next visualization parses into this held vector, swapped in when it differs.
    std::vector<DiskitHierarchyItem> parsedVisualization_;
    std::uint64_t visualizationVersion_ = 0;
    std::vector<DiskitListItem> list_;
    std::uint64_t listVersion_ = 0;
    // The next list parses into this held vector, its rows' strings reassigned
    // in place, and is swapped in when it differs.
    std::vector<DiskitListItem> parsedList_;
    // Each row's (ID, place) in list_, sorted: held, refilled with list_.
    std::vector<std::pair<std::uint32_t, std::uint32_t>> listIndex_;
    std::optional<std::uint32_t> selectedNode_;
    std::optional<std::uint32_t> validatedInspectionNode_;
    std::string validatedInspectionPath_;
    DiskitCapacity capacity_;
    DiskitAggregatePage aggregatePage_;
    bool fileTypeGraphActive_ = false;
    std::string fileTypeGroup_;
    int fileTypePage_ = 0;
    int fileTypePages_ = 1;
    std::uint32_t focusedNode_ = 0;
    bool ascending_ = false;
    std::string listMode_ = "ranked";
    std::string fileTypeState_ = "inactive";
    std::string fileTypeError_;
    std::uint64_t fileTypeTotalBytes_ = 0;
    std::vector<DiskitFileTypeRow> fileTypes_;
    std::vector<DiskitFileTypeRow> parsedFileTypes_;
    std::uint64_t fileTypesVersion_ = 0;
};

#endif
