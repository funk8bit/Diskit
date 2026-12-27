#pragma once

#include "MainWindow.g.h"
#include "DiskitFrontendBridge.h"
#include "HierarchyRenderer.h"
#include "MapSurface.h"
#include "ProductTreemap.h"
#include "SnapshotJson.h"
#include "TreeWorkspace.h"
#include "WorkspaceBenchmark.h"
#include <array>
#include <functional>
#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <thread>
#include <unordered_map>
#include <unordered_set>

namespace winrt::DiskitWinApp::implementation
{
    struct MainWindow : MainWindowT<MainWindow>
    {
        MainWindow();
        ~MainWindow();

        void StartScan(
            std::wstring const& path,
            bool useMFT = false,
            uint32_t maximumMFTReadSize = 4'194'304,
            bool reuseMFTReadBuffer = true,
            bool avoidCommonMFTAttributeCopy = true,
            bool useContiguousMFTDisplayNameDecoding = true,
            bool collectMFTTreeStoreAttribution = false,
            bool useSingleProbeNameInterning = true,
            bool collectMFTEdgeAttribution = false,
            bool repeatOptions = false);
        void ConfigureFlowDirection(bool rtl);
#ifdef DISKIT_PROFILE_DIAGNOSTICS
        void ConfigureProfileEvidence(std::wstring const& path);
#endif

    private:
        // One per bridge lifetime. Work it queued for the UI thread holds it
        // and is dropped once the window has replaced that lifetime.
        struct BridgeContext : std::enable_shared_from_this<BridgeContext>
        {
            winrt::weak_ref<MainWindow> window;
            Microsoft::UI::Dispatching::DispatcherQueue dispatcher{ nullptr };
            // Snapshots are complete states, so only the latest one waits for
            // the UI thread; a scan publishing faster than the UI draws must
            // not queue a backlog that keeps the thread from rendering.
            std::mutex pendingLock;
            std::optional<std::string> pending;
            // Capacity for the next copy: a parsed snapshot's text the UI
            // thread returned, or a pending one a newer snapshot replaced.
            std::string spare;
            int64_t pendingArrivedCounter{ 0 };
            // Profile receipts only: first arrival of each terminal state.
            int64_t completeArrivedCounter{ 0 };
            int64_t staleArrivedCounter{ 0 };
#ifdef DISKIT_WORKSPACE_BENCHMARK
            double pendingQueued{ 0 };
#endif
        };

