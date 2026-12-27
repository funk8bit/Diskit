// Treemap workspace: native WinUI presentation of the shared File Types
// emphasis, File Type grouping, retained full-path details and item actions.
// Classification, coverage, grouping pages, action eligibility, details and
// identity validation come from the shared Swift core; this file translates
// native input into shared commands and presents what they return.
#include "pch.h"
#include "MainWindow.xaml.h"
#include "ProductStrings.h"

#include <cmath>
#include <cwchar>
#include <limits>

using namespace winrt;
using namespace winrt::Windows::Data::Json;
using namespace Microsoft::UI::Xaml;
using namespace Microsoft::UI::Xaml::Controls;
using namespace Microsoft::UI::Xaml::Controls::Primitives;
using namespace Microsoft::UI::Xaml::Media;
using diskit::workspace::Inspection;
using diskit::workspace::ItemActions;
using diskit::workspace::ItemDetails;

namespace
{
    constexpr uint32_t InspectAction = 1;

    std::wstring Percent(std::optional<double> const& fraction)
    {
        if (!fraction || !std::isfinite(*fraction)) return ps::Text("tree.unavailable");
        return ps::Printf("file-type.percentage", { *fraction * 100.0 });
    }

    std::wstring TypeLabel(std::wstring const& type)
    {
        return type.empty() || type == L"no type" ? ps::Text("file-type.no-extension") : L"." + type;
    }

    TreeViewItem ContainerFromSource(winrt::Windows::Foundation::IInspectable const& source)
    {
        for (auto element = source.try_as<DependencyObject>(); element; element = VisualTreeHelper::GetParent(element))
        {
            if (auto container = element.try_as<TreeViewItem>()) return container;
        }
        return nullptr;
    }
}

namespace winrt::DiskitWinApp::implementation
{
    void MainWindow::InitializeWorkspaceItems()
    {
        // File Types: native selection applies the shared emphasis; a repeated
        // row retains it. Clear and Escape send the explicit clear command.
        m_workspaceTypeItems = single_threaded_observable_vector<winrt::Windows::Foundation::IInspectable>();
        WorkspaceTypesList().ItemsSource(m_workspaceTypeItems);
        WorkspaceTypesList().ContainerContentChanging(
            [this](auto&&, ContainerContentChangingEventArgs const& args) {
                if (args.InRecycleQueue()) return;
                auto container = args.ItemContainer().try_as<ListViewItem>();
                if (!container) return;
                FillWorkspaceTypeRow(container, unbox_value_or<uint32_t>(args.Item(), kWorkspaceTypesEmpty));
                args.Handled(true);
            });
        WorkspaceTypesList().SelectionChanged([this](auto&&, auto&&) { SelectWorkspaceType(); });
        WorkspaceTypesList().KeyDown([this](auto&&, Input::KeyRoutedEventArgs const& args) {
            if (args.Key() != winrt::Windows::System::VirtualKey::Escape) return;
            if (m_treeWorkspace->Emphasize(std::nullopt)) args.Handled(true);
        });
        WorkspaceTypesClearButton().Click([this](auto&&, auto&&) {
            m_treeWorkspace->Emphasize(std::nullopt);
            // Clear becomes disabled; keep keyboard focus in the type list.
            WorkspaceTypesList().Focus(FocusState::Programmatic);
        });
        // The bridge has no file-type retry entry point. Re-enabling the
        // workspace, as re-entering Treemap does, is the shared route that
        // retries a failed summary (FileTypeState.setWorkspaceEnabled); the
        // tree reloads its retained expansion and selection with it.
        WorkspaceTypesRetryButton().Click([this](auto&&, auto&&) {
            auto const& types = m_treeWorkspace->Types();
            if (!types || types->phase != L"failed" || !m_treeWorkspace->Enabled()) return;
            m_treeWorkspace->SetEnabled(false);
            m_treeWorkspace->SetEnabled(true);
            // Retry collapses; keep keyboard focus in the File Types pane.
            WorkspaceTypesList().Focus(FocusState::Programmatic);
        });
        // Moving the pointer to File Types dismisses item details.
        WorkspaceTypesPane().PointerEntered([this](auto&&, auto&&) {
            HideTreeDetails();
            SetHoveredVisualizationNode(UINT32_MAX, false);
        });

        // Explicit Treemap grouping. The mode buttons react to Checked so UI
        // Automation Toggle works too; the active one cannot be unchecked.
        auto group = [this](bool types) {
            if (m_applyingGroup || !m_session) return;
            m_applyingGroup = true;
            TreemapGroupHierarchyButton().IsChecked(!types);
            TreemapGroupFileTypeButton().IsChecked(types);
            m_applyingGroup = false;
            SetHoveredVisualizationNode(UINT32_MAX, false);
            du_frontend_file_type_mode(m_session, types);
        };
        TreemapGroupHierarchyButton().Checked([group](auto&&, auto&&) { group(false); });
        TreemapGroupFileTypeButton().Checked([group](auto&&, auto&&) { group(true); });
        // Recheck from the buttons themselves, not the snapshot's mode: a second
        // click can arrive before the first click's snapshot.
        auto keep = [this](ToggleButton const& button, ToggleButton const& other) {
            if (m_applyingGroup || (other.IsChecked() && other.IsChecked().Value())) return;
            m_applyingGroup = true;
            button.IsChecked(true);
            m_applyingGroup = false;
        };
        TreemapGroupHierarchyButton().Unchecked([this, keep](auto&&, auto&&) { keep(TreemapGroupHierarchyButton(), TreemapGroupFileTypeButton()); });
        TreemapGroupFileTypeButton().Unchecked([this, keep](auto&&, auto&&) { keep(TreemapGroupFileTypeButton(), TreemapGroupHierarchyButton()); });
        TreemapGroupTypeSelector().SelectionChanged([this](auto&&, auto&&) {
            if (m_applyingGroup || !m_session) return;
            auto item = TreemapGroupTypeSelector().SelectedItem().try_as<ComboBoxItem>();
            if (!item) return;
            auto type = to_string(unbox_value_or<hstring>(item.Tag(), L""));
            du_frontend_file_type_group(m_session, type.c_str(), 0);
        });
        auto page = [this](int32_t delta) {
            if (!m_session || m_groupType.empty()) return;
            auto type = to_string(m_groupType);
            du_frontend_file_type_group(m_session, type.c_str(), m_groupPage + delta);
        };
        TreemapGroupPreviousButton().Click([page](auto&&, auto&&) { page(-1); });
        TreemapGroupNextButton().Click([page](auto&&, auto&&) { page(1); });
        // The mode buttons resize with the Windows text size; the bar's
        // minimum follows, keeping room for the type selector's own height.
        TreemapGroupHierarchyButton().SizeChanged([this](auto&&, auto&&) {
            auto selector = TreemapGroupTypeSelector();
            selector.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
            TreemapGroupBar().MinHeight(selector.DesiredSize().Height);
            // So do the map's labels; a draw that is settling reads the size itself.
            if (m_treemapDrawn && !m_settlingVisualization && MapLabelFontSize() != m_labelFontSize) DrawVisualization();
        });
        // Clear's size follows the Windows text size too, so its resize is when
        // the File Types rows' columns are measured again.
        WorkspaceTypesClearButton().SizeChanged([this](auto&&, auto&&) {
            if (m_workspaceTypeRows.empty() || !ApplyTypeColumnWidths()) return;
            PresentWorkspaceTypeRows(m_workspaceTypeRows, false);
            RequestWindowMinimum();
        });
        // The bar reflows when the chart card's width, a control's size or
        // visibility, or the page text changes.
        auto regroup = [this](auto&&...) { LayoutTreemapGroupBar(); };
        ChartCard().SizeChanged(regroup);
        for (auto const& panel : { Panel(TreemapGroupBar()), Panel(TreemapGroupPager()) })
        {
            for (auto const& child : panel.Children())
            {
                auto element = child.as<FrameworkElement>();
                element.SizeChanged(regroup);
                element.RegisterPropertyChangedCallback(UIElement::VisibilityProperty(), regroup);
            }
        }
        TreemapGroupPageText().RegisterPropertyChangedCallback(TextBlock::TextProperty(), regroup);

        // Item actions for retained tree and map items; ShowItemMenu and
        // ShowChartMenu build their menus.
        WorkspaceTree().ContextRequested([this](UIElement const&, Input::ContextRequestedEventArgs const& args) {
            auto container = ContainerFromSource(args.OriginalSource());
            auto node = container ? WorkspaceTree().NodeFromContainer(container) : nullptr;
            auto id = TreeNodeID(node);
            if (!id) return;
            args.Handled(true);
            winrt::Windows::Foundation::Point point{};
            std::optional<winrt::Windows::Foundation::Point> position;
            if (args.TryGetPosition(container, point)) position = point;
            ShowItemMenu(*id, container, position);
        });
        VisualizationCanvas().ContextRequested([this](UIElement const&, Input::ContextRequestedEventArgs const& args) {
            if (!TreemapActive() || !m_treeWorkspace->Enabled())
            {
                winrt::Windows::Foundation::Point point{};
                std::optional<winrt::Windows::Foundation::Point> position;
                uint32_t node = m_currentVisualizationNode;
                if (args.TryGetPosition(VisualizationCanvas(), point))
                {
                    position = point;
                    node = HitVisualization(point.X, point.Y);
                    // On an open type page the centre is that group.
                    if (node == UINT32_MAX) node = HitGroupedCentre(point.X, point.Y);
                }
                if (node == UINT32_MAX) return;
                args.Handled(true);
                ShowChartMenu(node, position);
                return;
            }
            winrt::Windows::Foundation::Point point{};
            std::optional<winrt::Windows::Foundation::Point> position;
            uint32_t node = m_currentVisualizationNode;
            if (args.TryGetPosition(VisualizationCanvas(), point))
            {
                position = point;
                node = HitVisualization(point.X, point.Y);
            }
            auto item = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
                [node](auto const& candidate) { return candidate.id == node; });
            if (item == m_visualizationItems.end()) return;
            // A Smaller Objects group takes the chart menu, with Expand or
            // Collapse, and so does every synthetic node of the
            // type-grouped chart, which has no retained filesystem identity:
            // a file-type group's menu opens or closes its page (D7 decision).
            if (item->aggregate)
            {
                args.Handled(true);
                ShowChartMenu(node, position);
                return;
            }
            args.Handled(true);
            ShowItemMenu(node, VisualizationCanvas(), position);
        });
        // A centre that goes to the parent folder takes the pointer from the
        // chart; on an open type page it still offers that group's menu.
        SunburstCenterButton().ContextRequested([this](UIElement const&, Input::ContextRequestedEventArgs const& args) {
            if (m_visualizationItems.empty() || !GroupedRoot(m_visualizationItems.front())) return;
            winrt::Windows::Foundation::Point point{};
            std::optional<winrt::Windows::Foundation::Point> position;
            if (args.TryGetPosition(VisualizationCanvas(), point)) position = point;
            args.Handled(true);
            ShowChartMenu(m_visualizationItems.front().id, position);
        });

