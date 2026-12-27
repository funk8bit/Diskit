// Gathered Items: native WinUI presentation of the shared collection,
// run and prompts. The shared Swift session owns membership, eligibility,
// order, decisions and outcomes; the Windows adapter revalidates each item
// and acts through the handle that passed. This file translates
// native input into shared commands and presents the snapshot's `gathered`.
#include "pch.h"
#include "MainWindow.xaml.h"
#include "ProductStrings.h"

#include <winrt/Microsoft.UI.Windowing.h>
#include <winrt/Windows.UI.Core.h>

using namespace winrt;
using namespace Microsoft::UI::Xaml;
using namespace Microsoft::UI::Xaml::Controls;
using namespace Microsoft::UI::Xaml::Media;

namespace
{
    constexpr uint32_t GatherAction = 2;
    constexpr uint32_t DirectlyGathered = 4;
    constexpr uint32_t IncludedByGathered = 8;

    std::wstring StatusLabel(std::wstring const& status)
    {
        if (status == L"succeeded") return ps::Text("item.status.succeeded");
        if (status == L"partial") return ps::Text("item.status.partial");
        if (status == L"skipped") return ps::Text("item.status.skipped");
        if (status == L"failed") return ps::Text("item.status.failed");
        if (status == L"cancelled") return ps::Text("item.status.cancelled");
        return status;
    }
}

namespace winrt::DiskitWinApp::implementation
{
    void MainWindow::InitializeGathered()
    {
        using Automation::AutomationProperties;
        GatherModeButton().Content(box_value(ps::Text("gathered.mode")));
        AutomationProperties::SetName(GatherModeButton(), ps::Text("gathered.mode"));
        AutomationProperties::SetHelpText(GatherModeButton(), ps::Text("gathered.mode.help"));
        ToolTipService::SetToolTip(GatherModeButton(), box_value(ps::Text("gathered.mode.help")));
        GatheredTitleText().Text(ps::Text("gathered.title"));
        GatheredClearButton().Content(box_value(ps::Text("gathered.clear")));
        AutomationProperties::SetName(GatheredClearButton(), ps::Text("gathered.clear"));
        AutomationProperties::SetName(GatheredList(), ps::Text("gathered.title"));
        AutomationProperties::SetName(GatheredProgress(), ps::Text("gathered.progress.accessible"));
        AutomationProperties::SetName(GatheredActionSelector(), ps::Text("gathered.action.accessible"));
        // The picker shows the chosen label itself, so each item keeps its
        // name when its label is shown there.
        GatheredMoveText().Text(ps::Text("gathered.move"));
        GatheredRecycleText().Text(ps::Text("gathered.recycle"));
        GatheredDeleteText().Text(ps::Text("gathered.delete"));
        AutomationProperties::SetName(GatheredMoveItem(), ps::Text("gathered.move"));
        AutomationProperties::SetName(GatheredRecycleItem(), ps::Text("gathered.recycle"));
        AutomationProperties::SetName(GatheredDeleteItem(), ps::Text("gathered.delete"));
        GatheredRunButton().Content(box_value(ps::Text("gathered.run")));
        AutomationProperties::SetName(GatheredRunButton(), ps::Text("gathered.run"));
        AutomationProperties::SetHelpText(GatheredRunButton(), ps::Text("gathered.run.help"));
        ToolTipService::SetToolTip(GatheredRunButton(), box_value(ps::Text("gathered.run.help")));
        GatheredCancelButton().Content(box_value(ps::Text("gathered.cancel")));
        AutomationProperties::SetName(GatheredCancelButton(), ps::Text("gathered.cancel"));

        Input::KeyboardAccelerator accelerator;
        accelerator.Key(winrt::Windows::System::VirtualKey::G);
        accelerator.Modifiers(winrt::Windows::System::VirtualKeyModifiers::Control |
            winrt::Windows::System::VirtualKeyModifiers::Shift);
        GatherModeButton().KeyboardAccelerators().Append(accelerator);
        auto mode = [this](bool enabled) {
            if (m_applyingGathered || !m_session) return;
            if (!enabled) CancelPendingGather();
            du_frontend_gather_mode(m_session, enabled);
        };
        GatherModeButton().Checked([mode](auto&&, auto&&) { mode(true); });
        GatherModeButton().Unchecked([mode](auto&&, auto&&) { mode(false); });
        GatheredClearButton().Click([this](auto&&, auto&&) {
            if (!m_session) return;
            CancelPendingGather();
            du_frontend_gather_clear(m_session);
        });
        GatheredRunButton().Click([this](auto&&, auto&&) { RunGathered(); });
        GatheredCancelButton().Click([this](auto&&, auto&&) {
            if (!m_session) return;
            m_gatherCancelRequested = true;
            du_frontend_gather_cancel(m_session);
            PresentGatheredStatus();
        });
        GatheredList().KeyDown([this](auto&&, Input::KeyRoutedEventArgs const& args) {
            if (args.Key() != winrt::Windows::System::VirtualKey::Delete || m_gatherRunning || !m_session) return;
            int32_t index = GatheredList().SelectedIndex();
            if (index < 0 || static_cast<size_t>(index) >= m_gatheredRows.size()) return;
            uint32_t node = m_gatheredRows[static_cast<size_t>(index)].id;
            CancelPendingGather(node);
            du_frontend_gather_remove(m_session, node);
            args.Handled(true);
        });

        m_gatherClickTimer = DispatcherQueue().CreateTimer();
        m_gatherClickTimer.IsRepeating(false);
        m_gatherClickTimer.Interval(std::chrono::milliseconds(GetDoubleClickTime()));
        m_gatherClickTimer.Tick([this](auto&&, auto&&) { FlushPendingGather(); });
        m_deselectTimer = DispatcherQueue().CreateTimer();
        m_deselectTimer.IsRepeating(false);
        m_deselectTimer.Interval(std::chrono::milliseconds(GetDoubleClickTime()));
        m_deselectTimer.Tick([this](auto&&, auto&&) {
            if (m_selectedNode == m_deselectNode) ClearRankedSelection();
        });

        // Closing during Move, Recycle Bin or Delete cancels once and waits
        // until the shared run, including staging cleanup, is idle.
        m_closeTimer = DispatcherQueue().CreateTimer();
        m_closeTimer.Interval(std::chrono::milliseconds(50));
        m_closeTimer.Tick([this](auto&&, auto&&) {
            if (m_session && du_frontend_gather_running(m_session)) return;
            m_closeTimer.Stop();
            m_closeAllowed = true;
            Close();
        });
        AppWindow().Closing([this](auto&&, Microsoft::UI::Windowing::AppWindowClosingEventArgs const& args) {
            if (m_closeAllowed || !m_session || !du_frontend_gather_running(m_session)) return;
            args.Cancel(true);
            ConfirmWindowClose();
        });
    }