        std::shared_ptr<BridgeContext> MakeBridgeContext();
        static void SnapshotCallback(void* context, uint8_t const* bytes, size_t count);
        void AcceptSnapshot(std::string json);
        void UpdateRankedItems();
        void ChooseFolder(bool mft = false);
        // Scans one dropped folder as ChooseFolder does; other drops do nothing.
        winrt::fire_and_forget ScanDroppedFolder(Microsoft::UI::Xaml::DragEventArgs args);
        void RequestMFTScan(std::wstring const& path);
        void ReportElevatedMFTRequest(std::wstring const& path, DWORD result);
        void HideOverviewNotice();
        void ShowOverviewNotice(
            Microsoft::UI::Xaml::Controls::InfoBarSeverity severity,
            std::wstring const& message,
            bool retryVolumes = false);
        void LocalizeNotice(Microsoft::UI::Xaml::Controls::InfoBar const& notice);
        void ShowOverview();
        void FocusOverviewFolder();
        void PassFocusToChartButton(Microsoft::UI::Xaml::UIElement const& leaving);
        void SetCommandEnabled(Microsoft::UI::Xaml::Controls::Control const& button, bool enabled);
        // Replaces the bridge lifetime: the shared reset keeps preferences;
        // the scan, its queries and Gather state go.
        void ReleaseScan();
        // Asks for Home and the volume cards; a worker thread runs the volume
        // queries and the cards appear when it finishes.
        void PopulateVolumes();
        void LayoutVolumeCards();
        // Uses no window state, so the prompt can wait on another thread.
        static DWORD StartElevatedMFTScan(std::wstring const& path);
        // The exception being handled as an HRESULT whose system text a
        // notice or diagnostic can present; call only inside a catch block.
        static HRESULT CaughtFailure() noexcept;
        // A volume query that could not start or failed on its thread.
        void ShowVolumesUnavailable(HRESULT failure);
        void SelectRankedItem();
        void SelectFileType();
        void ClearRankedSelection();
        void ClearFileTypeSelection();
        void UpdateFileTypePresentation(diskit::json::Value const& snapshot);
        void UpdateRightPaneSelectionIndicators();
        void PresentResultsList();
        void ReplaceListRows(
            Microsoft::UI::Xaml::Controls::ListView const& list,
            std::vector<winrt::Windows::Foundation::IInspectable> const& rows,
            int32_t focusRow);
        void OpenFileTypePage(std::wstring const& type);
        bool TypePageShown() const { return m_fileTypeMode && !m_groupType.empty(); }
        std::optional<int32_t> EmphasizedTypeBranch() const;
        // The type-grouped chart's synthetic root: neither a group nor a member.
        static bool GroupedRoot(diskit::renderer::Item const& item) { return item.aggregate && item.kind == L"directory"; }
        // The name an item is shown by: a file-type group's or the grouped
        // root's canonical type in the catalog's words, "no type" among them;
        // comparisons keep the canonical item.name.
        static std::wstring ItemName(diskit::renderer::Item const& item);
        // The chart item that presents a node: the Results list's Smaller
        // Objects group has an id of its own, so the chart presents it as its
        // group in the same folder; any other node is itself.
        uint32_t ChartNode(uint32_t node) const;
        void ApplyAllRegionEmphasis();
        void ApplyLocalSelection(uint32_t node);
        // Reveal and Open: the shared session revalidates the
        // retained identity before the adapter returns a shell path; only the
        // latest request is acted on.
        enum class ShellAction { Reveal, Open };
        void InspectSelectedItem(ShellAction action);
        void InspectItem(uint32_t node, ShellAction action);
        void SetItemCommandsEnabled(bool enabled);
        // The final hand-off of an inspected item to the shell; no path is a
        // refused inspection.
        bool HandOffInspection(ShellAction action, std::optional<std::wstring> const& path);
        void ShowInspectionFailure(Microsoft::UI::Xaml::Controls::TextBlock const& status, std::wstring const& text);
        // The status text when the shell did not take an inspected path: the
        // length limit for an existing path too long for the shell.
        static std::wstring ShellFailureText(ShellAction action, std::wstring const& path);
        // Activatable ancestors and the current folder, as the snapshot
        // presents them; the trail is rebuilt only when it changes.
        void PresentBreadcrumbs(std::vector<std::pair<uint32_t, std::wstring>> const& crumbs);
        // Shared volume capacity and Smaller Objects expansion, as the
        // latest snapshot presents them.
        void UpdateCapacityPresentation();
        void UpdateAggregateControls();
        // A group's member page is open, in either chart.
        bool MemberPageOpen() const;
        // Treemap lists an open group's members in its right column.
        bool AggregateListShown() const;
        void CloseAggregateList();
        void LayoutCapacityLegend();
        void LayoutResultCommands();
        void LayoutTreemapGroupBar();
        // The right column's width and its panes' rows, keeping the minimums
        // their controls need.
        void ApplyRightColumnSizes();
        // Native memory-pressure delivery to the shared cache eviction.
        void StartMemoryPressureMonitor();
        void StopMemoryPressureMonitor();
        void ForwardMemoryPressure();
        void MemoryPressureMonitorFailed(uint64_t generation, wchar_t const* operation, HRESULT failure);
        bool UpdateVisualization(diskit::json::Value const& entries);
        void DrawVisualization();
        void VisualizationSizeChanged();
        bool PresentHiddenDepth();
        void UpdatePresentedHiddenDepth();
        uint32_t PresentedHiddenDepth(uint32_t id) const;
        // Map painting: the base layer (blocks, Results type styling, Treemap
        // type shading, borders and labels), the Treemap selection layer (dim,
        // match outlines and the outline) and the focus layer (selected,
        // current and hovered strokes). Each repaints only its own layer and
        // returns its status, which MapPainted records.
        HRESULT PaintMap();
        HRESULT PaintMapBase();
        HRESULT PaintMapSelection();
        HRESULT PaintMapFocus();
        HRESULT MapPainted(HRESULT result, bool complete);
        void RecoverMapPaint();
        void UpdateVisualizationAutomation();
        void UpdateVisualizationItemStatus();
        void SetHoveredVisualizationNode(
            uint32_t id,
            bool showCallout,
            float x = 0,
            float y = 0,
            bool highlightRankedRow = true);
        void UpdateRankedHover(uint32_t id, bool hovered);
        void PaintLinkedRow(Microsoft::UI::Xaml::Controls::Panel const& content, bool linked);
        hstring RankedRowStatus(uint32_t id, bool linked) const;
        // Pointer hover over the chart (the Sunburst center included) or a
        // tree row: the chart item highlights at once, and either callout
        // opens after one short delay (D14 decision).
        void HoverVisualizationAt(Windows::Foundation::Point point);
        void HoverTreeRow(std::optional<uint32_t> id, Windows::Foundation::Point point);
        void StartHoverDelay(bool tree, uint32_t id, Windows::Foundation::Point point);
        void CancelHoverDelay();
        void ShowTreeDetails(uint32_t id, Windows::Foundation::Point point);
        void HideTreeDetails();
        bool TreeHasFocus();
        // A pager row the user reached keeps the native selection.
        bool TreePagerSelectionKept();
        // F4.2: a failed selection reveal's message with Retry; empty hides it.
        void ShowTreeRevealFailure(std::wstring const& message);
        std::wstring VisualizationItemPath(diskit::renderer::Item const& item) const;
        void UpdateSunburstCenter();
        // Treemap workspace: shared tree, map geometry and native panes.
        bool TreemapActive() const noexcept;
        void SetVisualizationMode(diskit::renderer::Mode mode);
        void ApplyWorkspaceLayout();
        void ApplyWorkspaceFractions();
        // The workspace rows' minimum heights from their panes' needs.
        void ApplyWorkspaceMinimums();
        // The shown page's need in DIPs: every control in its smallest
        // presentation, at the window's current width; the window keeps it as
        // its minimum (the standing direction on window size).
        winrt::Windows::Foundation::Size WindowNeed();
        void ApplyWindowMinimum();
        // ApplyWindowMinimum once after the current round of layout changes.
        void RequestWindowMinimum();
        // A pane's or the chart's least width, from its controls' sizes.
        double TreePaneMinimumWidth();
        double TypesPaneMinimumWidth();
        double ChartCardMinimumWidth();
        void UpdatePaneMinimums();
        // An element's least width from its fixed widths and texts (a text
        // trims to an ellipsis or wraps between words), without measuring it.
        static double LeastWidth(Microsoft::UI::Xaml::UIElement const& element);
        // A text's unwrapped size in a TextBlock's font, and the widest size
        // text the byte format gives in it.
        static winrt::Windows::Foundation::Size MeasureText(
            Microsoft::UI::Xaml::Controls::TextBlock const& font, std::wstring_view text);
        static std::wstring WidestDigits(Microsoft::UI::Xaml::Controls::TextBlock const& font, std::wstring text);
        static double WidestSizeWidth(Microsoft::UI::Xaml::Controls::TextBlock const& font);
        // The chart's own need, a square side: the Sunburst centre with its
        // name, size and parent, or one map label line.
        double ChartNeed();
        // The diameter the Sunburst centre needs for its labels, with the
        // name on one or two lines.
        double SunburstCenterNeed(uint32_t nameLines);
        void LoadWorkspacePreferences();
        void SaveWorkspacePreferences();
        void AdjustWorkspaceFraction(bool height, double delta, bool save);
        uint32_t HitVisualization(float x, float y) const;
        // The type-grouped Sunburst's root where (x, y) falls on its centre,
        // which hits no piece, else UINT32_MAX.
        uint32_t HitGroupedCentre(float x, float y) const;
        void DrawTreemap(float width, float height);
        void UpdateTreemapSelection();
        void InitializeWorkspaceTree();
        bool EnsureTreeList();
        void InvalidateTree();
        void SynchronizeTree();
        void RebuildTree();
        void ScheduleTreeFetch();
        void FetchTreePages();
        bool RequestTreePage(uint32_t parent, bool next);
        void FillTreeContainer(
            Microsoft::UI::Xaml::Controls::TreeViewItem const& container,
            Microsoft::UI::Xaml::Controls::TreeViewNode const& node);
        void RefreshRealizedTreeRows();
        // Measures the tree's value columns; true when their widths changed.
        bool ApplyTreeColumnWidths();
        // Measures the File Types rows' columns; true when their widths changed.
        bool ApplyTypeColumnWidths();
        void UpdateTreeHover(uint32_t id, bool hovered);
        hstring TreeRowStamp(Microsoft::UI::Xaml::Controls::TreeViewNode const& node) const;
        void OpenTreeNode(
            Microsoft::UI::Xaml::Controls::TreeViewNode const& node,
            bool openRows,
            bool loadPagers);
        void SortTree(int32_t code);
        void UpdateWorkspaceTypes();
        void PresentWorkspaceTypeRows(std::vector<diskit::workspace::TypeSummary::Row> const& rows, bool empty);
        void FillWorkspaceTypeRow(Microsoft::UI::Xaml::Controls::ListViewItem const& container, uint32_t index);
        std::wstring WorkspaceTypeRowName(diskit::workspace::TypeSummary::Row const& row);
        // Independent type emphasis, grouping, retained details and
        // item actions. Shared models decide; these present and dispatch.
        void InitializeWorkspaceItems();
        void SelectWorkspaceType();
        void ApplyTreemapTypeEmphasis();
        std::wstring TypeMatchText(uint32_t id) const;
        std::pair<Microsoft::UI::Xaml::Media::ImageSource, std::wstring> TypePresentation(
            std::wstring const& type);
        void UpdateTreemapGrouping(diskit::json::Value const& snapshot);
        void UpdateTreemapGroupControls();
        void ShowChartDetails(uint32_t id, float x, float y);
        void ShowFocusedChartDetails();
        void PlaceChartDetails(float x, float y);
        std::wstring DetailsText(diskit::workspace::ItemDetails const& details) const;
        Microsoft::UI::Xaml::Controls::MenuFlyout MakeItemMenu();
        Microsoft::UI::Xaml::Controls::MenuFlyout MakeChartMenu();
        void ShowItemMenu(
            uint32_t node,
            Microsoft::UI::Xaml::UIElement const& target,
            std::optional<Windows::Foundation::Point> position);
        void InspectWorkspaceItem(uint32_t node, ShellAction action);
        bool WorkspaceSelectionInspectable() const;
        void ShowChartMenu(uint32_t node, std::optional<winrt::Windows::Foundation::Point> position);
        void AcceptInspection(std::string const& json);
        void AcceptWorkspaceInspection(diskit::workspace::Inspection const& inspection);
        static void InspectionCallback(void* context, uint8_t const* bytes, size_t count);
        std::optional<uint32_t> TreeNodeID(
            Microsoft::UI::Xaml::Controls::TreeViewNode const& node) const;
        Microsoft::UI::Xaml::Controls::TreeViewNode TreeNodeFromSource(
            Windows::Foundation::IInspectable const& source, bool chevron = false);
        void SelectVisualizationItem(float x, float y, bool activate);
        void SelectVisualizationNode(uint32_t node, bool activate);
        // A Gather click on a chart item: select now, toggle after the
        // double-click interval. A keyboard one toggles the item alone.
        void GatherClickVisualizationNode(uint32_t node, bool keyboard = false);
        void MoveVisualizationCurrent(int32_t delta, bool absolute, bool end);
        void HandleVisualizationKey(Microsoft::UI::Xaml::Input::KeyRoutedEventArgs const& event);
        static bool RevealPathInExplorer(std::wstring const& path);
        static bool OpenPathInShell(std::wstring const& path);
        // Whether this process runs as administrator; fixed for its lifetime.
        static bool Elevated();
        void ApplyProductText();
        static std::string Utf8(std::wstring const& value);
        // A filesystem target's exact UTF-8, or nothing when it is not valid
        // UTF-16; a repaired copy would name a different path.
        static std::optional<std::string> PathUtf8(std::wstring const& value);
#if defined DISKIT_PROFILE_DIAGNOSTICS || defined DISKIT_WORKSPACE_BENCHMARK
        // Diagnostic builds only. Writes bytes to a new file at destination
        // (publish false: never replaces a file), or to destination + ".tmp"
        // and then over destination (publish true). Returns ERROR_SUCCESS, or
        // the Windows error with the failed step, its path and the reason in
        // failure; a failure keeps any file that existed before and deletes
        // the file this call created.
        static DWORD WriteDiagnosticFile(
            std::wstring const& destination, std::string const& bytes, bool publish, std::wstring& failure);
        // Writes "diskit: <message>" to the debugger and standard error.
        static void ReportDiagnosticFailure(std::wstring const& message);
#endif
        // A snapshot integer under json::Integer's rule: absent or not a
        // number reads as the fallback, as before; a number that is not a
        // whole value in T's range throws the hresult_error AcceptSnapshot
        // presents through status.snapshot-error, naming the field.
        template <typename T> static T SnapshotInteger(
            diskit::json::Value const& value, std::string_view field, T fallback = 0)
        {
            if (!value.IsNumber()) return fallback;
            auto number = diskit::json::Integer<T>(value.Number());
            if (!number) FailSnapshotNumber(field);
            return *number;
        }
        [[noreturn]] static void FailSnapshotNumber(std::string_view field);
        // The status line for a snapshot that could not be read.
        void PresentSnapshotError(winrt::hresult_error const& error);
        // Callers that keep text take it without a copy; XAML text takes it as a parameter.
        static std::wstring FormatBytes(uint64_t bytes);

