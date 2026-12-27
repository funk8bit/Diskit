#include "pch.h"
#include "TreeWorkspace.h"
#include "DiskitFrontendBridge.h"
#include "ProductStrings.h"
#include "DiskitProduct.h"

#include <cmath>

using namespace winrt;
using diskit::json::Value;

namespace diskit::workspace
{
    namespace
    {
        std::wstring Text(Value const& object, char const* key)
        {
            return object[key].String();
        }

        bool Boolean(Value const& object, char const* key)
        {
            return object[key].Boolean();
        }

        // Exact UInt64 tokens and byte counts arrive as decimal strings.
        std::optional<uint64_t> Exact(Value const& object, char const* key)
        {
            auto text = Text(object, key);
            if (text.empty() || text.size() > 20) return {};
            uint64_t value = 0;
            for (wchar_t character : text)
            {
                if (character < L'0' || character > L'9') return {};
                uint64_t digit = static_cast<uint64_t>(character - L'0');
                if (value > (UINT64_MAX - digit) / 10) return {};
                value = value * 10 + digit;
            }
            return value;
        }

        std::optional<uint32_t> Identity(Value const& value)
        {
            if (!value.IsNumber()) return {};
            double number = value.Number();
            if (!(number >= 0) || number > UINT32_MAX || std::floor(number) != number) return {};
            return static_cast<uint32_t>(number);
        }

        std::optional<uint32_t> Identity(Value const& object, char const* key)
        {
            return Identity(object[key]);
        }

        std::optional<TreeState> ParseState(Value const& object)
        {
            auto root = Identity(object, "root");
            auto revision = Exact(object, "revision");
            auto generation = Exact(object, "generation");
            auto version = Exact(object, "version");
            if (!root || !revision || !generation || !version || Text(object, "scan").empty()) return {};
            TreeState state;
            state.root = *root;
            state.revision = *revision;
            state.generation = *generation;
            state.version = *version;
            state.scan = Text(object, "scan");
            state.sort = Text(object, "sort");
            state.selected = Identity(object, "selected");
            state.ascending = Boolean(object, "ascending");
            state.revealSelection = Boolean(object, "revealSelection");
            auto expanded = object["expanded"];
            if (!expanded.IsArray()) return {};
            for (auto entry : expanded)
            {
                auto id = Identity(entry);
                if (!id) return {};
                state.expanded.insert(*id);
            }
            return state;
        }

        std::optional<TreeItem> ParseItem(Value const& object)
        {
            auto id = Identity(object, "id");
            if (!id) return {};
            TreeItem item;
            item.id = *id;
            item.parent = Identity(object, "parent");
            item.name = Text(object, "name");
            item.kind = Text(object, "kind");
            item.completeness = Text(object, "completeness");
            item.bytes = Exact(object, "aggregateBytes");
            item.hasChildren = Boolean(object, "hasChildren");
            if (auto fraction = object["fractionOfParent"]; fraction.IsNumber()) item.fraction = fraction.Number();
            return item;
        }

        std::shared_ptr<json::Document const> ParseReply(std::string text)
        {
            auto document = json::Document::Parse(std::move(text));
            return document && document->Root().IsObject() ? document : nullptr;
        }
    }

    bool TreeState::SameContext(TreeState const& other) const
    {
        return scan == other.scan && root == other.root &&
            revision == other.revision && generation == other.generation;
    }

    struct TreeWorkspace::Delivery : std::enable_shared_from_this<Delivery>
    {
        TreeWorkspace* owner{ nullptr };
        Post post;
    };

    TreeWorkspace::TreeWorkspace(Post post) : m_delivery(std::make_shared<Delivery>())
    {
        m_delivery->owner = this;
        m_delivery->post = std::move(post);
    }

    TreeWorkspace::~TreeWorkspace()
    {
        m_delivery->owner = nullptr;
    }