    void MainWindow::ConfirmWindowClose()
    {
        if (std::exchange(m_closeRequested, true)) return;
        CancelPendingGather();
        m_gatherCancelRequested = true;
        m_gatherPromptPending = 0;
        if (m_gatherDialog) m_gatherDialog.Hide();
        du_frontend_gather_cancel(m_session);
        PresentGatheredStatus();
        m_closeTimer.Start();
    }

    bool MainWindow::GatheredPaneShown() const
    {
        return !m_gatheredRows.empty();
    }

    bool MainWindow::GatherInput() const
    {
        if (m_gatherMode) return true;
        auto control = Microsoft::UI::Input::InputKeyboardSource::GetKeyStateForCurrentThread(
            winrt::Windows::System::VirtualKey::Control);
        return (control & winrt::Windows::UI::Core::CoreVirtualKeyStates::Down) ==
            winrt::Windows::UI::Core::CoreVirtualKeyStates::Down || (GetKeyState(VK_CONTROL) & 0x8000) != 0;
    }

    void MainWindow::RequestGather(uint32_t node, uint32_t companion, bool deselect)
    {
        if (!m_session || m_gatherRunning || node == UINT32_MAX) return;
        // A second click on the same item within the interval is a
        // double-click, which activates instead.
        if (m_pendingGather == node)
        {
            CancelPendingGather();
            return;
        }
        FlushPendingGather();
        m_pendingGather = node;
        m_pendingGatherCompanion = companion;
        m_pendingGatherDeselect = deselect;
        m_gatherClicked = node;
        m_gatherClickTimer.Stop();
        m_gatherClickTimer.Start();
    }