        struct RankedRow
        {
            uint32_t id;
            std::wstring text;
            std::wstring name;
            std::wstring relativeParent;
            std::wstring kind;
            uint64_t bytes;
            std::wstring path;
            uint32_t graphColor;
            bool aggregate;
            bool incomplete;
            // The bridge's item kind, for shared eligibility.
            std::string kindKey;
            // For Open View's eligibility.
            std::optional<uint32_t> parent;

            bool operator==(RankedRow const&) const = default;
        };
        // The row that presents a node, ChartNode's reverse: the chart's
        // Smaller Objects group is presented by the list's group row in the
        // same folder; any other node by its own row, if listed.
        std::vector<RankedRow>::const_iterator RankedRowFor(std::vector<RankedRow> const& rows, uint32_t node) const;

        // The bridge's CapacityPresentation: present only for an allocated
        // scan focused on a whole volume.
        struct Capacity
        {
            uint64_t capacityBytes{};
            uint64_t accountedBytes{};
            uint64_t unfinishedBytes{};
            uint64_t unaccountedBytes{};
            uint64_t freeBytes{};
            bool isFinal{};
            bool allocationExceedsUsed{};

            bool operator==(Capacity const&) const = default;
        };

        // The open Smaller Objects group, as the snapshot reports it.
        struct AggregatePage
        {
            uint32_t id{};
            int32_t page{};
            int32_t pages{};
            std::wstring state;