    void TreeWorkspace::Attach(void* session)
    {
        if (session != m_session)
        {
            // A new bridge lifetime publishes from version and generation
            // zero; replies to the old one's requests are no longer awaited.
            // Request IDs keep counting, so none is reused. Disabling keeps
            // the counters and floors without presentation, so they reset
            // even when nothing is shown.
            bool shown = m_state || m_types || !m_pending.empty();
            m_state.reset();
            m_types.reset();
            m_version = 0;
            m_generationFloor = 0;
            m_typesVersion = 0;
            m_typesGenerationFloor = 0;
            m_pending.clear();
            m_ancestry.clear();
            m_inspection = 0;
            if (shown && Invalidated) Invalidated();
            if (shown && Changed) Changed();
            if (shown && TypesChanged) TypesChanged();
        }
        m_session = session;
        if (m_session && m_enabled) du_frontend_tree_workspace(m_session, true);
    }

    void TreeWorkspace::SetEnabled(bool enabled)
    {
        if (m_enabled == enabled) return;
        m_enabled = enabled;
        if (m_types) m_typesGenerationFloor = m_types->generation + 1;
        m_types.reset();
        if (m_state) m_generationFloor = m_state->generation + 1;
        m_state.reset();
        m_pending.clear();
        m_ancestry.clear();
        m_inspection = 0;
        if (m_session) du_frontend_tree_workspace(m_session, enabled);
        if (Invalidated) Invalidated();
        if (Changed) Changed();
        if (TypesChanged) TypesChanged();
    }

    void TreeWorkspace::CancelReveal()
    {
        std::erase_if(m_pending, [](auto const& entry) { return entry.second.kind == Kind::Reveal; });
    }

    void TreeWorkspace::Track(uint64_t request, uint32_t parent, Kind kind)
    {
        if (!m_state) return;
        // One page per parent and one reveal/actions request; details are kept
        // per item (tree and map can each be showing one), bounded.
        std::erase_if(m_pending, [=](auto const& entry) {
            return entry.second.kind == kind &&
                ((kind != Kind::Children && kind != Kind::Details) || entry.second.parent == parent);
        });
        if (kind == Kind::Details)
        {
            size_t details = std::count_if(m_pending.begin(), m_pending.end(),
                [](auto const& entry) { return entry.second.kind == Kind::Details; });
            for (auto entry = m_pending.begin(); details >= 8 && entry != m_pending.end();)
            {
                if (entry->second.kind == Kind::Details) { entry = m_pending.erase(entry); --details; }
                else ++entry;
            }
        }
        m_pending.insert_or_assign(request, Pending{ parent, kind, *m_state });
    }

    bool TreeWorkspace::ApplyState(TreeState const& value)
    {
        if (!m_enabled || value.version < m_version || value.generation < m_generationFloor) return false;
        bool reset = !m_state || !m_state->SameContext(value);
        if (reset || m_state->selected != value.selected) m_ancestry.clear();
        // Another scan, folder or selected item makes an inspection stale; a
        // revision or sort of the same folder does not.
        if (!m_state || m_state->scan != value.scan || m_state->root != value.root ||
            (m_state->selected != value.selected && value.selected != m_inspectionNode)) m_inspection = 0;
        if (reset)
        {
            m_pending.clear();
        }
        else
        {
            if (m_state->selected != value.selected) CancelReveal();
            for (uint32_t id : m_state->expanded)
            {
                if (value.expanded.contains(id)) continue;
                std::erase_if(m_pending, [id](auto const& entry) {
                    return entry.second.kind == Kind::Reveal ||
                        (entry.second.kind == Kind::Children && entry.second.parent == id);
                });
            }
        }
        bool different = !m_state || *m_state != value;
        m_version = value.version;
        m_state = value;
        if (reset && Invalidated) Invalidated();
        if (different && Changed) Changed();
        return true;
    }