    void MainWindow::FlushPendingGather()
    {
        uint32_t node = std::exchange(m_pendingGather, UINT32_MAX);
        uint32_t companion = std::exchange(m_pendingGatherCompanion, UINT32_MAX);
        bool deselect = std::exchange(m_pendingGatherDeselect, false);
        if (node == UINT32_MAX || !m_session) return;
        if (companion != UINT32_MAX) du_frontend_gather_toggle_preserving_selection(m_session, companion);
        du_frontend_gather_toggle_preserving_selection(m_session, node);
        // An item a Gather click removes leaves no selection look behind.
        if (deselect && m_selectedNode == node) ClearRankedSelection();
    }

    // A chart Gather click that adds the item gathers a gatherable, ungathered
    // selection with it; one that removes the item deselects it,
    // unless `deselect` is off, as for the tree's.
    void MainWindow::RequestChartGather(uint32_t node, std::string const& kind, bool synthetic, uint32_t selected,
                                        bool deselect)
    {
        uint32_t flags = GatherFlags(node, kind, synthetic);
        bool removes = (flags & DirectlyGathered) != 0;
        bool adds = !removes && (flags & GatherAction) != 0;
        uint32_t companion = UINT32_MAX;
        // A selection the latest Gather click made is already on its way in
        // or out, so it never joins.
        if (adds && selected != node && selected != m_gatherClicked && selected != m_pendingGather)
        {
            std::optional<std::pair<std::string, bool>> found;
            for (auto const& item : m_visualizationItems)
            {
                if (item.id != selected) continue;
                found.emplace(to_string(hstring(item.kind)), item.aggregate || item.kind == L"fileTypeGroup");
                break;
            }
            for (auto const& row : m_rankedRows)
            {
                if (found || row.id != selected) continue;
                found.emplace(row.kindKey, row.aggregate);
            }
            auto tree = m_treeEntries.find(selected);
            if (!found && tree != m_treeEntries.end() && !tree->second.pager)
            {
                found.emplace(to_string(hstring(tree->second.item.kind)), false);
            }
            // simplified: the selection's kind comes from the drawn chart, the
            // Results rows or the tree's realized entries; a selection in none
            // of them does not join. Look it up with
            // du_frontend_tree_item_actions if needed.
            uint32_t own = found ? GatherFlags(selected, found->first, found->second) : 0;
            if ((own & GatherAction) != 0 && (own & DirectlyGathered) == 0) companion = selected;
        }
        RequestGather(node, companion, removes && deselect);
    }

    void MainWindow::ToggleGathered(uint32_t node)
    {
        if (!m_session || node == UINT32_MAX) return;
        CancelPendingGather(node);
        du_frontend_gather_toggle(m_session, node);
    }

    void MainWindow::DeselectAfterClick(uint32_t node)
    {
        m_deselectNode = node;
        m_deselectTimer.Stop();
        m_deselectTimer.Start();
    }

    void MainWindow::CancelPendingGather(std::optional<uint32_t> node)
    {
        if (m_deselectTimer) m_deselectTimer.Stop();
        if (m_pendingGather == UINT32_MAX || (node && *node != m_pendingGather)) return;
        m_pendingGather = UINT32_MAX;
        m_pendingGatherCompanion = UINT32_MAX;
        m_pendingGatherDeselect = false;
        if (m_gatherClickTimer) m_gatherClickTimer.Stop();
    }

    uint32_t MainWindow::GatherFlags(uint32_t node, std::string const& kind, bool synthetic) const
    {
        bool direct = std::any_of(m_gatheredRows.begin(), m_gatheredRows.end(),
            [node](auto const& row) { return row.id == node; });
        return du_frontend_item_actions_with_coverage(node, kind.c_str(), synthetic, m_gatherRunning,
            direct, m_gatheredCovered.contains(node));
    }

    void MainWindow::PresentGatherMenuItem(MenuFlyoutItem const& item, uint32_t flags) const
    {
        bool direct = (flags & DirectlyGathered) != 0;
        bool included = (flags & IncludedByGathered) != 0;
        item.Text(ps::Text(direct ? "gathered.remove" : included ? "gathered.included" : "gathered.add"));
        // The shared core refuses any toggle during a run, Remove included.
        item.IsEnabled((direct && !m_gatherRunning) || (flags & GatherAction) != 0);
    }

    MenuFlyoutItem MainWindow::MakeGatherMenuItem(std::wstring const& automationId, std::function<uint32_t()> node)
    {
        MenuFlyoutItem item;
        item.Text(ps::Text("gathered.add"));
        Automation::AutomationProperties::SetAutomationId(item, automationId);
        item.Click([this, node = std::move(node)](auto&&, auto&&) { ToggleGathered(node()); });
        return item;
    }