            bool operator==(AggregatePage const&) const = default;
        };

        // The snapshot presentation a set of ranked rows describes.
        struct RankedContext
        {
            uint32_t focusedNode{ UINT32_MAX };
            std::wstring listMode;
            bool ascending{};
            uint32_t aggregateId{ UINT32_MAX };
            int32_t aggregatePage{ -1 };

            bool operator==(RankedContext const&) const = default;
        };

        struct IssueCount
        {
            std::wstring category;
            uint64_t count;

            bool operator==(IssueCount const&) const = default;
        };

        struct FileTypeRow
        {
            std::wstring type;
            double percentage;
            uint64_t bytes;

            bool operator==(FileTypeRow const&) const = default;
        };

        struct VolumeInfo
        {
            std::wstring root;
            std::wstring label;
            std::wstring filesystem;
            // GetDiskFreeSpaceExW's total, total free and caller-available
            // bytes; -1 when the query failed.
            int64_t total;
            int64_t free;
            int64_t available;
            // Catalog key of the media description; text is resolved on the UI thread.
            std::string mediaKey;
            bool scanSupported;
        };

        // What the overview shows, gathered off the UI thread. Icons not
        // taken by the cards are destroyed with the query.
        struct OverviewQuery
        {
            struct Volume
            {
                VolumeInfo info;
                HICON icon{};
            };

            OverviewQuery() = default;
            OverviewQuery(OverviewQuery const&) = delete;
            OverviewQuery& operator=(OverviewQuery const&) = delete;
            ~OverviewQuery();

            std::wstring home;
            std::wstring homeMFT;
            HICON homeIcon{};
            bool enumerationFailed{ false };
            std::vector<Volume> volumes;
        };

        static std::shared_ptr<OverviewQuery> QueryOverview(
            std::wstring const& home);
        // No query is a failed one, with its failure.
        void FinishOverviewQuery(OverviewQuery* query, HRESULT failure, uint64_t generation);
        void PresentOverview(OverviewQuery& query);
        uint64_t m_overviewGeneration{ 0 };
        bool m_overviewQueryActive{ false };

        // One drawn map block: the shared region and, for Sunburst arcs, its
        // device-independent Direct2D geometry.
        struct RenderedRegion
        {
            uint32_t id;
            uint32_t color;
            diskit::renderer::Region region;
            winrt::com_ptr<ID2D1Geometry> geometry;
            bool hidesDepth{ false };
        };
        uint32_t RegionFillColor(RenderedRegion const& rendered, std::optional<int32_t> typeBranch) const;
        void StrokeRegion(ID2D1DeviceContext* context, ID2D1SolidColorBrush* brush,
            RenderedRegion const& rendered, float thickness) const;
        winrt::com_ptr<IDWriteTextLayout> LabelLayout(std::wstring const& text, bool semibold);
        // The size the window's own 12 DIP text has at the Windows text size.
        static float MapLabelFontSize();

        // Shared presentation eligibility of a Ranked Items row; Reveal also
        // requires the row's path to lie within the scanned root.
        static bool RowInspectable(RankedRow const& row);