    void TreeWorkspace::AcceptSnapshot(Value const& root)
    {
        auto value = ParseState(root["treeWorkspace"]);
        if (!value)
        {
            if (m_types)
            {
                m_types.reset();
                if (TypesChanged) TypesChanged();
            }
            return;
        }
        if (!ApplyState(*value)) return;

        auto summary = root["treemapTypes"];
        auto revision = Exact(summary, "revision");
        auto generation = Exact(summary, "generation");
        auto version = Exact(summary, "version");
        auto clear = [this] {
            if (!m_types) return;
            m_types.reset();
            if (TypesChanged) TypesChanged();
        };
        if (!summary.IsObject() || Text(summary, "scan") != m_state->scan ||
            Identity(summary, "root") != m_state->root || revision != m_state->revision)
        {
            clear();
            return;
        }
        if (!generation || !version || *generation < m_typesGenerationFloor || *version < m_typesVersion)
        {
            if (m_types && (m_types->scan != m_state->scan || m_types->root != m_state->root ||
                m_types->revision != m_state->revision)) clear();
            return;
        }
        TypeSummary result;
        result.scan = m_state->scan;
        result.root = m_state->root;
        result.revision = *revision;
        result.generation = *generation;
        result.version = *version;
        result.phase = Text(summary, "phase");
        if (result.phase == L"failed")
        {
            result.error = ps::Message(root["fileTypeErrorMessage"], ps::Text("file-type.failed"));
        }
        result.fileBytes = Exact(summary, "fileBytes").value_or(0);
        result.hierarchyBytes = Exact(summary, "hierarchyBytes").value_or(0);
        if (auto emphasized = summary["emphasizedType"]; emphasized.IsString())
        {
            result.emphasized = emphasized.String();
        }
        auto regions = summary["regions"];
        if (result.phase == L"ready" && regions.IsArray())
        {
            result.regions.reserve(regions.Size());
            for (auto region : regions)
            {
                auto id = Identity(region, "id");
                if (!id) continue;
                result.regions.insert_or_assign(*id, TypeSummary::Region{
                    Text(region, "match"),
                    Exact(region, "matchingBytes").value_or(0),
                    Exact(region, "fileBytes").value_or(0) });
            }
        }
        auto rows = summary["rows"];
        if (result.phase == L"ready" && rows.IsArray())
        {
            for (auto row : rows)
            {
                auto bytes = Exact(row, "bytes");
                auto count = Exact(row, "count");
                if (!bytes || !count)
                {
                    clear();
                    return;
                }
                auto fraction = row["fraction"];
                result.rows.push_back({
                    Text(row, "type"), *bytes, *count,
                    fraction.IsNumber() ? std::optional<double>(fraction.Number()) : std::nullopt });
            }
        }
        m_typesVersion = result.version;
        bool changed = !m_types || *m_types != result;
        m_types = std::move(result);
        if (changed && TypesChanged) TypesChanged();
    }

    void TreeWorkspace::AcceptReply(std::string json)
    {
        auto document = ParseReply(std::move(json));
        if (!document) return;
        auto root = document->Root();
        auto request = Exact(root, "request");
        if (!m_enabled || !request || !m_state) return;
        auto found = m_pending.find(*request);
        if (found == m_pending.end()) return;
        Pending pending = found->second;
        m_pending.erase(found);
        if (pending.kind == Kind::Details || pending.kind == Kind::Actions)
        {
            AcceptItemReply(pending, root);
            return;
        }
        auto value = ParseState(root["workspace"]);
        bool isReveal = Boolean(root, "reveal");
        if (!value || !pending.context.SameContext(*value) || !m_state->SameContext(*value) ||
            (pending.kind == Kind::Reveal) != isReveal) return;
        if (isReveal && (value->selected != pending.context.selected ||
            m_state->selected != pending.context.selected)) return;
        TreeReply reply;
        reply.request = *request;
        reply.workspace = *value;
        reply.reveal = isReveal;
        reply.parent = ParseItem(root["parent"]);
        reply.hasNext = Boolean(root, "hasNext");
        reply.error = Text(root, "error");
        if (!reply.error.empty()) reply.message = ps::Message(root["errorMessage"], ps::Text("tree.failed-title"));
        auto rows = root["rows"];
        if (rows.IsArray())
        {
            for (auto entry : rows)
            {
                auto row = ParseItem(entry);
                if (!row) return;
                reply.rows.push_back(std::move(*row));
            }
        }
        // Current page data can follow newer selection/expansion state; never
        // roll that metadata back merely to deliver the still-current page.
        if (value->version >= m_version && !ApplyState(*value)) return;
        if (isReveal)
        {
            m_ancestry.clear();
            if (reply.error.empty())
            {
                for (auto const& row : reply.rows) m_ancestry.push_back(row.id);
            }
            if (RevealReady) RevealReady(reply);
        }
        else if (ChildrenReady)
        {
            ChildrenReady(pending.parent, reply);
        }
    }