    void MainWindow::UpdateGathered(diskit::json::Value const& root, std::wstring const& state)
    {
        m_snapshotState = state;
        auto gathered = root["gathered"];
        std::vector<GatheredEntry> rows;
        for (auto entry : gathered["items"])
        {
            // The shared core joins the folders with '/'; the location shows
            // '\'.
            auto parent = entry["relativeParentPath"].String();
            std::replace(parent.begin(), parent.end(), L'/', L'\\');
            rows.push_back(GatheredEntry{
                SnapshotInteger<uint32_t>(entry["id"], "gathered.items.id"),
                entry["name"].String(),
                std::move(parent),
                SnapshotInteger<uint64_t>(entry["bytes"], "gathered.items.bytes"),
                entry["directory"].Boolean(),
                entry["status"].String(),
                ps::Message(entry["localizedMessage"], ps::Text("notice.action-failed")) });
        }
        std::unordered_set<uint32_t> covered;
        for (auto id : gathered["covered"]) covered.insert(SnapshotInteger<uint32_t>(id, "gathered.covered"));
        std::unordered_set<uint32_t> operated;
        for (auto id : gathered["operated"]) operated.insert(SnapshotInteger<uint32_t>(id, "gathered.operated"));

        bool wasShown = GatheredPaneShown();
        bool rowsChanged = rows != m_gatheredRows;
        bool emphasisChanged = covered != m_gatheredCovered || operated != m_gatheredOperated;
        bool wasRunning = m_gatherRunning;
        m_gatheredRows = std::move(rows);
        m_gatheredCovered = std::move(covered);
        m_gatheredOperated = std::move(operated);
        m_gatherMode = gathered["mode"].Boolean();
        m_gatherRunning = gathered["running"].Boolean();
        m_gatherCanRun = gathered["canRun"].Boolean() && (state == L"complete" || state == L"stale");
        m_gatherCompleted = SnapshotInteger<uint64_t>(gathered["completed"], "gathered.completed");
        m_gatherTotal = SnapshotInteger<uint64_t>(gathered["total"], "gathered.total");
        m_gatherError = ps::Message(gathered["errorMessage"], {});
        if (!m_gatherRunning) m_gatherCancelRequested = false;

        m_applyingGathered = true;
        GatherModeButton().IsChecked(m_gatherMode);
        m_applyingGathered = false;
        // Enabled once a scan shows results, not on the overview or in a run
        // (D19 decision).
        bool results = state != L"idle" && !m_showingOverview;
        GatherModeButton().IsEnabled(results && !m_gatherRunning);
        Automation::AutomationProperties::SetName(GatherModeButton(),
            ps::Text(m_gatherMode ? "gathered.stop-mode" : "gathered.mode"));
        // A run freezes the scan it acts on.
        if (m_gatherRunning)
        {
            SetCommandEnabled(RescanButton(), false);
            SetCommandEnabled(ScanButton(), false);
        }
        else if (wasRunning)
        {
            ScanButton().IsEnabled(true);
        }
        // The pane leaves with its last row.
        if (!GatheredPaneShown()) PassFocusToChartButton(GatheredPane());
        if (rowsChanged) PresentGatheredRows();
        PresentGatheredStatus();
        // Outlines follow the rows, shading the coverage.
        if (emphasisChanged || rowsChanged)
        {
            PaintMap();
            ApplyGatheredRowEmphasis();
        }
        if (wasShown != GatheredPaneShown()) ApplyWorkspaceLayout();

        auto prompt = gathered["prompt"];
        if (prompt.IsObject())
        {
            ShowGatheredPrompt(prompt);
        }
        else if (m_gatherDialog)
        {
            // The run no longer waits for this answer.
            m_gatherPromptPending = 0;
            m_gatherDialog.Hide();
        }
    }