        std::shared_ptr<BridgeContext> m_bridgeContext;
        void* m_session{ nullptr };
        std::vector<RankedRow> m_rankedRows;
        std::vector<FileTypeRow> m_fileTypeRows;
        std::wstring m_selectedFileType;
        std::vector<diskit::renderer::Item> m_visualizationItems;
        std::vector<RenderedRegion> m_renderedRegions;
        std::unordered_map<uint32_t, size_t> m_renderedIndex;
        std::unique_ptr<diskit::paint::MapSurface> m_mapSurface;
        // A draw paints every layer once, after its own restyling.
        bool m_mapPaintDeferred{ false };
        // A failed layer paint pauses map hits until PaintMap paints a
        // complete frame; automatic repaints share a bounded budget.
        bool m_mapPaintFailed{ false };
        uint32_t m_mapRecoveries{ 0 };
        Microsoft::UI::Dispatching::DispatcherQueueTimer m_mapRetryTimer{ nullptr };
        bool m_mapScaleObserved{ false };
        winrt::com_ptr<ID2D1StrokeStyle> m_dashedStroke;
        winrt::com_ptr<ID2D1StrokeStyle> m_dottedStroke;
        // The size the label formats and measured labels were made for.
        float m_labelFontSize{ 0.0f };
        winrt::com_ptr<IDWriteTextFormat> m_labelFormat;
        winrt::com_ptr<IDWriteTextFormat> m_strongLabelFormat;
        // One paint brush for every layer, made again for a replaced device.
        winrt::com_ptr<ID2D1SolidColorBrush> m_mapBrush;
        winrt::com_ptr<ID2D1Device> m_mapBrushDevice;
        ID2D1SolidColorBrush* MapBrush(ID2D1DeviceContext* context);
        // Sunburst arcs by fill colour, kept between base paints.
        std::unordered_map<uint32_t, std::vector<ID2D1Geometry*>> m_arcsByColor;
        // The transparent background of rows that show no linked highlight.
        Microsoft::UI::Xaml::Media::SolidColorBrush m_transparentBrush{ winrt::Windows::UI::Color{ 0, 0, 0, 0 } };
        // Shared Sunburst geometry (as on Linux) and the colors it was
        // painted with, which Ranked Items markers repeat.
        diskit::product::Sunburst m_productSunburst;
        std::unordered_map<uint32_t, uint32_t> m_chartColors;
        // Per presented item, the deeper levels the drawn chart leaves out
        // (Sunburst: the shared projection; Treemap: the session depth), and
        // the presented order of the items the chart drew.
        std::unordered_map<uint32_t, uint32_t> m_presentedHiddenDepth;
        std::vector<uint32_t> m_visualizationOrder;
        diskit::renderer::Mode m_visualizationMode{ diskit::renderer::Mode::Sunburst };
        // Canvas size of the drawn frame, and the resize preview scheduling.
        float m_layoutWidth{ 0 };
        float m_layoutHeight{ 0 };
        bool m_resizePreview{ false };
        bool m_settlingVisualization{ false };
        Microsoft::UI::Dispatching::DispatcherQueueTimer m_resizeTimer{ nullptr };
        uint32_t m_currentVisualizationNode{ UINT32_MAX };
        uint32_t m_hoveredNode{ UINT32_MAX };
        bool m_rankedHoverPainted{ false };
        bool m_visualizationFocused{ false };
        std::wstring m_rootPath;
        uint32_t m_selectedNode{ UINT32_MAX };
        bool m_applyingSnapshot{ false };
        bool m_rankedListInitialized{ false };
        // The latest snapshot not yet presented by the dormant Ranked Items.
        std::shared_ptr<diskit::json::Document const> m_rankedSnapshot;
        // The latest parsed snapshot, whose storage the next one reuses once
        // nothing else holds it.
        std::shared_ptr<diskit::json::Document const> m_snapshotDocument;
        std::wstring m_rankedFocusedPath;
        bool m_rankedScanning{ false };
        // The context of m_rankedRows; scan-time stabilisation needs a match.
        RankedContext m_rankedContext;
        // The focused node of the last presented File Types snapshot.
        uint32_t m_fileTypeFocusedNode{ UINT32_MAX };
        bool m_fileTypeMode{ false };
        bool m_fileTypeListInitialized{ false };
        std::wstring m_fileTypeState{ L"inactive" };
        bool m_visualizationInitialized{ false };
        bool m_canGoParent{ false };
        bool m_scanActive{ false };
        bool m_useMFT{ false };
        // The options the shown scan started with, which Rescan repeats.
        bool m_followLinks{ false };
        bool m_crossVolumes{ false };
        bool m_elevationPending{ false };
        bool m_choosingFolder{ false };
        uint32_t m_maximumMFTReadSize{ 4'194'304 };
        bool m_reuseMFTReadBuffer{ true };
        bool m_avoidCommonMFTAttributeCopy{ true };
        bool m_useContiguousMFTDisplayNameDecoding{ true };
        bool m_collectMFTTreeStoreAttribution{ false };
        bool m_useSingleProbeNameInterning{ true };
        bool m_collectMFTEdgeAttribution{ false };
        bool m_showingOverview{ true };
#ifdef DISKIT_PROFILE_DIAGNOSTICS
        bool m_profileEvidenceWritten{ false };
#endif
        // Profile receipts only: when this scan started and first drew a chart.
        int64_t m_profileStartCounter{ 0 };
        int64_t m_profileFirstChartCounter{ 0 };
        int64_t m_profileSnapshotArrivedCounter{ 0 };
        int64_t m_profileSnapshotAcceptedCounter{ 0 };
        size_t m_profileSnapshotBytes{ 0 };
        // Stages of the snapshot being applied, for the terminal receipt.
        std::vector<std::pair<wchar_t const*, int64_t>> m_profileMarks;
#ifdef DISKIT_PROFILE_DIAGNOSTICS
        std::wstring m_profileEvidence;
#endif
        std::wstring m_centerName;
        uint64_t m_centerBytes{ 0 };
        std::vector<IssueCount> m_issueCounts;
        std::optional<Capacity> m_capacity;
        std::optional<Capacity> m_presentedCapacity;
        bool m_capacityPresented{ false };
        AggregatePage m_aggregatePage;