    void TreeWorkspace::AcceptItemReply(Pending const& pending, Value const& root)
    {
        // Item replies never move workspace state; they only describe the
        // context they were requested in, which must still be current.
        auto value = ParseState(root["workspace"]);
        auto node = Identity(root, "node");
        if (!value || !node || *node != pending.parent ||
            !pending.context.SameContext(*value) || !m_state->SameContext(*value)) return;
        if (pending.kind == Kind::Details)
        {
            ItemDetails details;
            details.node = *node;
            if (auto path = root["path"]; path.IsString()) details.path = path.String();
            details.item = ParseItem(root["item"]);
            if (DetailsReady) DetailsReady(details);
            return;
        }
        // Eligibility belongs to the selection it was computed for. The reply
        // can precede the snapshot that publishes that selection.
        if (value->selected != node) return;
        if (value->version >= m_version && !ApplyState(*value)) return;
        if (!m_state || m_state->selected != node) return;
        // A flags number that is not a whole UInt32 makes the reply malformed,
        // dropped as the checks above drop one.
        auto flags = root["flags"];
        if (flags.IsNumber() && !json::Integer<uint32_t>(flags.Number())) return;
        ItemActions actions;
        actions.node = *node;
        actions.flags = flags.Integer<uint32_t>();
        actions.openView = Boolean(root, "openView");
        if (ActionsReady) ActionsReady(actions);
    }

    bool TreeWorkspace::Emphasize(std::optional<std::wstring> const& type)
    {
        if (!m_session || !m_enabled || !m_types || m_types->phase != L"ready") return false;
        if (!type) return du_frontend_treemap_emphasis(m_session, nullptr, m_types->generation);
        std::string key = to_string(*type);
        return du_frontend_treemap_emphasis(m_session, key.c_str(), m_types->generation);
    }

    bool TreeWorkspace::Details(uint32_t node)
    {
        if (!m_session || !m_enabled || !m_state) return false;
        uint64_t request = ++m_request;
        bool accepted = du_frontend_tree_item_details(m_session, node, m_state->generation, request,
            &TreeWorkspace::Received, m_delivery.get());
        if (accepted) Track(request, node, Kind::Details);
        return accepted;
    }

    bool TreeWorkspace::Actions(uint32_t node)
    {
        if (!m_session || !m_enabled || !m_state) return false;
        uint64_t request = ++m_request;
        bool accepted = du_frontend_tree_item_actions(m_session, node, m_state->generation, request,
            &TreeWorkspace::Received, m_delivery.get());
        if (accepted) Track(request, node, Kind::Actions);
        return accepted;
    }

    bool TreeWorkspace::Inspect(uint32_t node)
    {
        if (!m_session || !m_enabled || !m_state) return false;
        // Only the latest inspection for the current scan is delivered.
        m_inspection = ++m_request;
        m_inspectionNode = node;
        m_inspectionScan = m_state->scan;
        du_frontend_inspect(m_session, node, m_inspection, &TreeWorkspace::ReceivedInspection, m_delivery.get());
        return true;
    }