    void MainWindow::PresentGatheredRows()
    {
        uint32_t selected = UINT32_MAX;
        int32_t index = GatheredList().SelectedIndex();
        // Rows are rebuilt from the snapshot, which holds the latest values.
        if (index >= 0 && static_cast<uint32_t>(index) < GatheredList().Items().Size())
        {
            selected = unbox_value_or<uint32_t>(
                GatheredList().Items().GetAt(static_cast<uint32_t>(index)).as<ListViewItem>().Tag(), UINT32_MAX);
        }
        GatheredCountText().Text(ps::Count("items.count", m_gatheredRows.size()));
        auto captionStyle = RootLayout().Resources().Lookup(box_value(L"DynamicCaptionTextStyle")).as<Style>();
        std::vector<winrt::Windows::Foundation::IInspectable> items;
        int32_t restored = -1;
        for (auto const& row : m_gatheredRows)
        {
            std::wstring location = row.parent.empty() ? ps::Text("gathered.top-level") : row.parent;
            std::wstring size = FormatBytes(row.bytes);
            std::wstring outcome = row.status.empty() ? std::wstring{}
                : ps::Format("gathered.outcome", { { L"status", StatusLabel(row.status) }, { L"message", row.message } });
            std::wstring summary = ps::Format("gathered.row", { { L"name", row.name }, { L"size", size }, { L"path", location } });
            if (!outcome.empty()) summary += L"\n" + outcome;

            ListViewItem item;
            item.Tag(box_value(row.id));
            item.HorizontalContentAlignment(HorizontalAlignment::Stretch);
            item.Padding(Thickness{ 6, 4, 4, 4 });
            Automation::AutomationProperties::SetName(item, hstring(summary));
            Automation::AutomationProperties::SetHelpText(item, ps::Kind(row.directory ? L"directory" : L"file"));
            ToolTipService::SetToolTip(item, box_value(hstring(summary)));

            Grid content;
            content.ColumnSpacing(8);
            ColumnDefinition iconColumn;
            iconColumn.Width(GridLengthHelper::Auto());
            ColumnDefinition textColumn;
            textColumn.Width(GridLengthHelper::FromValueAndType(1, GridUnitType::Star));
            ColumnDefinition removeColumn;
            removeColumn.Width(GridLengthHelper::Auto());
            content.ColumnDefinitions().Append(iconColumn);
            content.ColumnDefinitions().Append(textColumn);
            content.ColumnDefinitions().Append(removeColumn);

            FontIcon icon;
            icon.Glyph(row.directory ? L"\xE8B7" : L"\xE8A5");
            icon.FontSize(16);
            icon.VerticalAlignment(VerticalAlignment::Center);
            content.Children().Append(icon);

            StackPanel labels;
            Grid::SetColumn(labels, 1);
            TextBlock nameLabel;
            nameLabel.Text(ps::Format("gathered.row-summary", { { L"name", row.name }, { L"size", size } }));
            nameLabel.TextTrimming(TextTrimming::CharacterEllipsis);
            labels.Children().Append(nameLabel);
            TextBlock detailLabel;
            detailLabel.Text(outcome.empty() ? location : location + L"\n" + outcome);
            detailLabel.Style(captionStyle);
            detailLabel.TextWrapping(TextWrapping::Wrap);
            detailLabel.MaxLines(3);
            detailLabel.TextTrimming(TextTrimming::CharacterEllipsis);
            labels.Children().Append(detailLabel);
            content.Children().Append(labels);

            Button remove;
            Grid::SetColumn(remove, 2);
            remove.VerticalAlignment(VerticalAlignment::Center);
            remove.Padding(Thickness{ 6, 4, 6, 4 });
            FontIcon removeIcon;
            removeIcon.Glyph(L"\xE711");
            removeIcon.FontSize(12);
            remove.Content(removeIcon);
            remove.IsEnabled(!m_gatherRunning);
            Automation::AutomationProperties::SetAutomationId(remove, L"gathered.remove");
            Automation::AutomationProperties::SetName(remove, ps::Format("gathered.remove.accessible", { { L"name", row.name } }));
            ToolTipService::SetToolTip(remove, box_value(ps::Text("gathered.remove")));
            remove.Click([this, node = row.id](auto&&, auto&&) {
                if (!m_session || m_gatherRunning) return;
                CancelPendingGather(node);
                du_frontend_gather_remove(m_session, node);
            });
            content.Children().Append(remove);
            item.Content(content);
            if (row.id == selected) restored = static_cast<int32_t>(items.size());
            items.push_back(item);
        }
        // A focused row stays focused through the rebuild.
        ReplaceListRows(GatheredList(), items, restored);
        if (restored >= 0) GatheredList().SelectedIndex(restored);
    }