        // Windows low-memory notification watched off the UI thread;
        // forwarded on it.
        struct MemoryPressureMonitor
        {
            HANDLE stop{ nullptr };
            HANDLE signal{ nullptr };
            std::thread thread;

            ~MemoryPressureMonitor()
            {
                if (stop) SetEvent(stop);
                if (thread.joinable()) thread.join();
                if (signal) CloseHandle(signal);
                if (stop) CloseHandle(stop);
            }
        };
        std::unique_ptr<MemoryPressureMonitor> m_memoryPressure;
        // Identifies the current monitor, so a replaced one's failure is dropped.
        uint64_t m_memoryPressureGeneration{ 0 };

        // Shared Treemap geometry and the native shapes painted from it.
        diskit::product::Treemap m_productTreemap;
        // Painted Treemap primitives: container fills and borders (indices
        // into the shared regions) and the measured text of placed labels.
        bool m_treemapDrawn{ false };
        std::vector<uint32_t> m_treemapFills;
        std::vector<uint32_t> m_treemapBorders;
        std::unordered_map<uint32_t, winrt::com_ptr<IDWriteTextLayout>> m_labelLayouts;
        // Measured label text by weight and text, kept for the labels of the
        // latest draw.
        struct MeasuredLabel
        {
            winrt::com_ptr<IDWriteTextLayout> layout;
            diskit::product::LabelSize size;
            // The latest draw that used it.
            uint64_t draw{ 0 };
        };
        // By weight (regular, semibold), then text.
        std::unordered_map<std::wstring, MeasuredLabel> m_measuredLabels[2];
        uint64_t m_labelDraw{ 0 };
        // A draw's measured items and their layouts, by item id.
        std::vector<std::pair<uint32_t, winrt::com_ptr<IDWriteTextLayout>>> m_measuredItems;
        DUProductSelectionOutline m_selectionOutline{};
        bool m_selectionOutlineDrawn{ false };

        // Tree pane: native nodes materialize only the shared pages for
        // expanded parents; the shared workspace owns every tree decision.
        struct TreePage
        {
            std::vector<diskit::workspace::TreeItem> rows;
            bool next{ false };
            bool later{ false };
            bool loading{ false };
            std::wstring error;
            // The shared core's localized reason for a failed page.
            std::wstring message;
        };
        struct TreeRowEntry
        {
            diskit::workspace::TreeItem item;
            bool pager{ false };
            bool outside{ false };
            uint32_t pagerParent{ 0 };
        };
        std::unique_ptr<diskit::workspace::TreeWorkspace> m_treeWorkspace;
        std::map<uint32_t, TreePage> m_treePages;
        std::vector<diskit::workspace::TreeItem> m_treePath;
        std::optional<diskit::workspace::TreeItem> m_treeRoot;
        std::optional<uint32_t> m_treeSelected;
        std::set<uint32_t> m_treeVisibleParents;
        // Node keys: retained IDs for rows, (parent | pager bit) for pagers.
        std::map<uint64_t, Microsoft::UI::Xaml::Controls::TreeViewNode> m_treeNodes;
        std::map<uint64_t, TreeRowEntry> m_treeEntries;
        Microsoft::UI::Xaml::Controls::ListView m_treeList{ nullptr };
        bool m_applyingTree{ false };
        bool m_treeRevealNeeded{ false };
        // A context reset (InvalidateTree) awaits the next rebuild.
        bool m_treeInvalidated{ false };
        bool m_treeScrollNeeded{ false };
        bool m_treeFetchScheduled{ false };
        bool m_treePointerPressed{ false };
        // The last invoked tree row's node key and tick, for pager double-clicks.
        uint64_t m_treeInvokedKey{ 0 };
        uint64_t m_treeInvokedAt{ 0 };
        // When a pager row last asked for a page.
        uint64_t m_treePagerAt{ 0 };
        // The Results row the list's last input pressed; none after a key.
        Microsoft::UI::Xaml::Controls::ListViewItem m_rankedPressedRow{ nullptr };
        // Whether that press found the row selected.
        bool m_rankedPressedSelected{ false };
        // The same for the File Types list.
        Microsoft::UI::Xaml::Controls::ListViewItem m_fileTypePressedRow{ nullptr };
        uint64_t m_treeRowsVersion{ 0 };
        double m_treePercentWidth{ 104.0 };
        double m_treeSizeWidth{ 88.0 };
        // The File Types rows' percentage, size and count column widths.
        std::array<double, 3> m_typeValueWidths{};
        // Their label column's least width: the start of the widest type.
        double m_typeNameWidth{ 0.0 };
        // Ranked Items' and Gathered Items' minimum heights and the right
        // column's minimum width (ApplyRightColumnSizes).
        double m_rankedMinHeight{ 0.0 };
        double m_gatheredMinHeight{ 0.0 };
        double m_rightColumnMinWidth{ 0.0 };
        // The chart card's least width as WindowNeed last measured it, which
        // the right column leaves the chart (ApplyRightColumnSizes).
        double m_chartCardMinWidth{ 0.0 };
        // The workspace rows' and the Treemap panes' needs (ApplyWorkspaceMinimums,
        // ApplyWorkspaceLayout).
        double m_upperMinHeight{ 0.0 };
        double m_chartMinHeight{ 0.0 };
        double m_treePaneMinWidth{ 0.0 };
        double m_typesPaneMinWidth{ 0.0 };
        // The window's applied minimum (physical pixels, outer size) and the
        // coalesced update.
        SIZE m_windowMinimum{};
        bool m_windowMinimumQueued{ false };
        std::wstring m_metricLabel;
        bool m_metricAllocated{ true };
        double m_upperFraction{ 0.45 };
        double m_treeFraction{ 0.70 };
        bool m_workspaceCompact{ false };
        bool m_workspacePreferencesDirty{ false };
        // The first layout save failure since the last save, or a saved layout
        // that could not be read, presented in the tree status line; empty
        // when the layout is saved.
        std::wstring m_workspacePreferenceError;
        // A save failure is the reported one, which replaces a load failure.
        bool m_workspaceSaveFailed{ false };