    void TreeWorkspace::AcceptInspection(std::string json)
    {
        auto document = ParseReply(std::move(json));
        if (!document) return;
        auto root = document->Root();
        auto request = root["request"];
        auto node = Identity(root, "node");
        // A request that is not a whole UInt64 reads as 0, which is never ours.
        if (!request.IsNumber() || !node ||
            request.Integer<uint64_t>() != m_inspection || m_inspection == 0) return;
        m_inspection = 0;
        if (*node != m_inspectionNode || !m_enabled || !m_state || m_state->scan != m_inspectionScan) return;
        Inspection result;
        result.node = *node;
        if (auto path = root["path"]; path.IsString()) result.path = path.String();
        result.error = ps::Message(root["errorMessage"]["messages"]["detail"], {});
        if (!result.path && result.error.empty()) result.error = ps::Text("inspection.item-unavailable");
        if (InspectionReady) InspectionReady(result);
    }

    void TreeWorkspace::ReceivedInspection(void* context, uint8_t const* bytes, size_t count)
    {
        if (!context || !bytes) return;
        auto delivery = static_cast<Delivery*>(context)->shared_from_this();
        std::string json(reinterpret_cast<char const*>(bytes), count);
        delivery->post([delivery, json = std::move(json)]() mutable {
            if (delivery->owner) delivery->owner->AcceptInspection(std::move(json));
        });
    }

    bool TreeWorkspace::Command(int32_t code, uint32_t node, bool ascending)
    {
        if (!m_session || !m_enabled || !m_state ||
            !du_frontend_tree_command(m_session, code, node, ascending, m_state->generation))
        {
            return false;
        }
        // Selecting another item, or none, makes an inspection stale.
        if (code == 3 || ((code == 2 || code == 7) && node != m_inspectionNode)) m_inspection = 0;
        if (code == 0)
        {
            std::erase_if(m_pending, [node](auto const& entry) {
                return entry.second.kind == Kind::Reveal ||
                    (entry.second.kind == Kind::Children && entry.second.parent == node);
            });
        }
        // Command 7 on the selected node keeps it, so its reveal stays
        // current, as on GTK and KDE.
        else if (code == 3 || ((code == 2 || code == 7) && m_state->selected != node))
        {
            CancelReveal();
        }
        else if (code >= 4 && code != 7)
        {
            m_pending.clear();
        }
        return true;
    }

    void TreeWorkspace::Received(void* context, uint8_t const* bytes, size_t count)
    {
        if (!context || !bytes) return;
        auto delivery = static_cast<Delivery*>(context)->shared_from_this();
        std::string json(reinterpret_cast<char const*>(bytes), count);
        // Always queue: a reply may arrive synchronously inside the request.
        delivery->post([delivery, json = std::move(json)]() mutable {
            if (delivery->owner) delivery->owner->AcceptReply(std::move(json));
        });
    }

    bool TreeWorkspace::Query(uint32_t parent, bool next, bool reveal)
    {
        if (!m_session || !m_enabled || !m_state) return false;
        uint64_t request = ++m_request;
        bool accepted = reveal
            ? du_frontend_tree_reveal_selection(
                m_session, m_state->generation, request, &TreeWorkspace::Received, m_delivery.get())
            : du_frontend_tree_query(
                m_session, parent, next, false, m_state->generation, request,
                &TreeWorkspace::Received, m_delivery.get());
        if (accepted) Track(request, parent, reveal ? Kind::Reveal : Kind::Children);
        return accepted;
    }

    bool TreeWorkspace::Children(uint32_t parent, bool next)
    {
        return Query(parent, next, false);
    }

    bool TreeWorkspace::Reveal()
    {
        return Query(0, false, true);
    }
}