    void MainWindow::PresentGatheredStatus()
    {
        std::wstring status;
        if (m_gatherError.empty())
        {
            if (m_gatherRunning)
            {
                status = m_gatherCancelRequested ? ps::Text("status.cancelling")
                    : ps::Format("gathered.processing", {
                        { L"completed", ps::FormatInteger(m_gatherCompleted) },
                        { L"total", ps::FormatInteger(m_gatherTotal) } });
            }
            else if (m_snapshotState == L"stale")
            {
                status = ps::Text("gathered.stale");
            }
            else if (m_snapshotState != L"complete")
            {
                status = ps::Text("gathered.requires-completion");
            }
        }
        GatheredStatusText().Text(status);
        GatheredStatusText().Visibility(status.empty() ? Visibility::Collapsed : Visibility::Visible);
        GatheredErrorText().Text(m_gatherError);
        GatheredErrorText().Visibility(m_gatherError.empty() ? Visibility::Collapsed : Visibility::Visible);
        GatheredProgress().Visibility(m_gatherRunning && m_gatherTotal > 0 ? Visibility::Visible : Visibility::Collapsed);
        GatheredProgress().Value(m_gatherTotal == 0 ? 0.0
            : static_cast<double>(m_gatherCompleted) / static_cast<double>(m_gatherTotal));
        GatheredRunButton().IsEnabled(m_gatherCanRun && !m_gatherRunning && !m_closeRequested);
        GatheredClearButton().IsEnabled(!m_gatherRunning);
        // Each row's Remove (the third child PresentGatheredRows builds) follows
        // the run state in place, since a run change alone rebuilds no row.
        for (auto const& entry : GatheredList().Items())
        {
            auto item = entry.try_as<ListViewItem>();
            auto content = item ? item.Content().try_as<Grid>() : nullptr;
            if (!content || content.Children().Size() < 3) continue;
            if (auto remove = content.Children().GetAt(2).try_as<Button>()) remove.IsEnabled(!m_gatherRunning);
        }
        GatheredActionSelector().IsEnabled(!m_gatherRunning);
        GatheredCancelButton().Visibility(m_gatherRunning ? Visibility::Visible : Visibility::Collapsed);
        GatheredCancelButton().IsEnabled(!m_gatherCancelRequested);
    }

    void MainWindow::ApplyGatheredRowEmphasis()
    {
        auto items = RankedList().Items();
        for (uint32_t index = 0; index < items.Size() && index < m_rankedRows.size(); ++index)
        {
            if (auto item = items.GetAt(index).try_as<ListViewItem>())
            {
                ApplyGatheredRowEmphasis(item, m_rankedRows[index].id);
            }
        }
    }

    void MainWindow::ApplyGatheredRowEmphasis(ListViewItem const& item, uint32_t id)
    {
        // Ranked rows inside a gathered folder are included, not separate
        // targets; rows the run changed are marked as operated.
        bool covered = m_gatheredCovered.contains(id);
        bool operated = m_gatheredOperated.contains(id);
        auto resource = [](wchar_t const* key) {
            return Application::Current().Resources().TryLookup(box_value(key)).try_as<Brush>();
        };
        auto fill = operated ? resource(L"SystemFillColorNeutralBackgroundBrush")
            : covered ? resource(L"SystemFillColorSuccessBackgroundBrush")
            : nullptr;
        // The row's presenter draws Background only at rest: a selected row
        // shows the presenter's own brush instead. It also reads a new
        // Background only at its next visual state or when a selected brush
        // changes (microsoft-ui-xaml#6635). So a tinted row takes the tint as
        // its selected and pointer-over brushes too, and
        // gives them back with it. A row not laid out yet has no presenter;
        // its Loaded applies this again.
        auto presenter = VisualTreeHelper::GetChildrenCount(item) > 0
            ? VisualTreeHelper::GetChild(item, 0).try_as<Primitives::ListViewItemPresenter>() : nullptr;
        bool wasTinted = presenter && presenter.SelectedBackground() == item.Background();
        if (fill)
        {
            item.Background(fill);
        }
        else
        {
            item.ClearValue(Control::BackgroundProperty());
        }
        // High contrast keeps its own selected colours, which the selected text needs.
        if (presenter && fill && !operated && !winrt::Windows::UI::ViewManagement::AccessibilitySettings().HighContrast())
        {
            presenter.SelectedBackground(fill);
            presenter.SelectedPointerOverBackground(fill);
            presenter.PointerOverBackground(fill);
        }
        else if (wasTinted)
        {
            // simplified: these replace the template's theme references, so a row
            // that was tinted keeps this theme's grey through a theme change until
            // the list is rebuilt. If that shows, give the row its template anew.
            presenter.SelectedBackground(resource(L"ListViewItemBackgroundSelected"));
            presenter.SelectedPointerOverBackground(resource(L"ListViewItemBackgroundSelectedPointerOver"));
            presenter.PointerOverBackground(resource(L"ListViewItemBackgroundPointerOver"));
        }
        // A rebuilt row of the hovered item is linked again with the rest.
        bool linked = !TreemapActive() && m_rankedHoverPainted && ChartNode(id) == m_hoveredNode;
        if (auto content = item.Content().try_as<Grid>()) PaintLinkedRow(content, linked);
        Automation::AutomationProperties::SetItemStatus(item, RankedRowStatus(id, linked));
    }