        // File Types emphasis: the rows as presented, lazily cached shell
        // presentation by type, and the match each map region was painted with.
        std::vector<diskit::workspace::TypeSummary::Row> m_workspaceTypeRows;
        std::wstring m_workspaceTypesPhase;
        std::wstring m_workspaceTypesMessage;
        // The File Types list is virtualized: its items are row positions, and
        // a row's content (and its shell icon) is filled only when the list
        // realizes a container for it. kWorkspaceTypesEmpty marks the message.
        static constexpr uint32_t kWorkspaceTypesEmpty = UINT32_MAX;
        winrt::Windows::Foundation::Collections::IObservableVector<winrt::Windows::Foundation::IInspectable>
            m_workspaceTypeItems{ nullptr };
        bool m_workspaceTypesMessageShown{ false };
        std::unordered_map<std::wstring,
            std::pair<Microsoft::UI::Xaml::Media::ImageSource, std::wstring>> m_typePresentation;
        // Type emphasis marks per leaf block: shade, partial or unknown
        // hatching (base layer) and match outlines (selection layer).
        enum class EmphasisMark : uint8_t { Shade, Hatch, DottedHatch, Outline };
        std::vector<std::pair<diskit::renderer::Rect, EmphasisMark>> m_emphasisMarks;
        std::map<uint32_t, std::wstring> m_paintedTypeMatches;
        std::optional<std::wstring> m_paintedEmphasis;
        bool m_applyingTypes{ false };

        // Treemap grouping as the snapshot presents it.
        bool m_treemapGrouped{ false };
        bool m_applyingGroup{ false };
        std::wstring m_groupType;
        int32_t m_groupPage{ 0 };
        int32_t m_groupPages{ 0 };
        // A type page's whole text and its position alone (empty while no type
        // page shows), one of which LayoutTreemapGroupBar shows.
        std::wstring m_groupPageText;
        std::wstring m_groupPagePosition;

        // Retained details for the hovered or focused tree row / map target.
        uint32_t m_chartDetailsNode{ UINT32_MAX };
        bool m_chartPointerPressed{ false };
        // The last press came from the primary button, touch or pen.
        bool m_primaryPress{ true };
        // Whether the Sunburst centre's last press was the second of a
        // double-click, and the tick of the first.
        bool m_centerRepeat{ false };
        uint64_t m_centerPressedAt{ 0 };
        Windows::Foundation::Point m_chartDetailsPoint{};
        // The tree when the callout shows a tree row's details; otherwise the
        // callout belongs to the chart.
        Microsoft::UI::Xaml::FrameworkElement m_calloutArea{ nullptr };
        // The tree row under the pointer, and the callout waiting to open.
        uint32_t m_treeHoverNode{ UINT32_MAX };
        Microsoft::UI::Dispatching::DispatcherQueueTimer m_hoverTimer{ nullptr };
        uint32_t m_hoverPendingNode{ UINT32_MAX };
        bool m_hoverPendingTree{ false };
        Windows::Foundation::Point m_hoverPendingPoint{};

        // Item actions for the selected retained item: the menu last shown.
        Microsoft::UI::Xaml::Controls::MenuFlyout m_itemMenu{ nullptr };
        uint32_t m_itemMenuNode{ UINT32_MAX };
        // Sunburst item actions, and Treemap's Smaller Objects groups.
        Microsoft::UI::Xaml::Controls::MenuFlyout m_chartMenu{ nullptr };
        uint32_t m_chartMenuNode{ UINT32_MAX };
        // The menu's group entry collapses the open group in Treemap.
        bool m_chartMenuCollapse{ false };
        bool m_chartMenuTypeGroup{ false };
        // Advanced by each request and by every change of the selection,
        // the folder in view, the list mode or the type page, so a reply to
        // an earlier one is not acted on.
        uint64_t m_chartInspection{ 0 };
        ShellAction m_inspectionAction{ ShellAction::Reveal };
        ShellAction m_workspaceInspectionAction{ ShellAction::Reveal };
        // The tree's request: the m_chartInspection it was made at and its
        // item, so a reply after any later change is not acted on.
        uint64_t m_workspaceInspection{ 0 };
        uint32_t m_workspaceInspectionNode{ UINT32_MAX };
        std::vector<std::pair<uint32_t, std::wstring>> m_breadcrumbs;
        std::optional<diskit::workspace::ItemActions> m_selectionActions;

        // Gathered Items: the shared collection, run and prompts as
        // the snapshot presents them. The shared session decides eligibility,
        // order and outcomes; the Windows adapter acts (MainWindowGather.cpp).
        struct GatheredEntry
        {
            uint32_t id{};
            std::wstring name;
            std::wstring parent;
            uint64_t bytes{};
            bool directory{};
            std::wstring status;
            std::wstring message;