        m_treeWorkspace->DetailsReady = [this](ItemDetails const& details) {
            if (details.node == m_chartDetailsNode &&
                VisualizationCallout().Visibility() == Visibility::Visible)
            {
                auto text = DetailsText(details);
                auto split = text.find(L'\n');
                CalloutPath().Text(text.substr(0, split));
                CalloutPath().Visibility(Visibility::Visible);
                std::wstring detail = split == std::wstring::npos ? L"" : text.substr(split + 1);
                // The item's kind leads its size (D14 decision).
                if (details.item)
                {
                    detail = ps::Format("list.join-bullet", {
                        { L"first", ps::Kind(details.item->kind) }, { L"second", detail } });
                }
                CalloutDetail().Text(detail);
                Automation::AutomationProperties::SetName(VisualizationCallout(),
                    hstring(std::wstring(CalloutName().Text().c_str()) + L"\n" + text));
                PlaceChartDetails(m_chartDetailsPoint.X, m_chartDetailsPoint.Y);
            }
        };
        m_treeWorkspace->ActionsReady = [this](ItemActions const& actions) {
            auto const& state = m_treeWorkspace->State();
            if (state && state->selected == actions.node)
            {
                m_selectionActions = actions;
                SetItemCommandsEnabled(WorkspaceSelectionInspectable());
            }
            if (actions.node == m_itemMenuNode && m_itemMenu && m_itemMenu.Items().Size() >= 5)
            {
                m_itemMenu.Items().GetAt(0).IsEnabled(actions.openView);
                m_itemMenu.Items().GetAt(1).IsEnabled((actions.flags & InspectAction) != 0);
                m_itemMenu.Items().GetAt(2).IsEnabled((actions.flags & InspectAction) != 0);
                PresentGatherMenuItem(m_itemMenu.Items().GetAt(4).as<MenuFlyoutItem>(), actions.flags);
            }
        };
        m_treeWorkspace->InspectionReady = [this](Inspection const& inspection) {
            AcceptWorkspaceInspection(inspection);
        };
    }

    void MainWindow::AcceptWorkspaceInspection(Inspection const& inspection)
    {
        // A later request, selection, folder in view, list mode, type page or
        // chart supersedes this one.
        if (m_workspaceInspection != m_chartInspection || inspection.node != m_workspaceInspectionNode) return;
        bool launched = HandOffInspection(m_workspaceInspectionAction, inspection.path);
        bool open = m_workspaceInspectionAction == ShellAction::Open;
        if (!inspection.path)
        {
            ShowInspectionFailure(TreeStatusText(), ps::Format(
                open ? "inspection.open-failed" : "inspection.reveal-failed", { { L"detail", inspection.error } }));
        }
        else if (!launched)
        {
            ShowInspectionFailure(TreeStatusText(), ShellFailureText(m_workspaceInspectionAction, *inspection.path));
        }
    }

    void MainWindow::UpdateWorkspaceTypes()
    {
        DISKIT_BENCHMARK_SPAN("types.update");
        auto list = WorkspaceTypesList();
        auto const& types = m_treeWorkspace->Types();
        std::wstring phase = types ? types->phase : L"";
        std::vector<diskit::workspace::TypeSummary::Row> rows;
        if (types && phase == L"ready") rows = types->rows;
        // Each other phase as the Results list presents it; rows from an
        // earlier scope or revision no longer describe this one, so they go.
        // An eligible inactive summary is requested at once, so it reads as
        // computing.
        std::wstring message;
        if (types && phase != L"ready" && phase != L"empty")
        {
            message = phase == L"computing" || phase == L"inactive" ? ps::Text("file-type.computing")
                : phase == L"stale" ? ps::Text("file-type.stale")
                : phase == L"failed" ? types->error
                : ps::Text("file-type.unavailable");
        }
        bool rebuild = phase != m_workspaceTypesPhase || rows != m_workspaceTypeRows ||
            message != m_workspaceTypesMessage;
        m_applyingTypes = true;
        if (rebuild)
        {
            m_workspaceTypesPhase = phase;
            m_workspaceTypesMessage = message;
            WorkspaceTypesRetryButton().Visibility(phase == L"failed" ? Visibility::Visible : Visibility::Collapsed);
            if (!types || !message.empty())
            {
                WorkspaceTypesScope().Text(message);
                m_workspaceTypeRows.clear();
                PresentWorkspaceTypeRows({}, false);
            }
            else
            {
                WorkspaceTypesScope().Text(ps::Printf("workspace.types-scope", {
                    FormatBytes(types->fileBytes),
                    FormatBytes(types->hierarchyBytes) }));
                m_workspaceTypeRows = rows;
                PresentWorkspaceTypeRows(rows, rows.empty());
            }
        }
        // Native selection presents the shared emphasis exactly.
        int32_t selected = -1;
        bool emphasized = types && phase == L"ready" && types->emphasized.has_value();
        for (size_t index = 0; emphasized && index < m_workspaceTypeRows.size(); ++index)
        {
            if (m_workspaceTypeRows[index].type == *types->emphasized) selected = static_cast<int32_t>(index);
        }
        if (list.SelectedIndex() != selected) list.SelectedIndex(selected);
        m_applyingTypes = false;
        WorkspaceTypesClearButton().IsEnabled(emphasized);
        WorkspaceTypesLegend().Visibility(emphasized ? Visibility::Visible : Visibility::Collapsed);
        ApplyTreemapTypeEmphasis();
        UpdateTreemapGroupControls();
    }

    void MainWindow::PresentWorkspaceTypeRows(
        std::vector<diskit::workspace::TypeSummary::Row> const& rows,
        bool empty)
    {
        // Positions are appended or removed only at the end, so the list keeps
        // its scroll position and realized rows across summaries.
        auto items = m_workspaceTypeItems;
        if (m_workspaceTypesMessageShown || empty)
        {
            items.Clear();
            m_workspaceTypesMessageShown = false;
        }
        if (empty)
        {
            items.Append(box_value(kWorkspaceTypesEmpty));
            m_workspaceTypesMessageShown = true;
            return;
        }
        // Wider columns refill the realized rows below and widen the
        // pane's need.
        if (ApplyTypeColumnWidths()) RequestWindowMinimum();
        while (items.Size() > rows.size()) items.RemoveAtEnd();
        uint32_t realizedEnd = items.Size();
        while (items.Size() < rows.size()) items.Append(box_value(items.Size()));
        // Rows that were already realized show the new summary now; the rest
        // are filled as the list realizes them.
        auto list = WorkspaceTypesList();
        if (auto panel = list.ItemsPanelRoot())
        {
            for (auto const& child : panel.Children())
            {
                auto container = child.try_as<ListViewItem>();
                if (!container) continue;
                int32_t index = list.IndexFromContainer(container);
                if (index >= 0 && static_cast<uint32_t>(index) < realizedEnd)
                {
                    FillWorkspaceTypeRow(container, static_cast<uint32_t>(index));
                }
            }
        }
    }

    bool MainWindow::ApplyTypeColumnWidths()
    {
        // The value columns fit the widest percentage and count the rows show
        // and the widest size the format gives, in the rows' font, which
        // follows the Windows text size (replacing 52, 70 and 56
        // DIPs). The label column keeps the start of the widest type, five
        // characters, so a usual extension shows whole, and the ellipsis of
        // the description trimmed after it.
        auto list = WorkspaceTypesList();
        TextBlock font;
        font.FontFamily(list.FontFamily());
        font.FontSize(list.FontSize());
        font.Language(list.Language());
        std::array<double, 3> widths{ MeasureText(font, WidestDigits(font, Percent(1.0))).Width, WidestSizeWidth(font), 0.0 };
        double name = 0;
        for (auto const& row : m_workspaceTypeRows)
        {
            widths[0] = (std::max)(widths[0], static_cast<double>(MeasureText(font, Percent(row.fraction)).Width));
            widths[2] = (std::max)(widths[2], static_cast<double>(MeasureText(font, ps::Count("workspace.files-count", row.count)).Width));
            name = (std::max)(name, static_cast<double>(MeasureText(font, std::wstring_view(TypeLabel(row.type)).substr(0, 5)).Width));
        }
        font.TextTrimming(TextTrimming::CharacterEllipsis);
        font.Text(hstring(std::wstring(2, L'x')));
        name += LeastWidth(font);
        if (widths == m_typeValueWidths && name == m_typeNameWidth) return false;
        m_typeValueWidths = widths;
        m_typeNameWidth = name;
        return true;
    }

    std::wstring MainWindow::WorkspaceTypeRowName(diskit::workspace::TypeSummary::Row const& row)
    {
        auto [icon, description] = TypePresentation(row.type);
        return ps::Format("workspace.type-row-accessible", {
            { L"type", TypeLabel(row.type) }, { L"description", description }, { L"percent", Percent(row.fraction) },
            { L"size", FormatBytes(row.bytes) },
            { L"count", ps::Count("workspace.files-count", row.count) } });
    }

    void MainWindow::FillWorkspaceTypeRow(ListViewItem const& container, uint32_t index)
    {
        // The row is the list's ItemTemplate root, a Grid that a recycled
        // container keeps. The item presenter draws only that root: a Grid set
        // as the container's Content was never drawn, behind the presenter's
        // own empty TextBlock.
        auto content = container.ContentTemplateRoot().try_as<Grid>();
        if (!content) return;
        if (unbox_value_or<hstring>(content.Tag(), L"") != L"diskit.type-row")
        {
            content.Tag(box_value(L"diskit.type-row"));
            content.ColumnSpacing(6);
            // The label and value columns take their measured widths below.
            for (auto width : { 10.0, 16.0, -1.0, 0.0, 0.0, 0.0 })
            {
                ColumnDefinition column;
                column.Width(width < 0
                    ? GridLengthHelper::FromValueAndType(1, GridUnitType::Star)
                    : GridLengthHelper::FromPixels(width));
                content.ColumnDefinitions().Append(column);
            }
            // The swatch identifies the common emphasis accent.
            Border swatch;
            swatch.Width(10);
            swatch.Height(10);
            swatch.CornerRadius(CornerRadius{ 2 });
            swatch.Background(ThemeBrushProbe().Background());
            swatch.VerticalAlignment(VerticalAlignment::Center);
            content.Children().Append(swatch);
            Image image;
            image.Width(16);
            image.Height(16);
            image.VerticalAlignment(VerticalAlignment::Center);
            Grid::SetColumn(image, 1);
            content.Children().Append(image);
            FontIcon glyph;
            glyph.Glyph(L"\xE7C3");
            glyph.FontSize(14);
            Grid::SetColumn(glyph, 1);
            content.Children().Append(glyph);
            for (int32_t column = 2; column < 6; ++column)
            {
                TextBlock block;
                block.VerticalAlignment(VerticalAlignment::Center);
                block.TextTrimming(TextTrimming::CharacterEllipsis);
                if (column > 2) block.HorizontalAlignment(HorizontalAlignment::Right);
                Grid::SetColumn(block, column);
                content.Children().Append(block);
            }
        }
        content.ColumnDefinitions().GetAt(2).MinWidth(m_typeNameWidth);
        for (uint32_t column = 0; column < m_typeValueWidths.size(); ++column)
        {
            content.ColumnDefinitions().GetAt(3 + column).Width(GridLengthHelper::FromPixels(m_typeValueWidths[column]));
        }
        auto children = content.Children();
        // The placeholder's text spans the row, without the swatch or an icon.
        bool placeholder = index == kWorkspaceTypesEmpty || index >= m_workspaceTypeRows.size();
        children.GetAt(0).Visibility(placeholder ? Visibility::Collapsed : Visibility::Visible);
        Grid::SetColumnSpan(children.GetAt(3).as<FrameworkElement>(), placeholder ? 4 : 1);
        if (placeholder)
        {
            container.IsEnabled(false);
            children.GetAt(1).Visibility(Visibility::Collapsed);
            children.GetAt(2).Visibility(Visibility::Collapsed);
            for (uint32_t text = 0; text < 4; ++text)
            {
                children.GetAt(3 + text).as<TextBlock>().Text(text == 0 ? hstring(ps::Text("file-type.empty")) : hstring());
            }
            ToolTipService::SetToolTip(container, nullptr);
            Automation::AutomationProperties::SetName(container, ps::Text("file-type.empty"));
            Automation::AutomationProperties::SetAutomationId(container, L"");
            return;
        }
        auto const& row = m_workspaceTypeRows[index];
        container.IsEnabled(true);
        container.HorizontalContentAlignment(HorizontalAlignment::Stretch);
        container.Padding(Thickness{ 6, 2, 8, 2 });
        container.MinHeight(30);
        auto [icon, description] = TypePresentation(row.type);
        auto image = children.GetAt(1).as<Image>();
        image.Source(icon);
        image.Visibility(icon ? Visibility::Visible : Visibility::Collapsed);
        children.GetAt(2).as<FontIcon>().Visibility(icon ? Visibility::Collapsed : Visibility::Visible);
        // A native tooltip gives the type's description (D14 decision).
        ToolTipService::SetToolTip(container, box_value(hstring(description)));
        std::array<std::wstring, 4> texts{
            ps::Format("file-type.label-description", { { L"type", TypeLabel(row.type) }, { L"description", description } }),
            Percent(row.fraction),
            FormatBytes(row.bytes),
            ps::Count("workspace.files-count", row.count) };
        for (uint32_t text = 0; text < texts.size(); ++text)
        {
            auto block = children.GetAt(3 + text).as<TextBlock>();
            if (block.Text() != texts[text]) block.Text(texts[text]);
        }
        Automation::AutomationProperties::SetAutomationId(container, hstring(L"treemap.type." + row.type));
        Automation::AutomationProperties::SetName(container, WorkspaceTypeRowName(row));
    }

    void MainWindow::SelectWorkspaceType()
    {
        if (m_applyingTypes) return;
        int32_t index = WorkspaceTypesList().SelectedIndex();
        // Deselection is never an implicit clear; only Clear/Escape clear.
        if (index < 0 || static_cast<size_t>(index) >= m_workspaceTypeRows.size())
        {
            UpdateWorkspaceTypes();
            return;
        }
        if (!m_treeWorkspace->Emphasize(m_workspaceTypeRows[static_cast<size_t>(index)].type))
        {
            UpdateWorkspaceTypes();
        }
    }

    void MainWindow::ApplyTreemapTypeEmphasis()
    {
        DISKIT_BENCHMARK_SPAN("types.emphasis");
        m_paintedTypeMatches.clear();
        m_paintedEmphasis.reset();
        bool painted = !m_emphasisMarks.empty();
        m_emphasisMarks.clear();
        if (!m_treemapDrawn)
        {
            if (painted)
            {
                PaintMapBase();
                PaintMapSelection();
            }
            return;
        }
        UpdateVisualizationAutomation();
        auto const& types = m_treeWorkspace->Types();
        if (TreemapActive() && types && types->phase == L"ready" && types->emphasized)
        {
            m_paintedEmphasis = types->emphasized;
            // The chart's paint metadata covers every presented item, including
            // the root, whose region is the whole map.
            for (auto const& item : m_visualizationItems)
            {
                if (auto found = types->regions.find(item.id); found != types->regions.end())
                {
                    m_paintedTypeMatches.insert_or_assign(item.id, found->second.match);
                }
            }
            // Restyle the cached geometry only; emphasis never rebuilds the layout.
            // Every leaf block takes its marks, at most two each: a 4,096-mark
            // cap left blocks past it unemphasized. The map already
            // paints a fill and a stroke per block, and the scanner presents at
            // most TreeStore.presentationItemLimit (10,000) items.
            for (auto const& region : m_productTreemap.Regions())
            {
                auto found = types->regions.find(region.id);
                if (found == types->regions.end()) continue;
                auto const& match = found->second.match;
                // Style leaf blocks only; containers keep their borders and outlines.
                // Partial and unknown blocks take two marks: a shade and a hatch.
                if (region.container) continue;
                if (region.bounds.width < 0.5f || region.bounds.height < 0.5f) continue;
                if (match == L"none" || match == L"partial" || match == L"unknown")
                {
                    m_emphasisMarks.emplace_back(region.bounds, EmphasisMark::Shade);
                }
                if (match == L"match")
                {
                    m_emphasisMarks.emplace_back(region.bounds, EmphasisMark::Outline);
                }
                else if (match == L"partial" || match == L"unknown")
                {
                    m_emphasisMarks.emplace_back(region.bounds,
                        match == L"unknown" ? EmphasisMark::DottedHatch : EmphasisMark::Hatch);
                }
            }
        }
        if (painted || !m_emphasisMarks.empty())
        {
            PaintMapBase();
            PaintMapSelection();
        }
    }

    std::wstring MainWindow::TypeMatchText(uint32_t id) const
    {
        auto const& types = m_treeWorkspace->Types();
        if (!TreemapActive() || !types || !types->emphasized) return {};
        auto found = types->regions.find(id);
        if (found == types->regions.end()) return {};
        auto const& region = found->second;
        std::wstring matching = FormatBytes(region.matchingBytes);
        std::wstring total = FormatBytes(region.fileBytes);
        if (region.match == L"match")
        {
            return ps::Format("workspace.type-match", { { L"matching", matching }, { L"total", total } });
        }
        if (region.match == L"partial")
        {
            return ps::Format("workspace.type-partial", { { L"matching", matching }, { L"total", total } });
        }
        if (region.match == L"none") return ps::Text("workspace.type-none");
        if (region.match == L"unknown") return ps::Text("workspace.type-unknown");
        return {};
    }

    void MainWindow::UpdateTreemapGrouping(diskit::json::Value const& snapshot)
    {
        m_treemapGrouped = snapshot["listMode"].Equals("fileType");
        m_groupType.clear();
        m_groupPage = 0;
        m_groupPages = 0;
        if (auto graph = snapshot["fileTypeGraph"]; graph.IsObject())
        {
            m_groupType = graph["selectedType"].String();
            m_groupPage = SnapshotInteger<int32_t>(graph["page"], "fileTypeGraph.page");
            m_groupPages = SnapshotInteger<int32_t>(graph["pages"], "fileTypeGraph.pages");
        }
        UpdateTreemapGroupControls();
    }

    void MainWindow::UpdateTreemapGroupControls()
    {
        m_applyingGroup = true;
        TreemapGroupHierarchyButton().IsChecked(!m_treemapGrouped);
        TreemapGroupFileTypeButton().IsChecked(m_treemapGrouped);
        // Type pages: All types plus every type in the shared summary, the
        // workspace's in Treemap and the Results File Types' in Sunburst.
        auto selector = TreemapGroupTypeSelector();
        // Like the File Types rows, the type pages follow the presented
        // summary and change in place.
        std::vector<std::wstring> keys{ L"" };
        if (TreemapActive()) for (auto const& row : m_workspaceTypeRows) keys.push_back(row.type);
        else for (auto const& row : m_fileTypeRows) keys.push_back(row.type);
        auto entries = selector.Items();
        // WinUI refuses removing the selected entry (E_INVALIDARG, an app
        // crash from a handler), as when a type page's chart switch empties
        // the summary; All types, which always stays, holds the selection
        // until the page is selected again below.
        if (selector.SelectedIndex() >= static_cast<int32_t>(keys.size())) selector.SelectedIndex(0);
        bool changed = entries.Size() > keys.size();
        while (entries.Size() > keys.size()) entries.RemoveAtEnd();
        for (uint32_t index = 0; index < keys.size(); ++index)
        {
            auto const& key = keys[index];
            ComboBoxItem item{ nullptr };
            if (index < entries.Size()) item = entries.GetAt(index).try_as<ComboBoxItem>();
            if (item && unbox_value_or<hstring>(item.Tag(), L"") == key) continue;
            changed = true;
            if (!item)
            {
                item = ComboBoxItem{};
                entries.Append(item);
            }
            item.Tag(box_value(hstring(key)));
            item.Content(box_value(hstring(key.empty() ? ps::Text("graph.types.all") : TypeLabel(key))));
            Automation::AutomationProperties::SetAutomationId(item,
                hstring(key.empty() ? std::wstring(L"treemap.group.type.all") : L"treemap.group.type." + key));
        }
        int32_t selected = 0;
        for (size_t index = 0; index < keys.size(); ++index)
        {
            if (keys[index] == m_groupType) selected = static_cast<int32_t>(index);
        }
        if (selector.SelectedIndex() != selected) selector.SelectedIndex(selected);
        m_applyingGroup = false;
        // An open drop-down keeps the size it opened at: opened right after
        // File Type grouping turned on, it showed only All types, and the
        // types that came a moment later stayed below its edge until it was
        // opened again. It opens again at its new size.
        if (changed && selector.IsDropDownOpen())
        {
            selector.IsDropDownOpen(false);
            DispatcherQueue().TryEnqueue([weak = get_weak()] {
                auto window = weak.get();
                if (window && window->TreemapGroupPager().Visibility() == Visibility::Visible)
                {
                    window->TreemapGroupTypeSelector().IsDropDownOpen(true);
                }
            });
        }
        bool grouped = m_treemapGrouped;
        bool paged = grouped && !m_groupType.empty();
        // Disabled before they are hidden, which would move their focus too.
        SetCommandEnabled(TreemapGroupPreviousButton(), paged && m_groupPage > 0);
        SetCommandEnabled(TreemapGroupNextButton(), paged && m_groupPage + 1 < m_groupPages);
        TreemapGroupPager().Visibility(grouped ? Visibility::Visible : Visibility::Collapsed);
        TreemapGroupPreviousButton().Visibility(paged ? Visibility::Visible : Visibility::Collapsed);
        TreemapGroupNextButton().Visibility(paged ? Visibility::Visible : Visibility::Collapsed);
        std::wstring text, position;
        if (paged)
        {
            auto page = ps::FormatInteger(m_groupPage + 1);
            auto pages = ps::FormatInteger(std::max(1, m_groupPages));
            text = ps::Format("graph.page", { { L"type", TypeLabel(m_groupType) }, { L"page", page }, { L"pages", pages } });
            // One left-to-right run (LRO … PDF), as the whole text's "1/3" is:
            // the spaces would put the page last in a right-to-left window.
            position = L'\x202D' + ps::Format("graph.page-position", { { L"page", page }, { L"pages", pages } }) + L'\x202C';
        }
        else if (grouped)
        {
            text = ps::Text("graph.types.select");
        }
        if (text == m_groupPageText && position == m_groupPagePosition) return;
        m_groupPageText = text;
        m_groupPagePosition = position;
        Automation::AutomationProperties::SetName(TreemapGroupPageText(), text);
        TreemapGroupPageText().Text(text);
        // The chart card keeps the position's width, which a page can widen.
        RequestWindowMinimum();
    }

    void MainWindow::LayoutTreemapGroupBar()
    {
        // simplified: a measured reflow like LayoutResultCommands. The type
        // pages go to a row of their own when they do not fit beside the
        // toggles, which go below the label when even they do not fit; a
        // toggle wider than the whole bar still clips. A page text that does
        // not fit even on the pages' own row shows the page's position alone,
        // whole: the selector beside it names the type.
        // The card's width, not the bar's: a bar wider than its slot keeps
        // its own width and is clipped, so its width cannot show it is short.
        auto bar = TreemapGroupBar();
        auto card = ChartCard();
        double available = card.ActualWidth() - card.Padding().Left - card.Padding().Right -
            card.BorderThickness().Left - card.BorderThickness().Right - bar.Margin().Left - bar.Margin().Right;
        if (available <= 0) return;
        auto natural = [](UIElement const& element) {
            element.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
            return static_cast<double>(element.DesiredSize().Width);
        };
        auto label = TreemapGroupLabel();
        auto hierarchy = TreemapGroupHierarchyButton();
        auto fileType = TreemapGroupFileTypeButton();
        auto pager = TreemapGroupPager();
        double spacing = bar.ColumnSpacing();
        // The label and toggles, and the spacing before the pages' column,
        // which the grid keeps even while the pages are hidden.
        double modes = natural(label) + natural(hierarchy) + natural(fileType) + spacing * 3;
        bool paged = pager.Visibility() == Visibility::Visible;
        bool togglesBelow = modes > available;
        // The pages' width with the whole page text, whichever text shows now.
        auto pageText = TreemapGroupPageText();
        double pages = paged ? natural(pager) : 0.0;
        if (paged && !m_groupPagePosition.empty() && pageText.Text() == m_groupPagePosition)
        {
            pages += MeasureText(pageText, m_groupPageText).Width - natural(pageText);
        }
        bool pagesBelow = paged && (togglesBelow || modes + pages > available);
        int32_t columns = static_cast<int32_t>(bar.ColumnDefinitions().Size());
        Grid::SetColumnSpan(label, togglesBelow ? columns : 1);
        Grid::SetRow(hierarchy, togglesBelow ? 1 : 0);
        Grid::SetColumn(hierarchy, togglesBelow ? 0 : 1);
        Grid::SetRow(fileType, togglesBelow ? 1 : 0);
        Grid::SetColumn(fileType, togglesBelow ? 1 : 2);
        // Below the label it takes the columns left, so the gaps between them
        // do not widen the bar past the card and cut the pages.
        Grid::SetColumnSpan(fileType, togglesBelow ? columns - 1 : 1);
        Grid::SetRow(pager, pagesBelow ? (togglesBelow ? 2 : 1) : 0);
        Grid::SetColumn(pager, pagesBelow ? 0 : columns - 1);
        Grid::SetColumnSpan(pager, pagesBelow ? columns : 1);
        // One row stays the implicit star row, centred in the bar's minimum height.
        uint32_t rowCount = (togglesBelow ? 2u : 1u) + (pagesBelow ? 1u : 0u);
        auto rows = bar.RowDefinitions();
        if (rowCount == 1 && rows.Size() > 0) rows.Clear();
        while (rowCount > 1 && rows.Size() > rowCount) rows.RemoveAtEnd();
        while (rowCount > 1 && rows.Size() < rowCount)
        {
            RowDefinition definition;
            definition.Height(GridLengthHelper::Auto());
            rows.Append(definition);
        }
        if (m_groupPagePosition.empty()) return;
        hstring shown{ pages > available ? m_groupPagePosition : m_groupPageText };
        if (pageText.Text() != shown) pageText.Text(shown);
    }

    std::wstring MainWindow::DetailsText(ItemDetails const& details) const
    {
        bool allocated = m_metricAllocated;
        std::wstring metric = ps::Text(allocated ? "metric.allocated" : "metric.reported");
        std::wstring size = details.item && details.item->bytes
            ? FormatBytes(*details.item->bytes)
            : ps::Text("tree.unavailable");
        std::wstring text = details.path ? *details.path : ps::Text("workspace.path-unavailable");
        text += L"\n" + ps::Format("workspace.detail-size", { { L"metric", metric }, { L"size", size } });
        if (details.item && details.item->completeness != L"complete") text += L"\n" + ps::Text("tree.incomplete");
        if (!allocated) text += L"\n" + ps::Text("metric.reported.help");
        return text;
    }

    void MainWindow::ShowChartDetails(uint32_t id, float x, float y)
    {
        m_chartDetailsPoint = { x, y };
        auto item = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
            [id](auto const& candidate) { return candidate.id == id; });
        if (item == m_visualizationItems.end())
        {
            VisualizationCallout().Visibility(Visibility::Collapsed);
            m_chartDetailsNode = UINT32_MAX;
            return;
        }
        // The same target keeps its retained details; only the place moves.
        if (id == m_chartDetailsNode && !m_calloutArea &&
            VisualizationCallout().Visibility() == Visibility::Visible)
        {
            PlaceChartDetails(x, y);
            return;
        }
        m_calloutArea = nullptr;
        VisualizationCallout().Width(std::numeric_limits<double>::quiet_NaN());
        CalloutName().Text(ItemName(*item));
        std::wstring context;
        if (item->aggregateMembers > 0) context = ps::Count("chart.combined-items", item->aggregateMembers);
        auto append = [&context](std::wstring part) {
            context = context.empty() ? part
                : ps::Format("list.join-bullet", { { L"first", context }, { L"second", part } });
        };
        if (uint32_t hidden = PresentedHiddenDepth(item->id); hidden > 0)
        {
            append(ps::Count("chart.hides-levels", hidden));
        }
        if (item->incomplete)
        {
            append(ps::Text("item.status.partial"));
        }
        CalloutContext().Text(context);
        CalloutContext().Visibility(context.empty() ? Visibility::Collapsed : Visibility::Visible);
        // Synthetic items disclose their meaning and never fabricate a path.
        std::wstring disclosure;
        // The grouped root is the file-type group in view.
        bool typeGroup = item->kind == L"fileTypeGroup" || GroupedRoot(*item);
        if (typeGroup)
        {
            disclosure = ps::Text("workspace.detail-type");
        }
        else if (item->aggregate)
        {
            disclosure = ps::Text("workspace.detail-aggregate");
        }
        CalloutDetail().Text(ps::Format("list.join-bullet", { { L"first", ps::Kind(typeGroup ? L"fileTypeGroup" : item->kind) },
            { L"second", ps::Format("workspace.detail-size", {
                { L"metric", ps::Text(m_metricAllocated ? "metric.allocated" : "metric.reported") },
                { L"size", FormatBytes(item->bytes) } }) } }));
        if (!disclosure.empty())
        {
            m_chartDetailsNode = UINT32_MAX;
            CalloutPath().Text(disclosure);
            CalloutPath().Visibility(Visibility::Visible);
        }
        else if (id != m_chartDetailsNode)
        {
            m_chartDetailsNode = id;
            CalloutPath().Text(L"");
            CalloutPath().Visibility(Visibility::Collapsed);
            m_treeWorkspace->Details(id);
        }
        auto match = TypeMatchText(id);
        if (!match.empty())
        {
            std::wstring shown = CalloutContext().Text().c_str();
            CalloutContext().Text(shown.empty() ? match : shown + L"\n" + match);
            CalloutContext().Visibility(Visibility::Visible);
        }
        Automation::AutomationProperties::SetName(VisualizationCallout(), hstring(
            ItemName(*item) + L"\n" + std::wstring(CalloutPath().Text().c_str()) + L"\n" +
            std::wstring(CalloutDetail().Text().c_str())));
        PlaceChartDetails(x, y);
    }

    // Keyboard focus shows the same details for the current map item.
    void MainWindow::ShowFocusedChartDetails()
    {
        // A press on the map shows its pointer details instead.
        if (!TreemapActive() || !m_treeWorkspace->Enabled() || m_chartPointerPressed ||
            VisualizationCanvas().FocusState() == FocusState::Unfocused) return;
        // The view folder has no region of its own; the whole map is its block.
        if (!m_visualizationItems.empty() && m_currentVisualizationNode == m_visualizationItems.front().id)
        {
            ShowChartDetails(m_currentVisualizationNode, m_layoutWidth * 0.5f, m_layoutHeight * 0.5f);
            return;
        }
        for (auto const& region : m_productTreemap.Regions())
        {
            if (region.id != m_currentVisualizationNode) continue;
            ShowChartDetails(region.id, region.bounds.x + region.bounds.width * 0.5f,
                region.bounds.y + region.bounds.height * 0.5f);
            return;
        }
    }

    // A tree row's details: name, kind and size at once, then the retained
    // full path, in the chart's callout over the tree (D14 decision).
    void MainWindow::ShowTreeDetails(uint32_t id, winrt::Windows::Foundation::Point point)
    {
        auto found = m_treeEntries.find(id);
        if (!TreemapActive() || found == m_treeEntries.end() || found->second.pager) return;
        auto const& item = found->second.item;
        auto const& state = m_treeWorkspace->State();
        std::wstring label = item.name.empty() && state && item.id == state->root
            ? ps::Text("tree.current-folder") : item.name;
        m_calloutArea = WorkspaceTree();
        m_chartDetailsPoint = point;
        m_chartDetailsNode = item.id;
        VisualizationCallout().Width(std::numeric_limits<double>::quiet_NaN());
        CalloutName().Text(label);
        CalloutPath().Text(L"");
        CalloutPath().Visibility(Visibility::Collapsed);
        std::wstring size = item.bytes ? FormatBytes(*item.bytes) : ps::Text("tree.unavailable");
        CalloutDetail().Text(ps::Format("list.join-bullet", { { L"first", ps::Kind(item.kind) },
            { L"second", ps::Format("workspace.detail-size", {
                { L"metric", ps::Text(m_metricAllocated ? "metric.allocated" : "metric.reported") },
                { L"size", size } }) } }));
        CalloutContext().Text(L"");
        CalloutContext().Visibility(Visibility::Collapsed);
        Automation::AutomationProperties::SetName(
            VisualizationCallout(), ps::Format("chart.details-for", { { L"name", label } }));
        m_treeWorkspace->Details(item.id);
        PlaceChartDetails(point.X, point.Y);
    }

    bool MainWindow::TreeHasFocus()
    {
        auto root = WorkspaceTree().XamlRoot();
        if (!root) return false;
        for (auto element = Input::FocusManager::GetFocusedElement(root).try_as<DependencyObject>(); element;
             element = VisualTreeHelper::GetParent(element))
        {
            if (element == WorkspaceTree()) return true;
        }
        return false;
    }

    // A pager row the user reached keeps its native selection while the tree
    // has focus, apart from the shared selection (RebuildTree).
    bool MainWindow::TreePagerSelectionKept()
    {
        auto current = WorkspaceTree().SelectedNode();
        return current && !TreeNodeID(current) && TreeHasFocus();
    }

    void MainWindow::HideTreeDetails()
    {
        if (m_hoverPendingTree) CancelHoverDelay();
        if (!m_calloutArea) return;
        m_calloutArea = nullptr;
        m_chartDetailsNode = UINT32_MAX;
        VisualizationCallout().Visibility(Visibility::Collapsed);
    }

    // The row under the pointer: a new row waits for the hover delay, the
    // same row moves a shown callout, and no row closes it.
    void MainWindow::HoverTreeRow(std::optional<uint32_t> id, winrt::Windows::Foundation::Point point)
    {
        uint32_t node = id.value_or(UINT32_MAX);
        if (node != UINT32_MAX && node == m_treeHoverNode)
        {
            if (m_calloutArea && m_chartDetailsNode == node &&
                VisualizationCallout().Visibility() == Visibility::Visible)
            {
                m_chartDetailsPoint = point;
                PlaceChartDetails(point.X, point.Y);
            }
            else if (m_hoverPendingTree && m_hoverPendingNode == node) m_hoverPendingPoint = point;
            return;
        }
        m_treeHoverNode = node;
        HideTreeDetails();
        if (node != UINT32_MAX) StartHoverDelay(true, node, point);
    }

    void MainWindow::PlaceChartDetails(float x, float y)
    {
        // Kept so a scroll of the Results page can place the callout again.
        m_chartDetailsPoint = { x, y };
        auto callout = VisualizationCallout();
        // The overlay spans the window; the callout stays inside the chart,
        // or inside the tree whose row it describes.
        FrameworkElement area = m_calloutArea;
        if (!area) area = VisualizationCanvas();
        double width = area.ActualWidth();
        double height = area.ActualHeight();
        double maximum = std::max(120.0, std::min(480.0, width - 16.0));
        callout.MaxWidth(maximum);
        // A collapsed element measures as empty, so show it before measuring.
        callout.Visibility(Visibility::Visible);
        auto measure = [&callout, maximum] {
            callout.Measure({ static_cast<float>(maximum), std::numeric_limits<float>::infinity() });
            return callout.DesiredSize();
        };
        CalloutPath().MaxLines(6);
        callout.MaxHeight(std::numeric_limits<double>::infinity());
        auto size = measure();
        // Below the point when the details fit there, else above it. Details
        // taller than the room on either side took the room above and were
        // clamped to the top, covering the point and, when taller than the
        // area, running past its bottom. They now take the side
        // with more room and give up path lines to fit it, then clip, so they
        // stay inside the area and off the point.
        double roomBelow = height - static_cast<double>(y) - 14.0 - 8.0;
        double roomAbove = static_cast<double>(y) - 14.0 - 8.0;
        bool placeBelow = size.Height <= roomBelow || (size.Height > roomAbove && roomBelow > roomAbove);
        double room = std::max(0.0, placeBelow ? roomBelow : roomAbove);
        for (int32_t lines = 5; size.Height > room && lines > 0 &&
                CalloutPath().Visibility() == Visibility::Visible; --lines)
        {
            CalloutPath().MaxLines(lines);
            size = measure();
        }
        if (size.Height > room)
        {
            callout.MaxHeight(room);
            size = measure();
        }
        double left = std::clamp(static_cast<double>(x) + 14.0, 8.0,
            std::max(8.0, width - size.Width - 8.0));
        double top = placeBelow ? static_cast<double>(y) + 14.0 : static_cast<double>(y) - size.Height - 14.0;
        top = std::clamp(top, 8.0, std::max(8.0, height - size.Height - 8.0));
        auto origin = area.TransformToVisual(VisualizationOverlay()).TransformPoint({ 0, 0 });
        Canvas::SetLeft(callout, origin.X + left);
        Canvas::SetTop(callout, origin.Y + top);
    }

    // A new menu for every show: a menu shown again kept only its
    // first pointer choice, later pointer choices often doing nothing, while
    // UI Automation Invoke always worked. Menus built once per show, as each
    // Results row's is per list, took their pointer choices.
    MenuFlyout MainWindow::MakeItemMenu()
    {
        MenuFlyout menu;
        MenuFlyoutItem reveal;
        reveal.Text(ps::Text("inspection.reveal-in-explorer"));
        Automation::AutomationProperties::SetAutomationId(reveal, L"item.menu.reveal");
        reveal.Click([this](auto&&, auto&&) { InspectWorkspaceItem(m_itemMenuNode, ShellAction::Reveal); });
        MenuFlyoutItem openView;
        openView.Text(ps::Text("navigation.open-view"));
        Automation::AutomationProperties::SetAutomationId(openView, L"item.menu.open-view");
        // Shared activation: a folder opens itself, a file its parent.
        openView.Click([this](auto&&, auto&&) {
            if (m_session && m_itemMenuNode != UINT32_MAX) du_frontend_select(m_session, m_itemMenuNode, true);
        });
        MenuFlyoutItem open;
        open.Text(ps::Text("open.label"));
        Automation::AutomationProperties::SetAutomationId(open, L"item.menu.open");
        open.Click([this](auto&&, auto&&) { InspectWorkspaceItem(m_itemMenuNode, ShellAction::Open); });
        // Every item menu: the double-click action first, then Open, Reveal
        // and the Gather entry (D4 decision).
        menu.Items().Append(openView);
        menu.Items().Append(open);
        menu.Items().Append(reveal);
        menu.Items().Append(MenuFlyoutSeparator());
        menu.Items().Append(MakeGatherMenuItem(L"item.menu.gather", [this] { return m_itemMenuNode; }));
        return menu;
    }

    MenuFlyout MainWindow::MakeChartMenu()
    {
        MenuFlyout menu;
        MenuFlyoutItem chartReveal;
        chartReveal.Text(ps::Text("inspection.reveal-in-explorer"));
        Automation::AutomationProperties::SetAutomationId(chartReveal, L"chart.menu.reveal");
        chartReveal.Click([this](auto&&, auto&&) { InspectItem(m_chartMenuNode, ShellAction::Reveal); });
        MenuFlyoutItem chartOpenView;
        chartOpenView.Text(ps::Text("navigation.open-view"));
        Automation::AutomationProperties::SetAutomationId(chartOpenView, L"chart.menu.open-view");
        chartOpenView.Click([this](auto&&, auto&&) {
            if (m_session && m_chartMenuNode != UINT32_MAX) du_frontend_select(m_session, m_chartMenuNode, true);
        });
        MenuFlyoutItem chartOpen;
        chartOpen.Text(ps::Text("open.label"));
        Automation::AutomationProperties::SetAutomationId(chartOpen, L"chart.menu.open");
        chartOpen.Click([this](auto&&, auto&&) { InspectItem(m_chartMenuNode, ShellAction::Open); });
        MenuFlyoutItem chartExpand;
        chartExpand.Text(ps::Text("aggregate.expand"));
        Automation::AutomationProperties::SetAutomationId(chartExpand, L"chart.menu.expand-aggregate");
        chartExpand.Click([this](auto&&, auto&&) {
            if (!m_session || m_chartMenuNode == UINT32_MAX) return;
            // A file-type group's page opens through the shared activation,
            // which knows each group's type, and All types closes it.
            if (m_chartMenuTypeGroup && m_chartMenuCollapse) du_frontend_file_type_group(m_session, "", 0);
            else if (m_chartMenuTypeGroup) du_frontend_select(m_session, m_chartMenuNode, true);
            else if (m_chartMenuCollapse) CloseAggregateList();
            else du_frontend_aggregate_page(m_session, m_chartMenuNode, 0);
        });
        // As the item menu; a Smaller Objects group's Expand or Collapse, or
        // a file-type group's page entry, its double-click action, comes first.
        menu.Items().Append(chartExpand);
        menu.Items().Append(chartOpenView);
        menu.Items().Append(chartOpen);
        menu.Items().Append(chartReveal);
        menu.Items().Append(MenuFlyoutSeparator());
        menu.Items().Append(MakeGatherMenuItem(L"chart.menu.gather", [this] { return m_chartMenuNode; }));
        return menu;
    }

    void MainWindow::ShowItemMenu(
        uint32_t node,
        UIElement const& target,
        std::optional<winrt::Windows::Foundation::Point> position)
    {
        auto const& state = m_treeWorkspace->State();
        if (!state || !m_session || !target) return;
        // Context selection follows the keyboard convention: it never clears.
        if (state->selected != node && !m_treeWorkspace->Command(2, node)) return;
        m_itemMenu = MakeItemMenu();
        m_itemMenuNode = node;
        for (auto const& entry : m_itemMenu.Items()) entry.IsEnabled(false);
        if (m_selectionActions && m_selectionActions->node == node && state->selected == node)
        {
            m_itemMenu.Items().GetAt(0).IsEnabled(m_selectionActions->openView);
            m_itemMenu.Items().GetAt(1).IsEnabled((m_selectionActions->flags & InspectAction) != 0);
            m_itemMenu.Items().GetAt(2).IsEnabled((m_selectionActions->flags & InspectAction) != 0);
            PresentGatherMenuItem(m_itemMenu.Items().GetAt(4).as<MenuFlyoutItem>(), m_selectionActions->flags);
        }
        m_treeWorkspace->Actions(node);
        FlyoutShowOptions options;
        if (position) options.Position(*position);
        // A closing menu returns focus to where it was when it opened, which
        // a right-click on a tree row does not move: a choice left focus on
        // the Hierarchy button. The row or chart the menu belongs
        // to takes focus first, as a right-click on the map gives it.
        if (target.FocusState() == FocusState::Unfocused) target.Focus(FocusState::Pointer);
        m_itemMenu.ShowAt(target, options);
    }

    void MainWindow::ShowChartMenu(
        uint32_t node,
        std::optional<winrt::Windows::Foundation::Point> position)
    {
        auto item = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
            [node](auto const& candidate) { return candidate.id == node; });
        if (!m_session || item == m_visualizationItems.end()) return;
        // The type-grouped chart's root is neither a group nor a member on
        // the type overview: it has no menu. On an open group page it is that
        // group, so its menu returns to all types (D7 decision).
        bool pageRoot = GroupedRoot(*item);
        if (pageRoot && m_groupType.empty()) return;
        // Synthetic groups have no retained filesystem identity.
        bool synthetic = item->aggregate || item->kind == L"fileTypeGroup";
        std::string kind = to_string(hstring(item->kind));
        uint32_t focus = m_visualizationItems.front().id;
        m_chartMenu = MakeChartMenu();
        m_chartMenuNode = node;
        bool inspectable = (du_frontend_item_actions(node, kind.c_str(), synthetic, false) & InspectAction) != 0;
        m_chartMenu.Items().GetAt(1).IsEnabled(du_frontend_can_open_view(
            node, item->parent, item->hasParent, kind.c_str(), focus, synthetic));
        m_chartMenu.Items().GetAt(2).IsEnabled(inspectable);
        m_chartMenu.Items().GetAt(3).IsEnabled(inspectable);
        auto expand = m_chartMenu.Items().GetAt(0).as<MenuFlyoutItem>();
        m_chartMenuTypeGroup = item->kind == L"fileTypeGroup" || pageRoot;
        if (m_chartMenuTypeGroup)
        {
            // A file-type group's first entry opens its group page; on that
            // page, whose remaining files are the only groups shown, it
            // closes the page (D7 decision). The overview's Other types
            // remainder has no page of its own.
            m_chartMenuCollapse = !m_groupType.empty();
            bool opens = m_chartMenuCollapse || item->depth > 1 ||
                std::any_of(m_fileTypeRows.begin(), m_fileTypeRows.end(),
                    [&item](auto const& row) { return row.type == item->name; });
            expand.Text(ps::Text(m_chartMenuCollapse ? "graph.types.all" : "graph.types.open"));
            Automation::AutomationProperties::SetAutomationId(expand,
                m_chartMenuCollapse ? L"chart.menu.close-type" : L"chart.menu.open-type");
            expand.Visibility(Visibility::Visible);
            expand.IsEnabled(opens);
        }
        else
        {
            // Smaller Objects list their members in Ranked Items, or in
            // Treemap's right column; in either chart the open group's entry
            // collapses it.
            m_chartMenuCollapse = MemberPageOpen() && m_aggregatePage.id == node;
            expand.Text(ps::Text(m_chartMenuCollapse ? "aggregate.collapse" : "aggregate.expand"));
            Automation::AutomationProperties::SetAutomationId(expand,
                m_chartMenuCollapse ? L"chart.menu.collapse-aggregate" : L"chart.menu.expand-aggregate");
            expand.Visibility(item->aggregate ? Visibility::Visible : Visibility::Collapsed);
            expand.IsEnabled(item->aggregate && !m_fileTypeMode);
        }
        PresentGatherMenuItem(m_chartMenu.Items().GetAt(5).as<MenuFlyoutItem>(), GatherFlags(node, kind, synthetic));
        // The menu's item becomes the selection, as a click makes it, and
        // never clears it (D3), Smaller Objects and file-type groups included
        // (D6 and D7), and a group page's root, which is that group.
        if (node != focus) m_currentVisualizationNode = node;
        SelectVisualizationNode(node, false);
        FlyoutShowOptions options;
        if (position) options.Position(*position);
        // As the item menu: the chart takes focus first, which a right-click
        // on the Sunburst centre does not give it.
        if (VisualizationCanvas().FocusState() == FocusState::Unfocused) VisualizationCanvas().Focus(FocusState::Pointer);
        m_chartMenu.ShowAt(VisualizationCanvas(), options);
    }

    void MainWindow::InspectionCallback(void* context, uint8_t const* bytes, size_t count)
    {
        if (!context || !bytes) return;
        // Resolved on the UI thread only, as in SnapshotCallback.
        auto* bridge = static_cast<BridgeContext*>(context);
        std::string json(reinterpret_cast<char const*>(bytes), count);
        bridge->dispatcher.TryEnqueue([weak = bridge->window, json = std::move(json)] {
            auto window = weak.get();
            if (!window) return;
            window->AcceptInspection(json);
        });
    }

    void MainWindow::AcceptInspection(std::string const& json)
    {
        JsonObject root{ nullptr };
        if (!JsonObject::TryParse(to_hstring(json), root)) return;
        auto request = root.GetNamedValue(L"request", nullptr);
        // Only the latest request is acted on; a number that is not a whole
        // UInt64 makes the reply malformed.
        if (!request || request.ValueType() != JsonValueType::Number) return;
        auto number = diskit::json::Integer<uint64_t>(request.GetNumber());
        if (!number || *number != m_chartInspection) return;
        auto value = root.GetNamedValue(L"path", nullptr);
        std::optional<std::wstring> path;
        if (value && value.ValueType() == JsonValueType::String) path = std::wstring(value.GetString().c_str());
        if (HandOffInspection(m_inspectionAction, path)) return;
        ShowInspectionFailure(StateText(),
            path ? ShellFailureText(m_inspectionAction, *path) : ps::Text("inspection.item-unavailable"));
    }

    void MainWindow::InspectWorkspaceItem(uint32_t node, ShellAction action)
    {
        if (node == UINT32_MAX) return;
        TreeStatusText().Text(L"");
        // The shared session revalidates the retained identity before the
        // native adapter returns a shell path.
        m_workspaceInspectionAction = action;
        m_workspaceInspectionNode = node;
        m_workspaceInspection = ++m_chartInspection;
        m_treeWorkspace->Inspect(node);
    }

    bool MainWindow::WorkspaceSelectionInspectable() const
    {
        auto const& state = m_treeWorkspace->State();
        return state && state->selected && m_selectionActions &&
            m_selectionActions->node == *state->selected &&
            (m_selectionActions->flags & InspectAction) != 0;
    }
}