    // A Results row's item status names its Gather state and its link to the
    // chart, whichever of them hold.
    hstring MainWindow::RankedRowStatus(uint32_t id, bool linked) const
    {
        std::wstring link = linked ? ps::Text("chart.linked-status") : std::wstring{};
        if (!m_gatheredCovered.contains(id)) return hstring(link);
        std::wstring mark = ps::Text(std::any_of(m_gatheredRows.begin(), m_gatheredRows.end(),
            [id](auto const& row) { return row.id == id; }) ? "gathered.item-status" : "gathered.included");
        return hstring(linked ? ps::Format("list.join-bullet", { { L"first", mark }, { L"second", link } }) : mark);
    }

    uint32_t MainWindow::GatheredRegionColor(uint32_t id, uint32_t color) const
    {
        return m_gatheredOperated.contains(id) ? 0xff000000 : color;
    }

    void MainWindow::ShowGatheredPrompt(diskit::json::Value const& prompt)
    {
        uint64_t id = SnapshotInteger<uint64_t>(prompt["id"], "gathered.prompt.id");
        if (id == 0 || id == m_gatherPrompt || m_closeRequested) return;
        m_gatherPrompt = id;
        m_gatherPromptPending = id;
        if (m_gatherDialog) m_gatherDialog.Hide();
        CancelPendingGather();
        bool remove = prompt["kind"].Equals("delete");
        bool directory = prompt["directory"].Boolean();
        bool replaceable = prompt["replacementAllowed"].Boolean();
        std::wstring name = prompt["name"].String();

        ContentDialog dialog;
        dialog.XamlRoot(Content().XamlRoot());
        dialog.FlowDirection(RootLayout().FlowDirection());
        dialog.Language(RootLayout().Language());
        dialog.Title(box_value(ps::Text(remove ? "gathered.confirm-delete.title" : "gathered.collision.title")));
        dialog.CloseButtonText(ps::Text("action.cancel"));
        dialog.DefaultButton(ContentDialogButton::Close);
        Automation::AutomationProperties::SetAutomationId(dialog, L"gathered.prompt");

        StackPanel body;
        body.Spacing(12);
        TextBlock message;
        message.TextWrapping(TextWrapping::Wrap);
        std::wstring text = ps::Format(remove ? "gathered.confirm-delete.body" : "gathered.collision.body", { { L"name", name } });
        if (remove && directory) text += ps::Text("gathered.confirm-delete.directory");
        if (!remove && !replaceable) text += ps::Text("gathered.collision.no-replace");
        message.Text(text);
        Automation::AutomationProperties::SetAutomationId(message, L"gathered.prompt.message");
        body.Children().Append(message);
        CheckBox applyAll;
        applyAll.Content(box_value(ps::Text("gathered.apply-all")));
        Automation::AutomationProperties::SetAutomationId(applyAll, L"gathered.prompt.apply-all");
        body.Children().Append(applyAll);
        StackPanel choices;
        choices.Orientation(Orientation::Horizontal);
        choices.Spacing(8);
        // Plain buttons: only the default, Cancel, is accented.
        auto choice = [this, &choices, dialog](std::string_view key, char const* value, wchar_t const* automationId,
                                               bool enabled) {
            Button button;
            button.Content(box_value(ps::Text(key)));
            button.IsEnabled(enabled);
            Automation::AutomationProperties::SetAutomationId(button, automationId);
            button.Click([this, dialog, value = std::string(value)](auto&&, auto&&) {
                m_gatherChoice = value;
                dialog.Hide();
            });
            choices.Children().Append(button);
        };
        if (remove)
        {
            choice("action.delete", "delete", L"gathered.prompt.delete", true);
        }
        else
        {
            choice("action.replace", "replace", L"gathered.prompt.replace", replaceable);
            choice("action.keep-both", "keepBoth", L"gathered.prompt.keep-both", true);
        }
        choice("action.skip", "skip", L"gathered.prompt.skip", true);
        body.Children().Append(choices);
        dialog.Content(body);

        m_gatherChoice.clear();
        m_gatherDialog = dialog;
        Windows::Foundation::IAsyncOperation<ContentDialogResult> shown{ nullptr };
        try
        {
            shown = dialog.ShowAsync();
        }
        catch (hresult_error const&)
        {
            // Another dialog is still closing; the next snapshot shows it.
            m_gatherDialog = nullptr;
            m_gatherPrompt = 0;
            return;
        }
        // The window can be gone by the time the dialog completes.
        shown.Completed([weak = get_weak(), id, applyAll, dialog](auto&&, auto&&) {
            auto window = weak.get();
            if (!window) return;
            window->DispatcherQueue().TryEnqueue([weak, id, applyAll, dialog] {
                auto window = weak.get();
                if (!window) return;
                bool current = window->m_gatherDialog == dialog;
                if (current) window->m_gatherDialog = nullptr;
                // A prompt the run no longer waits for, one replaced by a
                // newer prompt, or a released lifetime's dialog (its number can
                // recur) gets no answer.
                if (!current || !window->m_session || id != window->m_gatherPromptPending) return;
                window->m_gatherPromptPending = 0;
                std::string answer = window->m_gatherChoice.empty() ? "cancel" : std::exchange(window->m_gatherChoice, {});
                bool all = answer != "cancel" && applyAll.IsChecked() && applyAll.IsChecked().Value();
                du_frontend_gather_decide(window->m_session, id, answer.c_str(), all);
            });
        });
    }