            bool operator==(GatheredEntry const&) const = default;
        };
        void InitializeGathered();
        void UpdateGathered(diskit::json::Value const& snapshot, std::wstring const& state);
        void PresentGatheredRows();
        void PresentGatheredStatus();
        void ApplyGatheredRowEmphasis();
        void ApplyGatheredRowEmphasis(Microsoft::UI::Xaml::Controls::ListViewItem const& item, uint32_t id);
        void ShowGatheredPrompt(diskit::json::Value const& prompt);
        void RunGathered();
        bool GatheredPaneShown() const;
        // Gather Items mode or a held Ctrl key: a click gathers.
        bool GatherInput() const;
        // A gather click waits the double-click time, so a double-click still
        // activates; an explicit command (menu) toggles at once. The companion
        // toggles with it, and deselect clears the item's selection afterwards.
        void RequestGather(uint32_t node, uint32_t companion = UINT32_MAX, bool deselect = false);
        void FlushPendingGather();
        // A chart Gather click, given the selection before the click.
        void RequestChartGather(uint32_t node, std::string const& kind, bool synthetic, uint32_t selected,
                                bool deselect = true);
        void ToggleGathered(uint32_t node);
        // Also drops a pending DeselectAfterClick, which every caller supersedes.
        void CancelPendingGather(std::optional<uint32_t> node = std::nullopt);
        // A plain click on the selected Results or tree row: unselects it after
        // the double-click time, unless another press or key comes first, so
        // opening the row never shows it unselected.
        void DeselectAfterClick(uint32_t node);
        uint32_t GatherFlags(uint32_t node, std::string const& kind, bool synthetic) const;
        void PresentGatherMenuItem(
            Microsoft::UI::Xaml::Controls::MenuFlyoutItem const& item, uint32_t flags) const;
        Microsoft::UI::Xaml::Controls::MenuFlyoutItem MakeGatherMenuItem(
            std::wstring const& automationId, std::function<uint32_t()> node);
        std::optional<std::wstring> PickFolder(std::string_view titleKey);
        void ConfirmWindowClose();
        // A gathered region's fill: unchanged while gathered or included, black
        // once a run changed it, until the next scan.
        uint32_t GatheredRegionColor(uint32_t id, uint32_t color) const;
        std::vector<GatheredEntry> m_gatheredRows;
        std::unordered_set<uint32_t> m_gatheredCovered;
        std::unordered_set<uint32_t> m_gatheredOperated;
        std::wstring m_snapshotState{ L"idle" };
        bool m_gatherMode{ false };
        bool m_gatherRunning{ false };
        bool m_gatherCanRun{ false };
        uint64_t m_gatherCompleted{ 0 };
        uint64_t m_gatherTotal{ 0 };
        std::wstring m_gatherError;
        bool m_applyingGathered{ false };
        // The newest prompt shown, and the one still waiting for its answer.
        uint64_t m_gatherPrompt{ 0 };
        uint64_t m_gatherPromptPending{ 0 };
        std::string m_gatherChoice;
        Microsoft::UI::Xaml::Controls::ContentDialog m_gatherDialog{ nullptr };
        Microsoft::UI::Dispatching::DispatcherQueueTimer m_gatherClickTimer{ nullptr };
        Microsoft::UI::Dispatching::DispatcherQueueTimer m_deselectTimer{ nullptr };
        uint32_t m_deselectNode{ UINT32_MAX };
        uint32_t m_pendingGather{ UINT32_MAX };
        uint32_t m_pendingGatherCompanion{ UINT32_MAX };
        bool m_pendingGatherDeselect{ false };
        // The latest Gather-clicked item, until a plain chart click: a
        // selection it made never joins a later Gather click.
        uint32_t m_gatherClicked{ UINT32_MAX };
        bool m_gatherCancelRequested{ false };
        bool m_closeRequested{ false };
        bool m_closeAllowed{ false };
        Microsoft::UI::Dispatching::DispatcherQueueTimer m_closeTimer{ nullptr };

#ifdef DISKIT_WORKSPACE_BENCHMARK
        // Opt-in workspace benchmark build only (WorkspaceBenchmark.cpp):
        // drives production routes in-process and records settled timings.
    public:
        void ConfigureWorkspaceBenchmark(std::wstring const& output, std::wstring const& scanPath);

    private:
        winrt::fire_and_forget RunWorkspaceBenchmark();
        winrt::Windows::Foundation::IAsyncAction BenchmarkSettle(
            double start, std::function<bool()> done, std::wstring operation);
        // One timed phase of a sample: the action, then its own completion.
        struct BenchmarkPhase
        {
            std::wstring name;
            std::function<void(uint32_t)> act;
            std::function<bool(uint32_t)> done;
            // A scaled resize preview frame counts as presented.
            bool allowPreview{ false };
            // Untimed invariant check after each settled sample.
            std::function<void(uint32_t)> check;
        };
        winrt::Windows::Foundation::IAsyncAction BenchmarkMeasure(
            Windows::Data::Json::JsonArray metrics,
            std::vector<BenchmarkPhase> phases);
        std::wstring BenchmarkPending();
        Windows::Data::Json::JsonObject BenchmarkShape();
        std::wstring m_benchmarkOutput;
        std::wstring m_benchmarkScanPath;
        std::wstring m_benchmarkState;
        float m_benchmarkLayoutWidth{ 0 };
        float m_benchmarkLayoutHeight{ 0 };
        double m_benchmarkSettled{ 0 };
        double m_benchmarkFrame{ 0 };
        uint32_t m_benchmarkFrames{ 0 };
        bool m_benchmarkAllowPreview{ false };
#endif

    };
}

namespace winrt::DiskitWinApp::factory_implementation
{
    struct MainWindow : MainWindowT<MainWindow, implementation::MainWindow>
    {
    };
}
