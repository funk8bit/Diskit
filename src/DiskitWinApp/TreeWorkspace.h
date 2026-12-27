#pragma once

#include "SnapshotJson.h"

#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <unordered_map>
#include <string>
#include <vector>

namespace diskit::workspace
{
    struct TreeState
    {
        std::wstring scan;
        std::wstring sort;
        uint64_t revision{};
        uint64_t generation{};
        uint64_t version{};
        uint32_t root{};
        std::optional<uint32_t> selected;
        std::set<uint32_t> expanded;
        bool ascending{};
        bool revealSelection{};

        bool SameContext(TreeState const& other) const;
        bool operator==(TreeState const&) const = default;
    };

    struct TreeItem
    {
        uint32_t id{};
        std::optional<uint32_t> parent;
        std::wstring name;
        std::wstring kind;
        std::wstring completeness;
        std::optional<uint64_t> bytes;
        std::optional<double> fraction;
        bool hasChildren{};

        bool operator==(TreeItem const&) const = default;
    };

    struct TypeSummary
    {
        struct Row
        {
            std::wstring type;
            uint64_t bytes{};
            uint64_t count{};
            std::optional<double> fraction;

            bool operator==(Row const&) const = default;
        };

        // Shared match status for one map region: inactive, unknown, none,
        // partial or match, with exact matching and file bytes.
        struct Region
        {
            std::wstring match;
            uint64_t matchingBytes{};
            uint64_t fileBytes{};

            bool operator==(Region const&) const = default;
        };

        std::wstring scan;
        std::wstring phase;
        uint32_t root{};
        uint64_t revision{};
        uint64_t generation{};
        uint64_t version{};
        uint64_t fileBytes{};
        uint64_t hierarchyBytes{};
        std::optional<std::wstring> emphasized;
        // The shared state's localized failure; set only in the failed phase.
        std::wstring error;
        std::vector<Row> rows;
        std::unordered_map<uint32_t, Region> regions;

        bool operator==(TypeSummary const&) const = default;
    };

    // Retained descriptive details: a literal path (absent for synthetic or
    // unavailable items) and exact metrics. Never authorizes file actions.
    struct ItemDetails
    {
        uint32_t node{};
        std::optional<std::wstring> path;
        std::optional<TreeItem> item;
    };

    // Shared presentation eligibility for the selected retained item.
    struct ItemActions
    {
        uint32_t node{};
        uint32_t flags{};
        bool openView{};
    };

    // Identity-validated shell path for read-only inspection, or an error.
    struct Inspection
    {
        uint32_t node{};
        std::optional<std::wstring> path;
        std::wstring error;
    };

    struct TreeReply
    {
        uint64_t request{};
        TreeState workspace;
        std::optional<TreeItem> parent;
        std::vector<TreeItem> rows;
        bool reveal{};
        bool hasNext{};
        // The bridge's English diagnostic, and the catalog message people see.
        std::wstring error;
        std::wstring message;
    };

    // Native delivery adapter only. The shared core owns expansion, sorting,
    // selection, navigation, paging and reply acceptance; these guards cover
    // the extra DispatcherQueue hop. No child pages are accumulated here.
    class TreeWorkspace final
    {
    public:
        using Post = std::function<void(std::function<void()>)>;

        explicit TreeWorkspace(Post post);
        ~TreeWorkspace();
        TreeWorkspace(TreeWorkspace const&) = delete;
        TreeWorkspace& operator=(TreeWorkspace const&) = delete;

        // Attach to each bridge lifetime; detach only after destroying or
        // replacing it. A new lifetime starts from an empty workspace.
        void Attach(void* session);
        void SetEnabled(bool enabled);
        bool Enabled() const noexcept { return m_enabled; }
        // No shared request awaits its reply, an inspection included
        // (diagnostic settle checks).
        bool Idle() const noexcept { return m_pending.empty() && m_inspection == 0; }
        std::optional<TreeState> const& State() const noexcept { return m_state; }
        std::optional<TypeSummary> const& Types() const noexcept { return m_types; }
        std::vector<uint32_t> const& SelectionAncestry() const noexcept { return m_ancestry; }

        void AcceptSnapshot(json::Value const& root);
        void AcceptReply(std::string json);
        bool Command(int32_t code, uint32_t node = 0, bool ascending = false);
        bool Children(uint32_t parent, bool next);
        bool Reveal();
        // Independent type emphasis; nullopt clears. Uses the latest summary
        // generation, so obsolete type scopes are rejected by the shared core.
        bool Emphasize(std::optional<std::wstring> const& type);
        // At most one outstanding request of each kind; a newer one supersedes.
        bool Details(uint32_t node);
        bool Actions(uint32_t node);
        // Only the latest inspection is delivered, and only while its item
        // stays selected in the same scan and folder and the workspace was
        // not disabled since.
        bool Inspect(uint32_t node);

        std::function<void()> Changed;
        std::function<void()> Invalidated;
        std::function<void()> TypesChanged;
        std::function<void(uint32_t, TreeReply const&)> ChildrenReady;
        std::function<void(TreeReply const&)> RevealReady;
        std::function<void(ItemDetails const&)> DetailsReady;
        std::function<void(ItemActions const&)> ActionsReady;
        std::function<void(Inspection const&)> InspectionReady;

    private:
        struct Delivery;
        enum class Kind { Children, Reveal, Details, Actions };
        struct Pending
        {
            uint32_t parent{};
            Kind kind{ Kind::Children };
            TreeState context;
        };

        bool ApplyState(TreeState const& state);
        bool Query(uint32_t parent, bool next, bool reveal);
        void Track(uint64_t request, uint32_t parent, Kind kind);
        void CancelReveal();
        void AcceptItemReply(Pending const& pending, json::Value const& root);
        void AcceptInspection(std::string json);
        static void Received(void* context, uint8_t const* bytes, size_t count);
        static void ReceivedInspection(void* context, uint8_t const* bytes, size_t count);

        void* m_session{ nullptr };
        std::shared_ptr<Delivery> m_delivery;
        bool m_enabled{ false };
        std::optional<TreeState> m_state;
        uint64_t m_version{ 0 };
        uint64_t m_generationFloor{ 0 };
        uint64_t m_request{ 0 };
        std::map<uint64_t, Pending> m_pending;
        std::optional<TypeSummary> m_types;
        uint64_t m_typesVersion{ 0 };
        uint64_t m_typesGenerationFloor{ 0 };
        std::vector<uint32_t> m_ancestry;
        uint64_t m_inspection{ 0 };
        uint32_t m_inspectionNode{ 0 };
        std::wstring m_inspectionScan;
    };
}