    void MainWindow::RunGathered()
    {
        if (!m_session || !m_gatherCanRun || m_gatherRunning) return;
        // Run captures the visible collection; a click still waiting would
        // otherwise arrive as new input after the run starts.
        CancelPendingGather();
        int32_t index = GatheredActionSelector().SelectedIndex();
        char const* action = index == 2 ? "delete" : index == 1 ? "trash" : "move";
        if (index <= 0)
        {
            auto folder = PickFolder("gathered.destination.title");
            if (!folder) return;
            auto destination = PathUtf8(*folder);
            if (!destination)
            {
                m_gatherError = ps::Text("operation.invalid-name");
                PresentGatheredStatus();
                return;
            }
            du_frontend_gather_run(m_session, action, destination->c_str());
            return;
        }
        du_frontend_gather_run(m_session, action, nullptr);
    }

    std::optional<std::wstring> MainWindow::PickFolder(std::string_view titleKey)
    {
        // In the administrator window this dialog, and any shell extensions
        // it loads, run with administrator rights, as Scan Folder's does.
        if (m_choosingFolder) return std::nullopt;
        m_choosingFolder = true;
        std::optional<std::wstring> path;
        try
        {
            HWND owner{};
            auto nativeWindow = this->try_as<::IWindowNative>();
            if (!nativeWindow) throw hresult_no_interface();
            check_hresult(nativeWindow->get_WindowHandle(&owner));
            com_ptr<IFileOpenDialog> dialog;
            check_hresult(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(dialog.put())));
            DWORD options{};
            check_hresult(dialog->GetOptions(&options));
            check_hresult(dialog->SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM));
            auto title = ps::Text(titleKey);
            check_hresult(dialog->SetTitle(title.c_str()));
            HRESULT shown = dialog->Show(owner);
            if (shown != HRESULT_FROM_WIN32(ERROR_CANCELLED))
            {
                check_hresult(shown);
                com_ptr<IShellItem> item;
                check_hresult(dialog->GetResult(item.put()));
                PWSTR rawPath{};
                check_hresult(item->GetDisplayName(SIGDN_FILESYSPATH, &rawPath));
                path = rawPath;
                CoTaskMemFree(rawPath);
            }
        }
        catch (hresult_error const& error)
        {
            m_gatherError = ps::Format("error.details", {
                { L"message", ps::Text("notice.action-failed") },
                { L"detail", std::wstring(error.message()) } });
            PresentGatheredStatus();
            path.reset();
        }
        m_choosingFolder = false;
        return path;
    }
}
