// Treemap workspace: native WinUI presentation of the shared tree
// workspace and Treemap geometry. Expansion, sorting, selection, reveal,
// paging, percentages, layout, labels, hits and outlines come from the shared
// Swift core; this file translates native input into shared commands and
// paints the state those commands return.
#include "pch.h"
#include "MainWindow.xaml.h"
#include "ProductStrings.h"

#include <winrt/Microsoft.UI.Text.h>
#include <winrt/Microsoft.UI.Windowing.h>

#include <cmath>
#include <cwchar>
#include <cwctype>
#include <functional>
#include <limits>
#include <unordered_map>

using namespace winrt;
using namespace Microsoft::UI::Xaml;
using namespace Microsoft::UI::Xaml::Controls;
using namespace Microsoft::UI::Xaml::Controls::Primitives;
using namespace Microsoft::UI::Xaml::Media;
using namespace Microsoft::UI::Xaml::Shapes;
using diskit::workspace::TreeItem;
using diskit::workspace::TreeReply;

namespace
{
    constexpr uint64_t PagerBit = 1ull << 32;
    constexpr double MinimumFraction = 0.2;
    constexpr double MaximumFraction = 0.8;
    double Bounded(double value, double fallback)
    {
        return std::isfinite(value) && value >= MinimumFraction && value <= MaximumFraction
            ? value
            : fallback;
    }

    std::wstring PreferencePath()
    {
        wchar_t buffer[MAX_PATH]{};
        DWORD length = GetEnvironmentVariableW(L"LOCALAPPDATA", buffer, MAX_PATH);
        if (length == 0 || length >= MAX_PATH)
        {
            // The save reports this reason with the variable's name.
            SetLastError(length == 0 ? ERROR_ENVVAR_NOT_FOUND : ERROR_FILENAME_EXCED_RANGE);
            return {};
        }
        return std::wstring(buffer, length) + L"\\diskit";
    }

    // The Windows error's message as a report's {reason}.
    std::wstring Reason(DWORD error)
    {
        std::wstring reason(hresult_error(HRESULT_FROM_WIN32(error)).message());
        // The message ends the reason with its own full stop.
        while (!reason.empty() && (reason.back() == L'.' || std::iswspace(reason.back()))) reason.pop_back();
        return reason;
    }

    std::wstring Percent(std::optional<double> const& fraction)
    {
        if (!fraction || !std::isfinite(*fraction)) return ps::Text("tree.unavailable");
        return ps::Printf("number.percent", { *fraction * 100.0 });
    }

    std::string Utf8(std::wstring const& value)
    {
        if (value.empty()) return {};
        int count = WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
            nullptr, 0, nullptr, nullptr);
        std::string result(static_cast<size_t>(count), '\0');
        WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
            result.data(), count, nullptr, nullptr);
        return result;
    }

    // Replace only the changed middle of a native child sequence, so realized
    // rows, expansion and scrolling survive metric or selection updates.
    void Reconcile(TreeViewNode const& parent, std::vector<TreeViewNode> const& wanted)
    {
        auto children = parent.Children();
        uint32_t count = children.Size();
        uint32_t target = static_cast<uint32_t>(wanted.size());
        uint32_t prefix = 0;
        while (prefix < count && prefix < target && children.GetAt(prefix) == wanted[prefix]) ++prefix;
        uint32_t suffix = 0;
        while (suffix < count - prefix && suffix < target - prefix &&
            children.GetAt(count - 1 - suffix) == wanted[target - 1 - suffix]) ++suffix;
        for (uint32_t index = count - suffix; index-- > prefix;) children.RemoveAt(index);
        for (uint32_t index = prefix; index < target - suffix; ++index)
        {
            auto const& node = wanted[index];
            if (auto owner = node.Parent(); owner && owner != parent)
            {
                uint32_t position{};
                if (owner.Children().IndexOf(node, position)) owner.Children().RemoveAt(position);
            }
            children.InsertAt(index, node);
        }
    }

    template <typename T>
    T FindDescendant(DependencyObject const& root)
    {
        if (!root) return nullptr;
        int32_t count = VisualTreeHelper::GetChildrenCount(root);
        for (int32_t index = 0; index < count; ++index)
        {
            auto child = VisualTreeHelper::GetChild(root, index);
            if (auto match = child.try_as<T>()) return match;
            if (auto nested = FindDescendant<T>(child)) return nested;
        }
        return nullptr;
    }

    constexpr float Unbounded = std::numeric_limits<float>::infinity();

    double Sides(Thickness const& thickness) { return thickness.Left + thickness.Right; }
    double Ends(Thickness const& thickness) { return thickness.Top + thickness.Bottom; }

    // An element's width with nothing wrapped or trimmed, or 0 when hidden.
    double Natural(UIElement const& element)
    {
        if (element.Visibility() != Visibility::Visible) return 0;
        element.Measure({ Unbounded, Unbounded });
        return element.DesiredSize().Width;
    }

    // Text laid out unwrapped in a TextBlock's font (an off-tree probe, so the
    // shown block's layout is untouched).
    winrt::Windows::Foundation::Size TextSize(TextBlock const& font, std::wstring_view text)
    {
        TextBlock probe;
        probe.FontFamily(font.FontFamily());
        probe.FontSize(font.FontSize());
        probe.FontWeight(font.FontWeight());
        probe.FontStyle(font.FontStyle());
        probe.FontStretch(font.FontStretch());
        probe.CharacterSpacing(font.CharacterSpacing());
        probe.IsTextScaleFactorEnabled(font.IsTextScaleFactorEnabled());
        probe.Language(font.Language());
        probe.Text(hstring(text));
        probe.Measure({ Unbounded, Unbounded });
        return { std::ceil(probe.DesiredSize().Width), std::ceil(probe.DesiredSize().Height) };
    }

    // A text's least width where it wraps whole words in a TextBlock's font:
    // its widest run between line-break opportunities, which Japanese and
    // Chinese text has between characters as well as at spaces. A probe that
    // wraps whole words, arranged with no room, keeps that run's width.
    double LeastWrapWidth(TextBlock const& font, std::wstring_view text)
    {
        TextBlock probe;
        probe.FontFamily(font.FontFamily());
        probe.FontSize(font.FontSize());
        probe.FontWeight(font.FontWeight());
        probe.FontStyle(font.FontStyle());
        probe.FontStretch(font.FontStretch());
        probe.CharacterSpacing(font.CharacterSpacing());
        probe.IsTextScaleFactorEnabled(font.IsTextScaleFactorEnabled());
        probe.Language(font.Language());
        probe.TextWrapping(TextWrapping::WrapWholeWords);
        probe.Text(hstring(text));
        probe.Measure({ 1, Unbounded });
        probe.Arrange({ 0, 0, 1, probe.DesiredSize().Height });
        return std::ceil(probe.ActualWidth());
    }

    // A TextBlock's least width, or 0 when hidden: an ellipsis when it trims
    // on one line, its widest word when it wraps (a word is never broken),
    // else its whole text.
    double LeastTextWidth(TextBlock const& block)
    {
        if (block.Visibility() != Visibility::Visible) return 0;
        auto margin = block.Margin();
        auto padding = block.Padding();
        double chrome = margin.Left + margin.Right + padding.Left + padding.Right;
        if (block.TextWrapping() == TextWrapping::NoWrap)
        {
            if (block.TextTrimming() == TextTrimming::None) return Natural(block);
            // A trimmed block arranged with no room keeps its ellipsis and
            // the glyph's overhang (its desired width follows the room, so
            // its arranged width tells); the ellipsis alone fell 2 DIPs
            // short (the Treemap's type page text).
            TextBlock probe;
            probe.FontFamily(block.FontFamily());
            probe.FontSize(block.FontSize());
            probe.FontWeight(block.FontWeight());
            probe.FontStyle(block.FontStyle());
            probe.FontStretch(block.FontStretch());
            probe.CharacterSpacing(block.CharacterSpacing());
            probe.IsTextScaleFactorEnabled(block.IsTextScaleFactorEnabled());
            probe.Language(block.Language());
            probe.TextTrimming(block.TextTrimming());
            probe.Text(block.Text());
            probe.Measure({ 1, Unbounded });
            probe.Arrange({ 0, 0, 1, probe.DesiredSize().Height });
            return chrome + (std::max)(static_cast<double>(TextSize(block, L"\x2026").Width), std::ceil(probe.ActualWidth()));
        }
        std::wstring text = block.Text().c_str();
        double widest = 0;
        for (size_t start = 0; start < text.size();)
        {
            size_t end = start;
            while (end < text.size() && !std::iswspace(text[end])) ++end;
            auto word = std::wstring_view(text).substr(start, end - start);
            // A path, which character wrapping breaks anywhere, is no word.
            bool path = block.TextWrapping() == TextWrapping::Wrap && word.find_first_of(L"\\/") != std::wstring_view::npos;
            if (!word.empty() && !path) widest = (std::max)(widest, LeastWrapWidth(block, word));
            start = end + 1;
        }
        return chrome + widest;
    }

    // A list's first realized row's height, or the theme's least row height
    // before a row is realized.
    double FirstRowHeight(ListViewBase const& list)
    {
        if (list)
        {
            if (auto row = list.ContainerFromIndex(0).try_as<FrameworkElement>(); row && row.ActualHeight() > 0)
            {
                return row.ActualHeight();
            }
        }
        auto least = Application::Current().Resources().TryLookup(box_value(L"ListViewItemMinHeight"));
        return unbox_value_or<double>(least, 0.0);
    }

    // A list's first visible row's least width: its container's padding, its
    // grid's fixed columns and spacing, and the least width of its star and
    // auto columns and the texts in them; 0 when no grid row is realized.
    double FirstRowWidth(ListViewBase const& list)
    {
        auto panel = list ? list.ItemsPanelRoot().try_as<ItemsStackPanel>() : nullptr;
        auto row = list ? list.ContainerFromIndex(panel ? (std::max)(panel.FirstVisibleIndex(), 0) : 0).try_as<ContentControl>() : nullptr;
        // A templated row's grid is its template's root; a built row's, its content.
        auto grid = row ? row.ContentTemplateRoot().try_as<Grid>() : nullptr;
        if (!grid && row) grid = row.Content().try_as<Grid>();
        if (!grid) return 0;
        auto columns = grid.ColumnDefinitions();
        std::vector<double> widths(columns.Size(), 0.0);
        for (uint32_t index = 0; index < columns.Size(); ++index)
        {
            auto width = columns.GetAt(index).Width();
            widths[index] = width.GridUnitType == GridUnitType::Pixel ? width.Value : columns.GetAt(index).MinWidth();
        }
        for (auto const& child : grid.Children())
        {
            auto element = child.as<FrameworkElement>();
            uint32_t column = static_cast<uint32_t>(Grid::GetColumn(element));
            if (Grid::GetColumnSpan(element) != 1 || column >= widths.size() ||
                columns.GetAt(column).Width().GridUnitType == GridUnitType::Pixel) continue;
            double least = 0;
            if (auto text = element.try_as<TextBlock>()) least = LeastTextWidth(text);
            else least = Natural(element);
            widths[column] = (std::max)(widths[column], least);
        }
        double width = grid.ColumnSpacing() * (widths.empty() ? 0 : widths.size() - 1);
        for (double column : widths) width += column;
        auto padding = row.Padding();
        auto margin = grid.Margin();
        auto listPadding = list.Padding();
        return std::ceil(width + padding.Left + padding.Right + margin.Left + margin.Right + listPadding.Left + listPadding.Right);
    }


    // The tree header and every row share the percentage and size widths.
    void SetTreeValueColumns(Grid const& grid, double percent, double size)
    {
        auto columns = grid.ColumnDefinitions();
        if (columns.Size() < 3) return;
        columns.GetAt(1).Width(GridLengthHelper::FromPixels(percent));
        columns.GetAt(2).Width(GridLengthHelper::FromPixels(size));
    }
}

namespace winrt::DiskitWinApp::implementation
{
    double MainWindow::LeastWidth(UIElement const& element)
    {
        auto framework = element.try_as<FrameworkElement>();
        if (!framework || element.Visibility() != Visibility::Visible) return 0;
        double margin = Sides(framework.Margin());
        if (!std::isnan(framework.Width())) return framework.Width() + margin;
        if (auto text = element.try_as<TextBlock>()) return LeastTextWidth(text);
        if (auto border = element.try_as<Border>())
        {
            return margin + Sides(border.Padding()) + Sides(border.BorderThickness()) + (border.Child() ? LeastWidth(border.Child()) : 0.0);
        }
        if (auto stack = element.try_as<StackPanel>())
        {
            double width = 0;
            uint32_t shown = 0;
            for (auto const& child : stack.Children())
            {
                double least = LeastWidth(child);
                if (child.Visibility() == Visibility::Visible) ++shown;
                width = stack.Orientation() == Orientation::Horizontal ? width + least : (std::max)(width, least);
            }
            if (stack.Orientation() == Orientation::Horizontal && shown > 1) width += stack.Spacing() * (shown - 1);
            return margin + Sides(stack.Padding()) + width;
        }
        if (auto grid = element.try_as<Grid>())
        {
            // Fixed columns keep their width; the others their children's
            // least widths; a spanning child widens its last spanned column.
            auto definitions = grid.ColumnDefinitions();
            size_t count = (std::max)(definitions.Size(), 1u);
            std::vector<double> columns(count, 0.0);
            for (uint32_t index = 0; index < definitions.Size(); ++index)
            {
                auto width = definitions.GetAt(index).Width();
                if (width.GridUnitType == GridUnitType::Pixel) columns[index] = width.Value;
            }
            std::vector<std::pair<FrameworkElement, double>> spanning;
            for (auto const& child : grid.Children())
            {
                auto part = child.as<FrameworkElement>();
                size_t first = (std::min)(static_cast<size_t>(Grid::GetColumn(part)), count - 1);
                size_t span = (std::min)(static_cast<size_t>(Grid::GetColumnSpan(part)), count - first);
                double least = LeastWidth(child);
                if (span == 1) columns[first] = (std::max)(columns[first], least);
                else spanning.emplace_back(part, least);
            }
            for (auto const& [part, least] : spanning)
            {
                size_t first = (std::min)(static_cast<size_t>(Grid::GetColumn(part)), count - 1);
                size_t last = (std::min)(first + Grid::GetColumnSpan(part), count) - 1;
                double held = grid.ColumnSpacing() * static_cast<double>(last - first);
                for (size_t index = first; index <= last; ++index) held += columns[index];
                if (least > held) columns[last] += least - held;
            }
            double width = grid.ColumnSpacing() * static_cast<double>(count - 1);
            for (double column : columns) width += column;
            return margin + Sides(grid.Padding()) + width;
        }
        // Other elements (bars, images without a width) stretch to their room.
        return margin;
    }

    bool MainWindow::TreemapActive() const noexcept
    {
        return m_visualizationMode == diskit::renderer::Mode::Treemap;
    }

    bool MainWindow::MemberPageOpen() const
    {
        // As UpdateAggregateControls presents the group: File Types hides it.
        return m_aggregatePage.pages > 0 && !m_fileTypeMode;
    }

    bool MainWindow::AggregateListShown() const
    {
        return TreemapActive() && MemberPageOpen();
    }

    void MainWindow::SetVisualizationMode(diskit::renderer::Mode mode)
    {
        DISKIT_BENCHMARK_SPAN("mode.switch");
        bool treemap = mode == diskit::renderer::Mode::Treemap;
        bool changed = m_visualizationMode != mode || m_treeWorkspace->Enabled() != treemap;
        if (changed)
        {
            // Clear the previous mode's linked hover before switching surfaces.
            SetHoveredVisualizationNode(UINT32_MAX, false);
            m_visualizationMode = mode;
        }
        SunburstButton().IsChecked(!treemap);
        TreemapButton().IsChecked(treemap);
        if (!changed) return;
        // Leaving Treemap retries a layout save that failed, as its report says.
        if (!treemap) SaveWorkspacePreferences();
        // The shared workspace corresponds to Treemap only, never Sunburst.
        m_treeWorkspace->SetEnabled(treemap);
        // An Open or Reveal asked for in the other chart is not acted on.
        ++m_chartInspection;
        DependencyObject focused{ nullptr };
        if (auto root = VisualizationCanvas().XamlRoot())
        {
            focused = Input::FocusManager::GetFocusedElement(root).try_as<DependencyObject>();
        }
        ApplyWorkspaceLayout();
        // Focus in a pane the new chart hides (the Results list for the
        // Treemap, the tree or types list for the Sunburst) goes to the
        // chart, as F6 does, before the layout pass would move it on to the
        // window's first control, Volumes.
        for (auto element = focused; element; element = VisualTreeHelper::GetParent(element))
        {
            auto ui = element.try_as<UIElement>();
            if (!ui || ui.Visibility() != Visibility::Collapsed) continue;
            VisualizationCanvas().Focus(FocusState::Programmatic);
            break;
        }
        // Settle the new pane sizes first, so the map draws once at its size.
        if (auto content = Content()) content.UpdateLayout();
        DrawVisualization();
        // Ranked Items is dormant in the workspace; present the latest
        // snapshot with the colors just drawn. The toolbar leaves the
        // workspace's selection actions behind and follows the rows again.
        if (!treemap)
        {
            SetItemCommandsEnabled(false);
            // Outside AcceptSnapshot, so its unreadable-snapshot status here.
            try { UpdateRankedItems(); }
            catch (hresult_error const& error) { PresentSnapshotError(error); }
        }
        UpdateCapacityPresentation();
    }

    void MainWindow::ApplyWorkspaceLayout()
    {
        bool treemap = TreemapActive();
        WorkspaceUpper().Visibility(treemap ? Visibility::Visible : Visibility::Collapsed);
        WorkspaceHeightSplitter().Visibility(treemap ? Visibility::Visible : Visibility::Collapsed);
        UpdateTreemapGroupControls();
        // Gathered Items keeps the right column in the Treemap workspace,
        // where Ranked Items is dormant except for an open Smaller Objects
        // group's member page, stacked above Gathered Items.
        bool gathered = GatheredPaneShown();
        bool ranked = !treemap || AggregateListShown();
        bool rightColumn = ranked || gathered;
        RightColumn().Visibility(rightColumn ? Visibility::Visible : Visibility::Collapsed);
        RightPane().Visibility(ranked ? Visibility::Visible : Visibility::Collapsed);
        // Treemap shows only the group's bar and members; its list mode and
        // sort stay with Sunburst's Ranked Items.
        RankedHeader().Visibility(treemap ? Visibility::Collapsed : Visibility::Visible);
        AggregateBar().Margin(Thickness{ 14, treemap ? 8.0 : 0.0, 10, 6 });
        // The narrow Treemap column names the group's close command in its
        // tooltip and accessible name.
        hstring close{ treemap ? L"\x2715" : ps::Text("aggregate.close") };
        if (unbox_value_or<hstring>(AggregateCloseButton().Content(), L"") != close)
        {
            AggregateCloseButton().Content(box_value(close));
            hstring name{ treemap ? ps::Text("aggregate.collapse") : std::wstring{} };
            Automation::AutomationProperties::SetName(AggregateCloseButton(), name);
            ToolTipService::SetToolTip(AggregateCloseButton(), treemap ? box_value(name) : nullptr);
        }
        GatheredPane().Visibility(gathered ? Visibility::Visible : Visibility::Collapsed);
        GatheredPane().Margin(Thickness{ 0, ranked ? 8.0 : 0.0, 0, 0 });
        Grid::SetColumnSpan(ChartCard(), rightColumn ? 1 : 3);
        RightPaneSpacerColumn().Width(GridLengthHelper::FromPixels(rightColumn ? 12 : 0));
        // ApplyRightColumnSizes sets the column's width and its panes' rows.
        // The tree and File Types share the upper row where both panes' least
        // widths and the splitter fit, and take tabs otherwise.
        double width = WorkspaceLayout().ActualWidth();
        if (treemap) UpdatePaneMinimums();
        auto splitter = WorkspaceWidthSplitter();
        bool compact = treemap && width > 0 &&
            width < m_treePaneMinWidth + splitter.Width() + Sides(splitter.Margin()) + m_typesPaneMinWidth;
        // The bar's SelectedItem, not an item's IsSelected: during the bar's
        // SelectionChanged the chosen item did not read selected yet, so each
        // choice showed the previous tab's pane.
        bool typesTab = WorkspaceTabs().SelectedItem() == WorkspaceTypesTab();
        if (compact != m_workspaceCompact)
        {
            m_workspaceCompact = compact;
            // Keep keyboard focus inside the visible upper pane.
            if (compact && typesTab)
            {
                WorkspaceTabs().SelectedItem(WorkspaceTreeTab());
                typesTab = false;
            }
        }
        bool showTypes = compact && typesTab;
        WorkspaceTabs().Visibility(compact ? Visibility::Visible : Visibility::Collapsed);
        WorkspaceTreePane().Visibility(!compact || !showTypes ? Visibility::Visible : Visibility::Collapsed);
        WorkspaceTypesPane().Visibility(!compact || showTypes ? Visibility::Visible : Visibility::Collapsed);
        WorkspaceWidthSplitter().Visibility(compact ? Visibility::Collapsed : Visibility::Visible);
        Grid::SetColumnSpan(WorkspaceTreePane(), compact ? 3 : 1);
        Grid::SetColumn(WorkspaceTypesPane(), compact ? 0 : 2);
        Grid::SetColumnSpan(WorkspaceTypesPane(), compact ? 3 : 1);
        ApplyWorkspaceFractions();
        ApplyRightColumnSizes();
        ApplyWorkspaceMinimums();
    }

    void MainWindow::ApplyWorkspaceFractions()
    {
        // The splitters' fractions share the room; a pane whose share is
        // short of its need takes its need as a fixed size and the other the
        // rest (a star row's or column's minimum is not taken from the other
        // star, which overran the window).
        bool treemap = TreemapActive();
        auto star = [](double value) { return GridLengthHelper::FromValueAndType(value, GridUnitType::Star); };
        auto pixels = [](double value) { return GridLengthHelper::FromPixels(value); };
        // Pixel sizes change past half a DIP; star shares are fractions, so
        // any change counts (a 0.5 tolerance had kept a stale star share).
        auto differs = [](GridLength const& current, GridLength const& length) {
            return current.GridUnitType != length.GridUnitType ||
                std::abs(current.Value - length.Value) > (length.GridUnitType == GridUnitType::Star ? 1e-6 : 0.5);
        };
        auto applyRow = [&differs](RowDefinition const& definition, GridLength const& length) {
            auto current = definition.Height();
            if (differs(current, length)) definition.Height(length);
        };
        auto applyColumn = [&differs](ColumnDefinition const& definition, GridLength const& length) {
            auto current = definition.Width();
            if (differs(current, length)) definition.Width(length);
        };
        auto thumb = WorkspaceHeightSplitter();
        double rows = WorkspaceLayout().ActualHeight() - thumb.Height() - Ends(thumb.Margin());
        bool upperShort = treemap && m_upperFraction * rows < m_upperMinHeight;
        bool chartShort = treemap && !upperShort && (1.0 - m_upperFraction) * rows < m_chartMinHeight;
        applyRow(WorkspaceUpperRow(), !treemap ? pixels(0) : upperShort ? pixels(m_upperMinHeight) : chartShort ? star(1) : star(m_upperFraction));
        applyRow(WorkspaceChartRow(), !treemap ? star(1) : chartShort ? pixels(m_chartMinHeight) : upperShort ? star(1) : star(1.0 - m_upperFraction));
        auto splitter = WorkspaceWidthSplitter();
        double columns = WorkspaceUpper().ActualWidth() - splitter.Width() - Sides(splitter.Margin());
        bool treeShort = !m_workspaceCompact && m_treeFraction * columns < m_treePaneMinWidth;
        bool typesShort = !m_workspaceCompact && !treeShort && (1.0 - m_treeFraction) * columns < m_typesPaneMinWidth;
        applyColumn(WorkspaceTreeColumn(), m_workspaceCompact ? star(1) : treeShort ? pixels(m_treePaneMinWidth) : typesShort ? star(1) : star(m_treeFraction));
        applyColumn(WorkspaceTypesColumn(), m_workspaceCompact ? pixels(0) : typesShort ? pixels(m_typesPaneMinWidth) : treeShort ? star(1) : star(1.0 - m_treeFraction));
        wchar_t upper[16]{};
        wchar_t tree[16]{};
        swprintf_s(upper, L"%.0f", m_upperFraction * 100.0);
        swprintf_s(tree, L"%.0f", m_treeFraction * 100.0);
        Automation::AutomationProperties::SetItemStatus(
            WorkspaceHeightSplitter(), ps::Format("workspace.resize-height-value", { { L"percent", upper } }));
        Automation::AutomationProperties::SetItemStatus(
            WorkspaceWidthSplitter(), ps::Format("workspace.resize-width-value", { { L"percent", tree } }));
    }

    // The workspace's rows keep their panes' needs: the chart card its
    // controls and the chart's own need beside the right column's panes, and
    // the Treemap's upper row its pane's controls and one row. The window
    // keeps the page's need as its minimum (WindowNeed), so the page never
    // scrolls (M12).
    void MainWindow::ApplyWorkspaceMinimums()
    {
        bool treemap = TreemapActive();
        // Everything in a row but the part that stretches: headers, tabs,
        // group bar, summary, padding.
        auto fixedPart = [](FrameworkElement const& outer, FrameworkElement const& stretching) {
            return (std::max)(0.0, outer.ActualHeight() - stretching.ActualHeight());
        };
        double chart = fixedPart(ChartCard(), VisualizationCanvas()) + ChartNeed();
        if (MFTPreparationOverlay().Visibility() == Visibility::Visible)
        {
            MFTPreparationOverlay().Measure({ Unbounded, Unbounded });
            chart = (std::max)(chart, fixedPart(ChartCard(), VisualizationCanvas()) + MFTPreparationOverlay().DesiredSize().Height);
        }
        // A pane's rows but its stretching one, from their desired heights,
        // which a row too short for them does not cut (the rows' actual
        // heights did, so a pane shown in a short row kept no room for its list).
        auto paneFixed = [](Border const& pane) {
            auto grid = pane.Child().as<Grid>();
            auto rows = grid.RowDefinitions();
            std::vector<double> heights((std::max)(rows.Size(), 1u), 0.0);
            for (auto const& child : grid.Children())
            {
                uint32_t row = (std::min)(static_cast<uint32_t>(Grid::GetRow(child.as<FrameworkElement>())), static_cast<uint32_t>(heights.size() - 1));
                if (child.Visibility() != Visibility::Visible || (row < rows.Size() && rows.GetAt(row).Height().GridUnitType == GridUnitType::Star)) continue;
                heights[row] = (std::max)(heights[row], static_cast<double>(child.DesiredSize().Height));
            }
            double height = grid.RowSpacing() * static_cast<double>(heights.size() - 1) + Ends(grid.Padding()) + Ends(pane.Padding()) +
                Ends(pane.BorderThickness());
            for (double row : heights) height += row;
            return height;
        };
        double upper = 0;
        if (treemap)
        {
            if (WorkspaceTreePane().Visibility() == Visibility::Visible)
            {
                upper = fixedPart(WorkspaceUpper(), WorkspaceTreePane()) + paneFixed(WorkspaceTreePane()) +
                    FirstRowHeight(FindDescendant<ListViewBase>(WorkspaceTree()));
            }
            if (WorkspaceTypesPane().Visibility() == Visibility::Visible)
            {
                upper = (std::max)(upper, fixedPart(WorkspaceUpper(), WorkspaceTypesPane()) + paneFixed(WorkspaceTypesPane()) +
                    FirstRowHeight(WorkspaceTypesList()));
            }
        }
        // The panes beside the chart keep their own needs.
        chart = std::ceil((std::max)(chart, m_rankedMinHeight + m_gatheredMinHeight));
        upper = std::ceil(upper);
        if (std::abs(m_upperMinHeight - upper) < 0.5 && std::abs(m_chartMinHeight - chart) < 0.5) return;
        m_upperMinHeight = upper;
        m_chartMinHeight = chart;
        ApplyWorkspaceFractions();
    }

    double MainWindow::SunburstCenterNeed(uint32_t nameLines)
    {
        // The name, the widest size the format gives (so the need does not
        // move as the user navigates) and the parent line, inside the
        // button's padding, as a circle around that block. The parent line
        // (the parent link or the root's label) wraps between its words
        // inside 80% of the circle (UpdateSunburstCenter).
        double widest = WidestSizeWidth(SunburstCenterSize());
        double word = 0;
        for (auto const& label : { ps::Format("navigation.parent-arrow", { { L"label", ps::Text("navigation.parent-short") } }),
                 ps::Text("chart.current-root") })
        {
            word = (std::max)(word, LeastWrapWidth(SunburstCenterParent(), label));
        }
        double line = TextSize(SunburstCenterName(), L"Xg").Height;
        double sizeLine = TextSize(SunburstCenterSize(), L"Xg").Height;
        double parentLine = TextSize(SunburstCenterParent(), L"Xg").Height;
        auto padding = SunburstCenterButton().Padding();
        double height = line * nameLines + sizeLine + parentLine + SunburstCenterLabels().Spacing() * 2 + Ends(padding);
        return std::ceil((std::max)(std::hypot(widest + Sides(padding), height), word / 0.8));
    }

    double MainWindow::ChartNeed()
    {
        if (!TreemapActive())
        {
            // The centre takes this share of the chart's shorter side
            // (UpdateSunburstCenter); the rings take the rest.
            return std::ceil(SunburstCenterNeed(1) / 0.22);
        }
        // simplified: the map keeps room for one tile holding one label line
        // in the map's label font (MapLabelFontSize), inside the shared label inset (4 DIPs a
        // side), as a square twice that line; a name too long for it is left
        // unlabelled, as at any size. Ceiling: no label width is reserved; the
        // upgrade measures the view folder's label.
        TextBlock font;
        font.FontFamily(Media::FontFamily(L"Segoe UI"));
        font.FontSize(12);
        return 2.0 * (TextSize(font, L"Xg").Height + 8.0);
    }

    double MainWindow::TreePaneMinimumWidth()
    {
        auto pane = WorkspaceTreePane();
        auto grid = pane.Child().as<Grid>();
        auto header = WorkspaceTreeHeader();
        double width = Sides(header.Margin()) + Natural(TreeNameSortButton()) + header.ColumnSpacing() * 2 +
            m_treePercentWidth + m_treeSizeWidth;
        auto footer = TreeFooter();
        width = (std::max)(width, Sides(footer.Margin()) + LeastTextWidth(TreeStatusText()));
        if (TreeRevealFailure().Visibility() == Visibility::Visible)
        {
            auto failure = TreeRevealFailure();
            width = (std::max)(width, Sides(failure.Margin()) + LeastTextWidth(TreeRevealErrorText()) + failure.ColumnSpacing() +
                Natural(TreeRevealRetryButton()));
        }
        return std::ceil(width + Sides(grid.Padding()) + Sides(pane.BorderThickness()));
    }

    void MainWindow::UpdatePaneMinimums()
    {
        // A hidden pane's rows are not realized, so it keeps the need last
        // read while it showed; its rows realize after the layout that shows
        // it, and WindowNeed reads it again then.
        bool upper = WorkspaceUpper().Visibility() == Visibility::Visible;
        if (m_treePaneMinWidth == 0 || (upper && WorkspaceTreePane().Visibility() == Visibility::Visible))
        {
            m_treePaneMinWidth = TreePaneMinimumWidth();
        }
        if (m_typesPaneMinWidth == 0 || (upper && WorkspaceTypesPane().Visibility() == Visibility::Visible))
        {
            m_typesPaneMinWidth = TypesPaneMinimumWidth();
        }
    }

    double MainWindow::TypesPaneMinimumWidth()
    {
        auto pane = WorkspaceTypesPane();
        auto grid = pane.Child().as<Grid>();
        auto clear = WorkspaceTypesClearButton();
        // Stacked (StackWhenNarrow), the header's title and Clear take a row
        // each; Clear's label wraps between words.
        double width = (std::max)({ LeastTextWidth(WorkspaceTypesTitleText()),
            Sides(clear.Padding()) + Sides(clear.BorderThickness()) + LeastTextWidth(WorkspaceTypesClearText()),
            LeastTextWidth(WorkspaceTypesScope()), LeastTextWidth(WorkspaceTypesLegend()), Natural(WorkspaceTypesRetryButton()) });
        width += Sides(WorkspaceTypesTop().Margin());
        width = (std::max)(width, FirstRowWidth(WorkspaceTypesList()));
        return std::ceil(width + Sides(grid.Padding()) + Sides(pane.BorderThickness()));
    }

    double MainWindow::ChartCardMinimumWidth()
    {
        auto card = ChartCard();
        double width = ChartNeed();
        if (MFTPreparationOverlay().Visibility() == Visibility::Visible) width = (std::max)(width, Natural(MFTPreparationOverlay()));
        auto bar = TreemapGroupBar();
        if (bar.Visibility() == Visibility::Visible)
        {
            // Stacked (LayoutTreemapGroupBar): the label, the toggles and the
            // type pages a row each; the page text shows the page's position
            // alone, or trims while no type page shows.
            double spacing = bar.ColumnSpacing();
            double pages = 0;
            if (TreemapGroupPager().Visibility() == Visibility::Visible)
            {
                pages = Natural(TreemapGroupTypeSelector()) +
                    (m_groupPagePosition.empty() ? LeastTextWidth(TreemapGroupPageText()) : TextSize(TreemapGroupPageText(), m_groupPagePosition).Width) +
                    Natural(TreemapGroupPreviousButton()) + Natural(TreemapGroupNextButton()) + TreemapGroupPager().ColumnSpacing() * 3;
            }
            width = (std::max)(width, Sides(bar.Margin()) + (std::max)({ Natural(TreemapGroupLabel()),
                Natural(TreemapGroupHierarchyButton()) + spacing + Natural(TreemapGroupFileTypeButton()), pages }));
        }
        auto summary = VisualizationSummary().Parent().as<Grid>();
        width = (std::max)(width, Sides(summary.Margin()) + LeastTextWidth(VisualizationSummary()) + summary.ColumnSpacing() +
            Natural(HiddenDepthIndicator()));
        auto capacity = CapacityPanel();
        if (capacity.Visibility() == Visibility::Visible)
        {
            // Two legend columns when wrapped (LayoutCapacityLegend).
            auto legend = CapacityLegend().Children();
            double legendWidth = 0;
            if (legend.Size() == 4)
            {
                legendWidth = (std::max)(Natural(legend.GetAt(0)), Natural(legend.GetAt(2))) + CapacityLegend().ColumnSpacing() +
                    (std::max)(Natural(legend.GetAt(1)), Natural(legend.GetAt(3)));
            }
            auto title = CapacityTitle().Parent().as<Grid>();
            width = (std::max)(width, Sides(capacity.Margin()) + (std::max)({ Natural(CapacityTitle()) + title.ColumnSpacing(),
                legendWidth, LeastTextWidth(CapacityOverlapText()) }));
        }
        return std::ceil(width + Sides(card.Padding()) + Sides(card.BorderThickness()));
    }

    winrt::Windows::Foundation::Size MainWindow::WindowNeed()
    {
        if (OverviewLayout().Visibility() == Visibility::Visible)
        {
            auto page = OverviewLayout();
            auto padding = page.Padding();
            auto choose = OverviewChooseCard();
            auto chooseStack = choose.Child().as<Panel>();
            double chooseWidth = 0;
            for (auto const& child : chooseStack.Children())
            {
                auto text = child.try_as<TextBlock>();
                chooseWidth = (std::max)(chooseWidth, text ? LeastTextWidth(text) : Natural(child));
            }
            auto access = OverviewAccessCard();
            double accessWidth = 0;
            for (auto const& child : access.Child().as<Panel>().Children())
            {
                if (auto text = child.try_as<TextBlock>())
                {
                    accessWidth = (std::max)(accessWidth, LeastTextWidth(text));
                }
                else if (auto row = child.try_as<Grid>())
                {
                    // A toggle's label wraps beside its switch.
                    double rowWidth = row.ColumnSpacing() + Sides(row.Margin());
                    for (auto const& part : row.Children())
                    {
                        auto label = part.try_as<TextBlock>();
                        rowWidth += label ? LeastTextWidth(label) : Natural(part);
                    }
                    accessWidth = (std::max)(accessWidth, rowWidth);
                }
            }
            auto cardChrome = [](Border const& card) { return Sides(card.Padding()) + Sides(card.BorderThickness()); };
            // The cards' columns share the row by their stars, so the row is
            // wide enough that each card's share holds its need.
            auto columns = OverviewCards().ColumnDefinitions();
            double stars = columns.GetAt(0).Width().Value + columns.GetAt(1).Width().Value;
            auto share = [&columns, stars](Border const& card) { return columns.GetAt(Grid::GetColumn(card)).Width().Value / stars; };
            double cards = OverviewCards().ColumnSpacing() + (std::max)(
                (chooseWidth + cardChrome(choose)) / share(choose), (accessWidth + cardChrome(access)) / share(access));
            auto header = OverviewTitleGroup().Parent().as<Grid>();
            double heading = Natural(OverviewTitleGroup()) + header.ColumnSpacing() + Natural(OverviewProductGroup());
            // One volume card per row; the list scrolls inside itself and
            // keeps its first card in view.
            double volume = 0;
            double firstVolume = 0;
            for (auto const& card : VolumeRows().Children())
            {
                volume = (std::max)(volume, LeastWidth(card));
                if (firstVolume == 0) firstVolume = card.as<FrameworkElement>().ActualHeight();
            }
            double width = Sides(padding) + (std::max)({ heading, cards, volume });
            double height = Ends(padding) + page.RowSpacing() * 2 + OverviewHeader().ActualHeight() + OverviewCards().ActualHeight() +
                OverviewLocationsText().ActualHeight() + OverviewLocationsText().Parent().as<Grid>().RowSpacing() + firstVolume;
            return { static_cast<float>(std::ceil(width)), static_cast<float>(std::ceil(height)) };
        }
        auto page = ResultsLayout();
        if (page.Visibility() != Visibility::Visible) return {};
        if (TreemapActive())
        {
            // A pane's need read again, its rows now realized, can change
            // whether the tree and types share tabs.
            double tree = m_treePaneMinWidth, types = m_typesPaneMinWidth;
            UpdatePaneMinimums();
            if (tree != m_treePaneMinWidth || types != m_typesPaneMinWidth) ApplyWorkspaceLayout();
        }
        m_chartCardMinWidth = ChartCardMinimumWidth();
        ApplyRightColumnSizes();
        ApplyWorkspaceMinimums();
        bool treemap = TreemapActive();
        // The commands wrap until each has a row (LayoutResultCommands).
        double commands = Natural(MetricGroup());
        for (auto const& child : ResultCommandBar().Children()) commands = (std::max)(commands, Natural(child));
        auto navigation = ResultNavigationBar();
        auto crumb = BreadcrumbText().Parent().as<Border>();
        double path = Natural(BackButton()) + Natural(ForwardButton()) + Natural(ParentButton()) + Natural(SunburstButton().Parent().as<UIElement>()) +
            navigation.ColumnSpacing() * 4 + Sides(crumb.Padding()) + Sides(crumb.Margin()) + LeastTextWidth(BreadcrumbText());
        auto status = ResultStatusBar();
        auto statusRow = status.Child().as<Grid>();
        double state = Sides(status.Padding()) + statusRow.ColumnSpacing() * 4 + Natural(StateIcon()) + LeastTextWidth(StateText()) +
            LeastTextWidth(ProgressText()) + Natural(ScanProgress()) + Natural(IssuesButton());
        double lower = m_chartCardMinWidth + (RightColumn().Visibility() == Visibility::Visible
            ? RightPaneSpacerColumn().Width().Value + m_rightColumnMinWidth : 0.0);
        double upper = 0;
        if (treemap)
        {
            upper = (std::max)(m_treePaneMinWidth, m_typesPaneMinWidth);
            if (WorkspaceTabs().Visibility() == Visibility::Visible) upper = (std::max)(upper, Natural(WorkspaceTabs()));
        }
        double width = Sides(page.Padding()) + (std::max)({ commands, path, state, lower, upper });
        // The rows around the workspace as laid out at this width (they wrap),
        // which is the page less the workspace's row.
        double surroundings = (std::max)(0.0, page.ActualHeight() - LayoutInformation::GetLayoutSlot(WorkspaceLayout()).Height);
        auto thumb = WorkspaceHeightSplitter();
        double splitter = treemap ? thumb.Height() + Ends(thumb.Margin()) : 0.0;
        double height = surroundings + m_upperMinHeight + splitter + m_chartMinHeight;
        return { static_cast<float>(std::ceil(width)), static_cast<float>(std::ceil(height)) };
    }

    void MainWindow::RequestWindowMinimum()
    {
        if (m_windowMinimumQueued) return;
        m_windowMinimumQueued = true;
        DispatcherQueue().TryEnqueue(Microsoft::UI::Dispatching::DispatcherQueuePriority::Low, [weak = get_weak()] {
            if (auto window = weak.get())
            {
                window->m_windowMinimumQueued = false;
                window->ApplyWindowMinimum();
            }
        });
    }

    void MainWindow::ApplyWindowMinimum()
    {
        // A closed window has no AppWindow: a request it queued can still run.
        auto appWindow = AppWindow();
        if (!appWindow) return;
        auto presenter = appWindow.Presenter().try_as<Microsoft::UI::Windowing::OverlappedPresenter>();
        auto root = RootLayout().XamlRoot();
        HWND window{};
        auto native = this->try_as<::IWindowNative>();
        // No presenter, root or handle: the window is opening or closing.
        if (!presenter || !root || !native || FAILED(native->get_WindowHandle(&window)) || !window || IsIconic(window)) return;
        auto need = WindowNeed();
        if (need.Width <= 0 || need.Height <= 0) return;
        double scale = root.RasterizationScale();
        RECT outer{}, client{};
        if (!GetWindowRect(window, &outer) || !GetClientRect(window, &client) || client.right <= 0 || client.bottom <= 0) return;
        // The presenter takes the whole window in physical pixels; the screen
        // does not cap it (a large text size may need more than one screen).
        SIZE minimum{ static_cast<LONG>(std::ceil(need.Width * scale)) + (outer.right - outer.left) - client.right,
            static_cast<LONG>(std::ceil(need.Height * scale)) + (outer.bottom - outer.top) - client.bottom };
        if (minimum.cx == m_windowMinimum.cx && minimum.cy == m_windowMinimum.cy) return;
        m_windowMinimum = minimum;
        presenter.PreferredMinimumWidth(minimum.cx);
        presenter.PreferredMinimumHeight(minimum.cy);
        // A window smaller than its need grows to it.
        auto size = appWindow.Size();
        if (presenter.State() == Microsoft::UI::Windowing::OverlappedPresenterState::Restored &&
            (size.Width < minimum.cx || size.Height < minimum.cy))
        {
            appWindow.Resize({ (std::max)(size.Width, static_cast<int32_t>(minimum.cx)), (std::max)(size.Height, static_cast<int32_t>(minimum.cy)) });
        }
    }

    void MainWindow::LoadWorkspacePreferences()
    {
        auto directory = PreferencePath();
        if (directory.empty()) return;
        auto file = directory + L"\\winui-treemap.ini";
        // GetPrivateProfileStringW cannot tell an unreadable file from a
        // missing one, so open it first. No file yet is the usual first run;
        // a file that cannot be read keeps the default layout and is
        // reported, as GTK does. A missing or unparseable value
        // still falls back silently.
        HANDLE handle = CreateFileW(file.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (handle == INVALID_HANDLE_VALUE)
        {
            DWORD error = GetLastError();
            if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) return;
            // Presented on the first Treemap draw; a later save clears it.
            m_workspacePreferenceError = ps::Format("workspace.layout-load-failed",
                { { L"path", file }, { L"reason", Reason(error) } });
            return;
        }
        CloseHandle(handle);
        wchar_t value[64]{};
        auto read = [&](wchar_t const* key, double fallback) {
            GetPrivateProfileStringW(L"Workspace", key, L"", value, 64, file.c_str());
            wchar_t* end = nullptr;
            double parsed = std::wcstod(value, &end);
            return end && end != value && *end == L'\0' ? Bounded(parsed, fallback) : fallback;
        };
        m_upperFraction = read(L"upperFraction", 0.45);
        m_treeFraction = read(L"treeFraction", 0.70);
    }

    void MainWindow::SaveWorkspacePreferences()
    {
        if (!m_workspacePreferencesDirty) return;
        // The path and Windows error of the step that failed, if any.
        std::wstring path = L"%LOCALAPPDATA%";
        DWORD error = ERROR_SUCCESS;
        auto directory = PreferencePath();
        if (directory.empty()) error = GetLastError();
        else
        {
            path = directory;
            // An existing folder is fine; a file of that name fails the write.
            if (!CreateDirectoryW(directory.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS)
            {
                error = GetLastError();
            }
        }
        if (error == ERROR_SUCCESS)
        {
            path = directory + L"\\winui-treemap.ini";
            wchar_t upper[32]{};
            wchar_t tree[32]{};
            swprintf_s(upper, L"%.4f", m_upperFraction);
            swprintf_s(tree, L"%.4f", m_treeFraction);
            // One section write carries both keys, so a failed save leaves the
            // previous pair whole and startup never restores a mixed pair.
            std::wstring section = std::wstring(L"upperFraction=") + upper;
            section.push_back(L'\0');
            section += std::wstring(L"treeFraction=") + tree;
            section.push_back(L'\0');
            bool written = WritePrivateProfileSectionW(L"Workspace", section.c_str(), path.c_str());
            if (!written) error = GetLastError();
        }
        if (error == ERROR_SUCCESS)
        {
            m_workspacePreferencesDirty = false;
            m_workspaceSaveFailed = false;
            if (m_workspacePreferenceError.empty()) return;
            m_workspacePreferenceError.clear();
        }
        else
        {
            // The dirty bit stays set, so the next adjustment or leaving
            // Treemap retries. The first failure since the last save is
            // reported once, with its path, until a save succeeds; it
            // replaces a load failure's report.
            if (m_workspaceSaveFailed) return;
            m_workspaceSaveFailed = true;
            m_workspacePreferenceError = ps::Format("workspace.layout-save-failed",
                { { L"path", path }, { L"reason", Reason(error) } });
        }
        // The tree status line shows it whenever no selection disclosure does;
        // Sunburst presents it on the next Treemap draw.
        if (TreemapActive()) UpdateTreemapSelection();
    }

    void MainWindow::AdjustWorkspaceFraction(bool height, double delta, bool save)
    {
        double& fraction = height ? m_upperFraction : m_treeFraction;
        double next = std::clamp(fraction + delta, MinimumFraction, MaximumFraction);
        if (next != fraction)
        {
            fraction = next;
            m_workspacePreferencesDirty = true;
            ApplyWorkspaceFractions();
        }
        if (save) SaveWorkspacePreferences();
    }

    uint32_t MainWindow::HitVisualization(float x, float y) const
    {
        // A resize preview has no current geometry to hit, and a failed paint
        // may show other geometry than the hits.
        if (m_resizePreview || m_mapPaintFailed) return UINT32_MAX;
        if (TreemapActive()) return m_productTreemap.Hit(x, y).value_or(UINT32_MAX);
        return m_productSunburst.Hit(x, y).value_or(UINT32_MAX);
    }

    void MainWindow::DrawTreemap(float width, float height)
    {
        m_treemapFills.clear();
        m_treemapBorders.clear();
        m_labelLayouts.clear();
        m_selectionOutlineDrawn = false;
        uint64_t draw = ++m_labelDraw;
        // A new Windows text size starts the labels' formats and measures again.
        if (float size = MapLabelFontSize(); size != m_labelFontSize)
        {
            m_labelFontSize = size;
            m_labelFormat = nullptr;
            m_strongLabelFormat = nullptr;
            for (auto& measuredLabels : m_measuredLabels) measuredLabels.clear();
        }
        m_measuredItems.clear();
        auto strong = [](diskit::renderer::Item const& item) {
            return item.depth == 0 || item.kind == L"directory" || item.kind == L"fileTypeGroup";
        };
        // Native measurement of exactly the literal text painted later.
#ifdef DISKIT_WORKSPACE_BENCHMARK
        double benchmarkBuild = diskit::benchmark::Now();
#endif
        m_productTreemap.Build(m_visualizationItems, width, height,
            [&](diskit::renderer::Item const& item, diskit::product::TreemapRegion const& region)
                -> std::optional<diskit::product::LabelSize> {
                if (region.itemIndex != 0 && (region.bounds.width < 24.0f || region.bounds.height < 14.0f))
                {
                    return std::nullopt;
                }
                bool semibold = strong(item);
                auto label = ps::Format("chart.item-size-help",
                    { { L"name", ItemName(item) }, { L"bytes", FormatBytes(item.bytes) } });
                // Redraws (resizes, mode switches) measure the same text again.
                auto& measuredLabels = m_measuredLabels[semibold ? 1 : 0];
                auto found = measuredLabels.find(label);
                if (found == measuredLabels.end())
                {
                    auto layout = LabelLayout(label, semibold);
                    if (!layout) return std::nullopt;
                    DWRITE_TEXT_METRICS metrics{};
                    check_hresult(layout->GetMetrics(&metrics));
                    found = measuredLabels.emplace(std::move(label), MeasuredLabel{ layout, {
                        std::ceil(metrics.widthIncludingTrailingWhitespace), std::ceil(metrics.height) } }).first;
                }
                found->second.draw = draw;
                m_measuredItems.emplace_back(item.id, found->second.layout);
                return found->second.size;
            });
        // Keep only the labels of this draw.
        for (auto& measuredLabels : m_measuredLabels)
        {
            std::erase_if(measuredLabels, [draw](auto const& entry) { return entry.second.draw != draw; });
        }
#ifdef DISKIT_WORKSPACE_BENCHMARK
        diskit::benchmark::Record("treemap.build", diskit::benchmark::Now() - benchmarkBuild);
#endif
        DISKIT_BENCHMARK_SPAN("treemap.paint");

        // simplified: every block and border of the shared projection is
        // painted, with no native shape cap; the scanner's 10,000-item
        // presentation limit bounds the work.
        uint32_t drawn = 0;
        auto regions = m_productTreemap.Regions();
        // A neutral fill under each directory shows its own allocation as part
        // of that directory; then leaf blocks, directory borders, labels and
        // the outline. Fills never change the shared geometry or hit targets.
        auto visible = [](auto const& region) { return region.bounds.width >= 0.5f && region.bounds.height >= 0.5f; };
        for (uint32_t index = 0; index < regions.size(); ++index)
        {
            if (regions[index].container && visible(regions[index])) m_treemapFills.push_back(index);
        }
        for (auto const& region : regions)
        {
            if (region.container || !visible(region)) continue;
            m_renderedIndex.emplace(region.id, m_renderedRegions.size());
            m_renderedRegions.push_back(RenderedRegion{ region.id, region.color,
                { region.id, static_cast<uint32_t>(region.itemIndex), region.bounds, 0, 0, 0, 0, region.color, false },
                nullptr, region.hiddenDepth > 0 });
            ++drawn;
        }
        // Shared hits accept the border of any container with area, so each
        // such container keeps its border, however small.
        for (uint32_t index = 0; index < regions.size(); ++index)
        {
            auto const& bounds = regions[index].bounds;
            if (!regions[index].container || !(bounds.width > 0 && bounds.height > 0)) continue;
            m_treemapBorders.push_back(index);
            ++drawn;
        }
        // Each item is measured once; placed labels look theirs up by id.
        std::sort(m_measuredItems.begin(), m_measuredItems.end(),
            [](auto const& left, auto const& right) { return left.first < right.first; });
        for (auto const& label : m_productTreemap.Labels())
        {
            auto found = std::lower_bound(m_measuredItems.begin(), m_measuredItems.end(), label.id,
                [](auto const& entry, uint32_t id) { return entry.first < id; });
            if (found != m_measuredItems.end() && found->first == label.id) m_labelLayouts.emplace(*found);
        }
        m_measuredItems.clear();
        m_treemapDrawn = true;
        UpdateTreemapSelection();
        ApplyTreemapTypeEmphasis();

        VisualizationSummary().Text(ps::Format("chart.summary", {
            { L"chart", ps::Text("chart.mode") },
            { L"regions", ps::Count("chart.region-count", regions.size()) },
            { L"shapes", ps::Count("chart.shape-count", drawn) } }));
    }

    void MainWindow::UpdateTreemapSelection()
    {
        DISKIT_BENCHMARK_SPAN("treemap.selection");
        m_selectionOutline = {};
        m_selectionOutlineDrawn = false;
        if (TreemapActive() && m_treeWorkspace->Enabled() && m_selectedNode != UINT32_MAX)
        {
            auto const& ancestry = m_treeWorkspace->SelectionAncestry();
            bool current = !ancestry.empty() && ancestry.back() == m_selectedNode;
            m_selectionOutline = m_productTreemap.Selection(
                m_selectedNode,
                current ? std::span<uint32_t const>(ancestry) : std::span<uint32_t const>());
        }
        bool visible = m_selectionOutline.representation != 0;
        std::wstring disclosure;
        if (TreemapActive() && m_selectedNode != UINT32_MAX && m_treeWorkspace->Enabled())
        {
            if (m_selectionOutline.representation == 0)
            {
                disclosure = ps::Text("workspace.unrepresented");
            }
            else if (m_selectionOutline.representation == 2)
            {
                auto represented = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
                    [this](auto const& item) { return item.id == m_selectionOutline.represented_id; });
                disclosure = ps::Format("workspace.containing-outline", {
                    { L"name", represented != m_visualizationItems.end() ? ItemName(*represented) : std::wstring() } });
            }
        }
        // An unsaved layout stays reported until a save succeeds.
        if (disclosure.empty() && !m_workspacePreferenceError.empty()) disclosure = m_workspacePreferenceError;
        TreeStatusText().Text(disclosure);
        Automation::AutomationProperties::SetName(TreeStatusText(), disclosure);
        // Dimming and the outline are painted from the shared region; geometry
        // and hit targets stay unchanged.
        m_selectionOutlineDrawn = visible && m_treemapDrawn;
        PaintMapSelection();
    }

    std::optional<uint32_t> MainWindow::TreeNodeID(TreeViewNode const& node) const
    {
        if (!node || !node.Content()) return std::nullopt;
        auto key = unbox_value_or<uint64_t>(node.Content(), PagerBit);
        if (key & PagerBit) return std::nullopt;
        return static_cast<uint32_t>(key);
    }

    TreeViewNode MainWindow::TreeNodeFromSource(winrt::Windows::Foundation::IInspectable const& source, bool chevron)
    {
        // The whole row counts, as for the native selection: only the row's
        // content grid did, which the row centres vertically, so a press in
        // the bands above and below its text selected natively without the
        // shared click and a hover there read as off the rows.
        // Without `chevron`, a press on the native chevron keeps its
        // expand/collapse meaning.
        for (auto element = source.try_as<DependencyObject>(); element; element = VisualTreeHelper::GetParent(element))
        {
            if (auto container = element.try_as<TreeViewItem>()) return WorkspaceTree().NodeFromContainer(container);
            auto named = element.try_as<FrameworkElement>();
            if (!chevron && named && named.Name() == L"ExpandCollapseChevron") return nullptr;
        }
        return nullptr;
    }

    bool MainWindow::EnsureTreeList()
    {
        if (m_treeList) return true;
        // The TreeView's own virtualized list realizes row containers. Its
        // template exists only once the (initially collapsed) tree is measured.
        m_treeList = FindDescendant<ListView>(WorkspaceTree());
        if (!m_treeList) return false;
        m_treeList.ContainerContentChanging(
            [this](ListViewBase const&, ContainerContentChangingEventArgs const& args) {
                if (args.InRecycleQueue()) return;
                auto container = args.ItemContainer().try_as<TreeViewItem>();
                auto node = args.Item().try_as<TreeViewNode>();
                if (container && node) FillTreeContainer(container, node);
            });
        return true;
    }

    void MainWindow::InitializeWorkspaceTree()
    {
        auto tree = WorkspaceTree();
        tree.Loaded([this](auto&&, auto&&) { EnsureTreeList(); });
        // Realization can precede the hook above (for example when the tree
        // first appears after a mode switch); after every layout pass, fill any
        // realized row whose stamp is older than the current row presentation.
        tree.LayoutUpdated([this](auto&&, auto&&) {
            DISKIT_BENCHMARK_SPAN("tree.layoutUpdated");
            if (!TreemapActive() || !EnsureTreeList()) return;
            auto panel = m_treeList.ItemsPanelRoot();
            if (!panel) return;
            for (auto const& child : panel.Children())
            {
                auto container = child.try_as<TreeViewItem>();
                auto node = container ? WorkspaceTree().NodeFromContainer(container) : nullptr;
                if (!node) continue;
                auto stamp = unbox_value_or<hstring>(container.Tag(), L"");
                if (stamp != TreeRowStamp(node)) FillTreeContainer(container, node);
            }
        });
        tree.Expanding([this](TreeView const&, TreeViewExpandingEventArgs const& args) {
            if (m_applyingTree) return;
            auto id = TreeNodeID(args.Node());
            if (!id || !m_treeWorkspace->Command(1, *id)) RebuildTree();
        });
        tree.Collapsed([this](TreeView const&, TreeViewCollapsedEventArgs const& args) {
            if (m_applyingTree) return;
            auto id = TreeNodeID(args.Node());
            if (!id || !m_treeWorkspace->Command(0, *id)) RebuildTree();
        });
        // A double-click on a pager row loads one page (D13 decision). The
        // page can arrive between its presses and put another row under the
        // pointer, so within the double-click time after a pager asked for a
        // page no press selects, gathers, opens or pages.
        auto pagerPair = [this] { return GetTickCount64() - m_treePagerAt < GetDoubleClickTime(); };
        tree.ItemInvoked([this, pagerPair](TreeView const&, TreeViewItemInvokedEventArgs const& args) {
            // Invocation never toggles expansion; the disclosure control does.
            args.Handled(true);
            // A repeat invoke of the same row within the double-click time is
            // the pair's second press. Invoking any other row does nothing.
            auto node = args.InvokedItem().try_as<TreeViewNode>();
            uint64_t key = node ? unbox_value_or<uint64_t>(node.Content(), 0) : 0;
            uint64_t now = GetTickCount64();
            if (key == m_treeInvokedKey && now - m_treeInvokedAt < GetDoubleClickTime()) return;
            if (pagerPair()) return;
            m_treeInvokedKey = key;
            m_treeInvokedAt = now;
            OpenTreeNode(node, false, true);
        });
        tree.SelectionChanged([this](TreeView const&, TreeViewSelectionChangedEventArgs const&) {
            if (m_applyingTree || m_treePointerPressed) return;
            // Keyboard selection; pointer clicks use the shared click
            // command. A pager row has no filesystem identity to select.
            auto id = TreeNodeID(WorkspaceTree().SelectedNode());
            if (id && !m_treeWorkspace->Command(2, *id)) RebuildTree();
        });
        tree.AddHandler(UIElement::PointerPressedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, Input::PointerRoutedEventArgs const& args) {
                m_treePointerPressed = static_cast<bool>(TreeNodeFromSource(args.OriginalSource()));
            })), true);
        // A click on a row, also Space on the focused row (D15 decision).
        auto clickTreeRow = [this](TreeViewNode const& node, uint32_t id, bool keyboard) {
            if (GatherInput())
            {
                auto const& state = m_treeWorkspace->State();
                uint32_t selected = state && state->selected ? *state->selected : UINT32_MAX;
                // Selects at once; the toggle waits for a possible double-click.
                // The native single-select Ctrl-click clears an already
                // selected row; the rebuild restores the shared selection.
                if (!m_treeWorkspace->Command(2, id) || WorkspaceTree().SelectedNode() != node) RebuildTree();
                auto found = m_treeEntries.find(id);
                // A pointer Gather click that adds the row gathers the
                // selection with it, keeping a removed row selected; the
                // keyboard's adds or removes the row alone.
                if (keyboard || found == m_treeEntries.end()) RequestGather(id);
                else RequestChartGather(id, to_string(hstring(found->second.item.kind)), false, selected, false);
                return;
            }
            auto const& state = m_treeWorkspace->State();
            if (!keyboard && state && state->selected == id) DeselectAfterClick(id);
            if (!m_treeWorkspace->Command(7, id)) RebuildTree();
        };
        tree.AddHandler(UIElement::TappedEvent(),
            box_value(Input::TappedEventHandler([this, clickTreeRow, pagerPair](auto&&, Input::TappedRoutedEventArgs const& args) {
                bool pressed = std::exchange(m_treePointerPressed, false);
                auto node = TreeNodeFromSource(args.OriginalSource());
                auto id = TreeNodeID(node);
                if (!pressed || !id || !m_primaryPress) return;
                // The press selected the row natively; the rebuild puts the
                // native selection back on the shared one.
                if (pagerPair()) { RebuildTree(); return; }
                clickTreeRow(node, *id, false);
            })), true);
        tree.AddHandler(UIElement::PointerCaptureLostEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, auto&&) {
                m_treePointerPressed = false;
            })), true);
        // Row hover shows the chart's callout after the same delay; leaving
        // the row or scrolling closes it (D14 decision).
        tree.AddHandler(UIElement::PointerMovedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, Input::PointerRoutedEventArgs const& args) {
                HoverTreeRow(TreeNodeID(TreeNodeFromSource(args.OriginalSource(), true)),
                    args.GetCurrentPoint(WorkspaceTree()).Position());
            })), true);
        tree.PointerExited([this](auto&&, auto&&) { HoverTreeRow(std::nullopt, {}); });
        tree.AddHandler(UIElement::PointerWheelChangedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, auto&&) { HideTreeDetails(); })), true);
        // A row's details follow only the pointer, never focus or the
        // keyboard selection, so losing focus leaves them.
        tree.LostFocus([this](auto&&, auto&&) {
            if (TreeHasFocus()) return;
            // A pager row keeps the native selection only while the tree has
            // focus; the rebuild puts it back on the shared selection's row,
            // which the tree then highlights.
            if (auto current = WorkspaceTree().SelectedNode(); current && !TreeNodeID(current)) RebuildTree();
        });
        tree.AddHandler(UIElement::DoubleTappedEvent(),
            box_value(Input::DoubleTappedEventHandler([this, pagerPair](auto&&, Input::DoubleTappedRoutedEventArgs const& args) {
                if (!m_primaryPress) return;
                if (pagerPair()) { RebuildTree(); return; }
                auto node = TreeNodeFromSource(args.OriginalSource());
                if (auto id = TreeNodeID(node)) CancelPendingGather(*id);
                OpenTreeNode(node, true, false);
            })), true);
        // Up, Down, Home, End, Page Up and Page Down keep the native
        // single-selection movement, which selects through SelectionChanged
        // and never gathers (D15 decision).
        tree.PreviewKeyDown([this, clickTreeRow](auto&&, Input::KeyRoutedEventArgs const& args) {
            using winrt::Windows::System::VirtualKey;
            m_treePointerPressed = false;
            // Escape closes a shown callout before it cancels a scan.
            if (args.Key() == VirtualKey::Escape && m_calloutArea &&
                VisualizationCallout().Visibility() == Visibility::Visible)
            {
                HideTreeDetails();
                args.Handled(true);
                return;
            }
            // With no scan to cancel either, it unselects.
            if (args.Key() == VirtualKey::Escape && !CancelButton().IsEnabled() && m_selectedNode != UINT32_MAX)
            {
                ClearRankedSelection();
                args.Handled(true);
                return;
            }
            if (args.Key() != VirtualKey::Enter && args.Key() != VirtualKey::Space) return;
            // Enter opens the selected directory as the view; Right/Left keep
            // the native expand/collapse convention.
            // The focused row, which may be a pager without a shared selection.
            TreeViewNode node{ nullptr };
            if (auto focused = Input::FocusManager::GetFocusedElement(WorkspaceTree().XamlRoot())
                    .try_as<TreeViewItem>())
            {
                node = WorkspaceTree().NodeFromContainer(focused);
            }
            if (!node) node = WorkspaceTree().SelectedNode();
            if (args.Key() == VirtualKey::Enter) OpenTreeNode(node, true, true);
            // Space acts as a click: it selects, Ctrl+Space or Space in
            // Gather Items mode is a Gather click, and on a pager row it loads
            // the page (D15 decision).
            else if (auto id = TreeNodeID(node)) clickTreeRow(node, *id, true);
            else OpenTreeNode(node, false, true);
            args.Handled(true);
        });
        // The status line trims with an ellipsis, so its tooltip gives the
        // whole selection note or message; an empty line has none.
        TreeStatusText().RegisterPropertyChangedCallback(TextBlock::TextProperty(), [this](auto&&, auto&&) {
            auto text = TreeStatusText().Text();
            ToolTipService::SetToolTip(TreeStatusText(), text.empty() ? nullptr : box_value(text));
        });
        TreeNameSortButton().Click([this](auto&&, auto&&) { SortTree(4); });
        TreeSizeSortButton().Click([this](auto&&, auto&&) { SortTree(5); });
        TreePercentSortButton().Click([this](auto&&, auto&&) { SortTree(6); });
        // A header's height follows the Windows text size, so its resize is
        // when the value columns are measured again.
        TreePercentSortButton().SizeChanged([this](auto&&, auto&&) {
            if (ApplyTreeColumnWidths()) RefreshRealizedTreeRows();
        });
        TreeSizeSortButton().SizeChanged([this](auto&&, auto&&) {
            if (ApplyTreeColumnWidths()) RefreshRealizedTreeRows();
        });

        WorkspaceLayout().SizeChanged([this](auto&&, auto&&) { ApplyWorkspaceLayout(); });
        // The fixed parts around the map and the tree (group bar, summary,
        // headers) set the workspace rows' minimums.
        for (FrameworkElement stretching : { FrameworkElement(VisualizationCanvas()),
                 FrameworkElement(WorkspaceTree()), FrameworkElement(WorkspaceTypesList()) })
        {
            stretching.SizeChanged([this](auto&&, auto&&) { ApplyWorkspaceMinimums(); });
        }
        // The window takes the shown page's need as its minimum when the page
        // or a region whose size follows its controls changes size, once per
        // round of changes. Not after every layout pass: measuring a control
        // at its natural size starts another pass.
        RootLayout().SizeChanged([this](auto&&, auto&&) { RequestWindowMinimum(); });
        for (FrameworkElement region : { FrameworkElement(OverviewHeader()), FrameworkElement(OverviewCards()),
                 FrameworkElement(VolumeRows()), FrameworkElement(ResultCommandFrame()), FrameworkElement(ResultNavigationBar()),
                 FrameworkElement(ResultStatusBar()), FrameworkElement(ResultNotice()), FrameworkElement(ChartCard()),
                 FrameworkElement(TreemapGroupBar()), FrameworkElement(CapacityPanel()), FrameworkElement(RightColumn()),
                 FrameworkElement(RightPane()), FrameworkElement(GatheredPane()), FrameworkElement(WorkspaceUpper()),
                 FrameworkElement(WorkspaceTreePane()), FrameworkElement(WorkspaceTypesPane()), FrameworkElement(WorkspaceTabs()),
                 FrameworkElement(OverviewLayout()), FrameworkElement(ResultsLayout()) })
        {
            region.SizeChanged([this](auto&&, auto&&) { RequestWindowMinimum(); });
            region.RegisterPropertyChangedCallback(UIElement::VisibilityProperty(), [this](auto&&, auto&&) { RequestWindowMinimum(); });
        }
        WorkspaceTabs().SelectionChanged([this](auto&&, auto&&) { ApplyWorkspaceLayout(); });
        WorkspaceHeightSplitter().DragDelta([this](auto&&, DragDeltaEventArgs const& args) {
            double available = WorkspaceLayout().ActualHeight() - WorkspaceHeightSplitter().ActualHeight();
            if (available > 0) AdjustWorkspaceFraction(true, args.VerticalChange() / available, false);
        });
        WorkspaceWidthSplitter().DragDelta([this](auto&&, DragDeltaEventArgs const& args) {
            double available = WorkspaceUpper().ActualWidth() - WorkspaceWidthSplitter().ActualWidth();
            if (available > 0) AdjustWorkspaceFraction(false, args.HorizontalChange() / available, false);
        });
        WorkspaceHeightSplitter().DragCompleted([this](auto&&, auto&&) { SaveWorkspacePreferences(); });
        WorkspaceWidthSplitter().DragCompleted([this](auto&&, auto&&) { SaveWorkspacePreferences(); });
        WorkspaceHeightSplitter().KeyDown([this](auto&&, Input::KeyRoutedEventArgs const& args) {
            using winrt::Windows::System::VirtualKey;
            if (args.Key() != VirtualKey::Up && args.Key() != VirtualKey::Down) return;
            AdjustWorkspaceFraction(true, args.Key() == VirtualKey::Up ? -0.05 : 0.05, true);
            args.Handled(true);
        });
        WorkspaceWidthSplitter().KeyDown([this](auto&&, Input::KeyRoutedEventArgs const& args) {
            using winrt::Windows::System::VirtualKey;
            if (args.Key() != VirtualKey::Left && args.Key() != VirtualKey::Right) return;
            // Arrow keys move the splitter visually; mirrored layouts flip them.
            bool rightToLeft = RootLayout().FlowDirection() == FlowDirection::RightToLeft;
            bool towardTypes = (args.Key() == VirtualKey::Right) != rightToLeft;
            AdjustWorkspaceFraction(false, towardTypes ? 0.05 : -0.05, true);
            args.Handled(true);
        });

        m_treeWorkspace->Changed = [this] { SynchronizeTree(); };
        m_treeWorkspace->Invalidated = [this] { InvalidateTree(); };
        m_treeWorkspace->TypesChanged = [this] { UpdateWorkspaceTypes(); };
        m_treeWorkspace->ChildrenReady = [this](uint32_t parent, TreeReply const& reply) {
            auto found = m_treePages.find(parent);
            if (found == m_treePages.end()) return;
            // Neither a page nor a failure: the running scan has moved past
            // this result. The page stays loading, never loaded and empty,
            // until the scan's next result reloads the tree.
            if (reply.error.empty() && !reply.parent) return;
            auto& page = found->second;
            page.loading = false;
            page.error = reply.error;
            page.message = reply.message;
            if (reply.error.empty() && reply.parent)
            {
                page.rows = reply.rows;
                page.next = reply.hasNext;
                auto const& state = m_treeWorkspace->State();
                if (state && parent == state->root) m_treeRoot = reply.parent;
            }
            RebuildTree();
        };
        m_treeWorkspace->RevealReady = [this](TreeReply const& reply) {
            // A failed reveal keeps the previous path and shows its message
            // with Retry until Retry, a selection change or a context change;
            // it never asks again by itself (as GTK, KDE and macOS do).
            ShowTreeRevealFailure(reply.error.empty() ? std::wstring() : reply.message);
            if (reply.error.empty())
            {
                m_treePath = reply.rows;
                if (!m_treePath.empty()) m_treeRoot = m_treePath.front();
                m_treeScrollNeeded = true;
                RebuildTree();
            }
            UpdateTreemapSelection();
        };
        TreeRevealRetryButton().Click([this](auto&&, auto&&) {
            if (m_treeWorkspace->Reveal()) ShowTreeRevealFailure({});
        });
    }

    void MainWindow::ShowTreeRevealFailure(std::wstring const& message)
    {
        TreeRevealErrorText().Text(message);
        TreeRevealFailure().Visibility(message.empty() ? Visibility::Collapsed : Visibility::Visible);
    }

    void MainWindow::InvalidateTree()
    {
        m_treePages.clear();
        m_treePath.clear();
        m_treeRoot.reset();
        m_treeInvalidated = true;
        auto const& state = m_treeWorkspace->State();
        m_treeSelected = state ? state->selected : std::nullopt;
        m_treeRevealNeeded = m_treeSelected.has_value();
        ShowTreeRevealFailure({});
        // A new context invalidates retained details and actions.
        HideTreeDetails();
        m_chartDetailsNode = UINT32_MAX;
        m_selectionActions.reset();
        if (m_treeSelected) m_treeWorkspace->Actions(*m_treeSelected);
        if (TreemapActive() && m_treeWorkspace->Enabled()) SetItemCommandsEnabled(false);
        RebuildTree();
    }

    void MainWindow::SynchronizeTree()
    {
        auto const& state = m_treeWorkspace->State();
        auto selected = state ? state->selected : std::nullopt;
        bool changed = selected != m_treeSelected;
        if (changed)
        {
            m_treeSelected = selected;
            m_treePath.clear();
            m_treeRevealNeeded = selected.has_value();
            m_treeScrollNeeded = true;
            ShowTreeRevealFailure({});
            // Shared eligibility for the retained selection's actions.
            m_selectionActions.reset();
            if (selected) m_treeWorkspace->Actions(*selected);
            // The toolbar waits for the new selection's actions.
            if (TreemapActive() && m_treeWorkspace->Enabled()) SetItemCommandsEnabled(false);
        }
        RebuildTree();
        UpdateTreemapSelection();
    }

    void MainWindow::RebuildTree()
    {
        if (m_applyingTree) return;
        DISKIT_BENCHMARK_SPAN("tree.rebuild");
        m_applyingTree = true;
        bool invalidated = std::exchange(m_treeInvalidated, false);
        m_treeVisibleParents.clear();
        auto const& state = m_treeWorkspace->State();
        auto roots = WorkspaceTree().RootNodes();
        if (!TreemapActive() || !state)
        {
            roots.Clear();
            m_treeNodes.clear();
            m_treeEntries.clear();
            m_applyingTree = false;
            return;
        }

        // A new root (Open View, Enter or a double-click on a folder row,
        // history) replaces every row, so the focused row would leave at the
        // next layout pass and move focus on to the next control. With focus
        // in the tree, the new rows are new nodes and the focused row stays
        // until one of them has focus (below), as ReplaceListRows does for
        // the lists. A reset context with the same root (a rescan,
        // a new revision) clears every page, so the focused row leaves too.
        bool keepFocus = roots.Size() == 1 && (invalidated ||
            unbox_value_or<uint64_t>(roots.GetAt(0).Content(), PagerBit) != state->root) && TreeHasFocus();
        auto previous = std::move(m_treeNodes);
        m_treeNodes.clear();
        m_treeEntries.clear();
        if (keepFocus) previous.clear();
        auto nodeFor = [&](uint64_t key, TreeRowEntry entry) {
            TreeViewNode node{ nullptr };
            if (auto found = previous.find(key); found != previous.end()) node = found->second;
            else
            {
                node = TreeViewNode();
                node.Content(box_value(key));
            }
            m_treeEntries.insert_or_assign(key, std::move(entry));
            m_treeNodes.insert_or_assign(key, node);
            return node;
        };
        std::map<uint32_t, TreeItem> pathChildren;
        for (auto const& entry : m_treePath)
        {
            if (entry.parent) pathChildren.insert_or_assign(*entry.parent, entry);
        }

        std::function<void(TreeViewNode const&, TreeItem const&)> build =
            [&](TreeViewNode const& node, TreeItem const& item) {
                bool expanded = item.hasChildren && state->expanded.contains(item.id);
                std::vector<TreeViewNode> wanted;
                if (expanded)
                {
                    m_treeVisibleParents.insert(item.id);
                    auto page = m_treePages.find(item.id);
                    if (page != m_treePages.end())
                    {
                        for (auto const& row : page->second.rows)
                        {
                            auto child = nodeFor(row.id, TreeRowEntry{ row });
                            build(child, row);
                            wanted.push_back(child);
                        }
                    }
                    // A revealed selection stays reachable outside the current page.
                    if (auto path = pathChildren.find(item.id); path != pathChildren.end() &&
                        !m_treeNodes.contains(path->second.id))
                    {
                        auto child = nodeFor(path->second.id, TreeRowEntry{ path->second, false, true });
                        build(child, path->second);
                        wanted.push_back(child);
                    }
                    bool pager = page == m_treePages.end() || page->second.next || page->second.later ||
                        page->second.loading || !page->second.error.empty();
                    if (pager)
                    {
                        TreeRowEntry entry;
                        entry.item = item;
                        entry.pager = true;
                        entry.pagerParent = item.id;
                        wanted.push_back(nodeFor(PagerBit | item.id, std::move(entry)));
                    }
                }
                Reconcile(node, wanted);
                bool unrealized = !expanded && item.hasChildren;
                if (node.HasUnrealizedChildren() != unrealized) node.HasUnrealizedChildren(unrealized);
                if (node.IsExpanded() != expanded) node.IsExpanded(expanded);
            };

        TreeItem root = m_treeRoot.value_or(TreeItem{});
        if (!m_treeRoot)
        {
            root.id = state->root;
            root.kind = L"directory";
            root.hasChildren = true;
        }
        auto rootNode = nodeFor(root.id, TreeRowEntry{ root });
        build(rootNode, root);
        TreeViewNode selected{ nullptr };
        if (state->selected)
        {
            if (auto found = m_treeNodes.find(*state->selected); found != m_treeNodes.end()) selected = found->second;
        }
        if (keepFocus)
        {
            // The selected row takes focus, else the new root's; the native
            // selection on the leaving rows goes with them.
            roots.Append(rootNode);
            WorkspaceTree().SelectedNode(nullptr);
            auto target = selected ? selected : rootNode;
            bool moved = false;
            if (EnsureTreeList())
            {
                m_treeList.ScrollIntoView(target);
                m_treeList.UpdateLayout();
                if (auto container = WorkspaceTree().ContainerFromNode(target).try_as<Control>())
                {
                    moved = container.Focus(FocusState::Programmatic);
                }
            }
            roots.RemoveAt(0);
            // No new row could take focus: the tree takes it back after the
            // layout pass, as a list does.
            if (!moved && m_treeList)
            {
                m_treeList.UpdateLayout();
                m_treeList.Focus(FocusState::Programmatic);
            }
        }
        else if (roots.Size() != 1 || roots.GetAt(0) != rootNode)
        {
            roots.Clear();
            roots.Append(rootNode);
        }
        std::erase_if(m_treePages, [this](auto const& entry) {
            return !m_treeVisibleParents.contains(entry.first);
        });

        // A pager row the user reached keeps its native selection while the
        // tree has focus: selecting the shared selection's row then would take
        // keyboard focus there, as Space on the pager loaded its page left it
        // on the selected row listed outside the new page.
        auto current = WorkspaceTree().SelectedNode();
        bool pagerKept = TreePagerSelectionKept();
        if (selected)
        {
            if (current != selected && !pagerKept) WorkspaceTree().SelectedNode(selected);
            if (m_treeScrollNeeded && EnsureTreeList()) m_treeList.ScrollIntoView(selected);
        }
        else if (current && !pagerKept)
        {
            // A pager row keeps its native selection only while the tree has
            // focus.
            WorkspaceTree().SelectedNode(nullptr);
        }
        if (selected) m_treeScrollNeeded = false;
        m_applyingTree = false;
        ++m_treeRowsVersion;
        RefreshRealizedTreeRows();
        ScheduleTreeFetch();
    }

    void MainWindow::ScheduleTreeFetch()
    {
        if (m_treeFetchScheduled) return;
        m_treeFetchScheduled = true;
        DispatcherQueue().TryEnqueue([weak = get_weak()] {
            if (auto window = weak.get()) window->FetchTreePages();
        });
    }

    void MainWindow::FetchTreePages()
    {
        m_treeFetchScheduled = false;
        if (!TreemapActive() || !m_treeWorkspace->State()) return;
        if (m_treeRevealNeeded)
        {
            m_treeRevealNeeded = false;
            m_treeWorkspace->Reveal();
        }
        auto parents = m_treeVisibleParents;
        for (uint32_t parent : parents)
        {
            if (!m_treePages.contains(parent)) RequestTreePage(parent, false);
        }
    }

    bool MainWindow::RequestTreePage(uint32_t parent, bool next)
    {
        if (!m_treeVisibleParents.contains(parent)) return false;
        if (auto found = m_treePages.find(parent); found != m_treePages.end() && found->second.loading) return false;
        if (!m_treeWorkspace->Children(parent, next)) return false;
        auto& page = m_treePages[parent];
        page.loading = true;
        page.later = next;
        page.error.clear();
        page.message.clear();
        RebuildTree();
        return true;
    }

    hstring MainWindow::TreeRowStamp(TreeViewNode const& node) const
    {
        return to_hstring(unbox_value_or<uint64_t>(node.Content(), 0)) + L":" + to_hstring(m_treeRowsVersion);
    }

    void MainWindow::FillTreeContainer(TreeViewItem const& container, TreeViewNode const& node)
    {
        container.Tag(box_value(TreeRowStamp(node)));
        auto key = unbox_value_or<uint64_t>(node.Content(), 0);
        auto found = m_treeEntries.find(key);
        auto root = container.ContentTemplateRoot().try_as<Grid>();
        if (found == m_treeEntries.end() || !root || root.Children().Size() < 3) return;
        SetTreeValueColumns(root, m_treePercentWidth, m_treeSizeWidth);
        auto const& entry = found->second;
        auto name = root.Children().GetAt(0).try_as<TextBlock>();
        auto percent = root.Children().GetAt(1).try_as<Grid>();
        auto size = root.Children().GetAt(2).try_as<TextBlock>();
        if (!name || !percent || percent.Children().Size() < 2 || !size) return;
        auto bar = percent.Children().GetAt(0).try_as<Shapes::Rectangle>();
        auto percentText = percent.Children().GetAt(1).try_as<TextBlock>();
        if (!bar || !percentText) return;

        if (entry.pager)
        {
            auto page = m_treePages.find(entry.pagerParent);
            std::wstring text = ps::Text("tree.loading");
            if (page != m_treePages.end() && !page->second.loading)
            {
                text = ps::Text(!page->second.error.empty()
                    ? "tree.page-failed"
                    : page->second.next ? "tree.next-page"
                    : "tree.first-page");
            }
            PaintLinkedRow(root, false);
            // A failed page's row keeps its retry text and gives the shared
            // reason as its item status and tooltip.
            std::wstring reason = page != m_treePages.end() && !page->second.loading && !page->second.error.empty()
                ? page->second.message : std::wstring();
            Automation::AutomationProperties::SetItemStatus(container, reason);
            ToolTipService::SetToolTip(container, reason.empty() ? nullptr : box_value(reason));
            name.Text(text);
            name.FontStyle(winrt::Windows::UI::Text::FontStyle::Italic);
            name.FontWeight(winrt::Microsoft::UI::Text::FontWeights::Normal());
            percentText.Text(L"");
            bar.Width(0);
            size.Text(L"");
            Automation::AutomationProperties::SetName(container, text);
            Automation::AutomationProperties::SetAutomationId(
                container, L"tree.pager." + to_hstring(entry.pagerParent));
            return;
        }
        ToolTipService::SetToolTip(container, nullptr);
        auto const& item = entry.item;
        auto const& state = m_treeWorkspace->State();
        bool isRoot = state && item.id == state->root;
        std::wstring label = item.name.empty() && isRoot ? ps::Text("tree.current-folder") : item.name;
        std::wstring percentLabel = Percent(item.fraction);
        std::wstring sizeLabel = item.bytes ? FormatBytes(*item.bytes) : ps::Text("tree.unavailable");
        if (item.completeness == L"incomplete" || item.completeness == L"discovering")
        {
            sizeLabel += ps::Text("item.incomplete.suffix");
        }
        name.Text(label);
        name.FontStyle(entry.outside
            ? winrt::Windows::UI::Text::FontStyle::Italic
            : winrt::Windows::UI::Text::FontStyle::Normal);
        name.FontWeight(isRoot ? winrt::Microsoft::UI::Text::FontWeights::SemiBold() : winrt::Microsoft::UI::Text::FontWeights::Normal());
        percentText.Text(percentLabel);
        double fraction = item.fraction && std::isfinite(*item.fraction) ? std::clamp(*item.fraction, 0.0, 1.0) : 0.0;
        bar.Width(m_treePercentWidth * fraction);
        size.Text(sizeLabel);
        std::wstring automation = ps::Format(entry.outside ? "tree.row-outside-accessible" : "tree.row-accessible",
            { { L"name", label }, { L"percent", percentLabel }, { L"size", sizeLabel } });
        Automation::AutomationProperties::SetName(container, automation);
        Automation::AutomationProperties::SetAutomationId(container, L"tree.row." + to_hstring(item.id));
        bool linked = m_rankedHoverPainted && m_hoveredNode == item.id;
        PaintLinkedRow(root, linked);
        Automation::AutomationProperties::SetItemStatus(
            container, linked ? hstring(ps::Text("chart.linked-status")) : hstring());
    }

    void MainWindow::UpdateTreeHover(uint32_t id, bool hovered)
    {
        auto found = m_treeNodes.find(id);
        if (found == m_treeNodes.end()) return;
        if (auto container = WorkspaceTree().ContainerFromNode(found->second).try_as<TreeViewItem>())
        {
            auto root = container.ContentTemplateRoot().try_as<Grid>();
            if (root) PaintLinkedRow(root, hovered);
            Automation::AutomationProperties::SetItemStatus(
                container, hovered ? hstring(ps::Text("chart.linked-status")) : hstring());
        }
    }

    void MainWindow::RefreshRealizedTreeRows()
    {
        DISKIT_BENCHMARK_SPAN("tree.refreshRows");
        // Only realized containers present rows; the others fill on realization.
        if (EnsureTreeList())
        {
            if (auto panel = m_treeList.ItemsPanelRoot())
            {
                for (auto const& child : panel.Children())
                {
                    auto container = child.try_as<TreeViewItem>();
                    auto node = container ? WorkspaceTree().NodeFromContainer(container) : nullptr;
                    if (node) FillTreeContainer(container, node);
                }
            }
        }
        auto const& state = m_treeWorkspace->State();
        auto header = [this, &state](wchar_t const* field, std::wstring title) {
            if (state && state->sort == field)
            {
                title = ps::Format(state->ascending ? "tree.sorted-ascending" : "tree.sorted-descending", { { L"title", title } });
            }
            return box_value(hstring(title));
        };
        // A changed title (a sort's arrow) changes the tree pane's need
        // (TreePaneMinimumWidth) while the pane keeps its size.
        auto titles = [this] {
            return unbox_value_or<hstring>(TreeNameSortButton().Content(), L"") + L"\n" +
                unbox_value_or<hstring>(TreePercentSortButton().Content(), L"") + L"\n" +
                unbox_value_or<hstring>(TreeSizeSortButton().Content(), L"");
        };
        auto before = titles();
        TreeNameSortButton().Content(header(L"name", ps::Text("tree.name")));
        TreePercentSortButton().Content(header(L"percentOfParent", ps::Text("tree.percent-parent")));
        TreeSizeSortButton().Content(header(L"size", m_metricLabel));
        if (titles() != before) RequestWindowMinimum();
        // The name says what a header sorts by; the active header's help text
        // gives its direction, which the arrow alone shows visually.
        auto describe = [&state](Button const& button, wchar_t const* field, std::wstring const& column) {
            Automation::AutomationProperties::SetName(button, ps::Format("tree.sort-by", { { L"column", column } }));
            Automation::AutomationProperties::SetHelpText(button, state && state->sort == field
                ? hstring(ps::Text(state->ascending ? "sort.ascending" : "sort.descending")) : hstring());
        };
        describe(TreeNameSortButton(), L"name", ps::Text("tree.name"));
        describe(TreePercentSortButton(), L"percentOfParent", ps::Text("tree.percent-parent"));
        describe(TreeSizeSortButton(), L"size", m_metricLabel);
        // A header title that widens its column refills the rows once.
        if (ApplyTreeColumnWidths()) RefreshRealizedTreeRows();
    }

    winrt::Windows::Foundation::Size MainWindow::MeasureText(TextBlock const& font, std::wstring_view text)
    {
        return TextSize(font, text);
    }

    // `text` with each digit the number locale's widest one: Arabic digits
    // differ in width, so 100% can be narrower than 88.8%. Digits 0
    // to 9 stay as they are.
    // simplified: the widest is found once, in the first font asked for; keep
    // one per font if the app's fonts ever disagree.
    std::wstring MainWindow::WidestDigits(TextBlock const& font, std::wstring text)
    {
        static wchar_t const zero = ps::FormatInteger(0).front();
        if (zero == L'0') return text;
        static wchar_t const widest = [&font] {
            wchar_t result = zero;
            float width = 0;
            for (wchar_t digit = zero; digit < zero + 10; ++digit)
            {
                float digitWidth = TextSize(font, std::wstring(20, digit)).Width;
                if (digitWidth > width) { width = digitWidth; result = digit; }
            }
            return result;
        }();
        for (wchar_t& character : text) if (character >= zero && character < zero + 10) character = widest;
        return text;
    }

    double MainWindow::WidestSizeWidth(TextBlock const& font)
    {
        double widest = 0;
        for (uint64_t unit = 1, step = 0; step < 6; ++step, unit *= 1024)
        {
            for (uint64_t bytes : { unit * 1000 - 1, unit * 1024 - 1 })
            {
                widest = (std::max)(widest, static_cast<double>(TextSize(font, WidestDigits(font, FormatBytes(bytes))).Width));
            }
        }
        return widest;
    }

    bool MainWindow::ApplyTreeColumnWidths()
    {
        // The value columns fit their header titles and their widest values
        // in the rows' font, which follows the Windows text size, so neither
        // the headers nor the values clip (replacing 104 and 88
        // DIPs scaled by the text size): the percentage of a whole parent
        // beside its text's margin, and the widest size the format gives
        // (the incomplete suffix wraps below it) or the unavailable text.
        TextBlock font;
        font.FontFamily(TreeSizeSortButton().FontFamily());
        font.FontSize(TreeSizeSortButton().FontSize());
        font.Language(TreeSizeSortButton().Language());
        double widestSize = TextSize(font, ps::Text("tree.unavailable")).Width;
        std::wstring suffix = ps::Text("item.incomplete.suffix");
        for (size_t start = 0; start < suffix.size();)
        {
            size_t end = suffix.find_first_of(L" \t", start);
            if (end == std::wstring::npos) end = suffix.size();
            if (end > start) widestSize = (std::max)(widestSize, static_cast<double>(TextSize(font, std::wstring_view(suffix).substr(start, end - start)).Width));
            start = end + 1;
        }
        widestSize = (std::max)(widestSize, WidestSizeWidth(font));
        double percent = std::ceil((std::max)(TextSize(font, WidestDigits(font, Percent(1.0))).Width + 4.0, Natural(TreePercentSortButton())));
        double size = std::ceil((std::max)(widestSize, Natural(TreeSizeSortButton())));
        if (percent == m_treePercentWidth && size == m_treeSizeWidth) return false;
        m_treePercentWidth = percent;
        m_treeSizeWidth = size;
        SetTreeValueColumns(WorkspaceTreeHeader(), percent, size);
        // The tree pane's need (TreePaneMinimumWidth) reads these widths, and
        // the pane keeps its size, so nothing else asks for the new minimum.
        RequestWindowMinimum();
        return true;
    }

    void MainWindow::OpenTreeNode(TreeViewNode const& node, bool openRows, bool loadPagers)
    {
        auto const& state = m_treeWorkspace->State();
        if (!node || !state || !m_session) return;
        auto found = m_treeEntries.find(unbox_value_or<uint64_t>(node.Content(), 0));
        if (found == m_treeEntries.end()) return;
        auto const& entry = found->second;
        if (entry.pager)
        {
            // A pager row replaces the parent's page with the next (or first) one.
            if (!loadPagers) return;
            m_treePagerAt = GetTickCount64();
            auto page = m_treePages.find(entry.pagerParent);
            bool next = page != m_treePages.end() && page->second.next && page->second.error.empty();
            RequestTreePage(entry.pagerParent, next);
            return;
        }
        auto kind = Utf8(entry.item.kind);
        // Shared activation: a folder opens itself, a file opens its parent
        // and stays selected.
        if (openRows && du_frontend_can_open_view(entry.item.id, entry.item.parent.value_or(0),
                entry.item.parent.has_value(), kind.c_str(), state->root, false))
        {
            du_frontend_select(m_session, entry.item.id, true);
        }
    }

    void MainWindow::SortTree(int32_t code)
    {
        auto const& state = m_treeWorkspace->State();
        wchar_t const* field = code == 4 ? L"name" : code == 5 ? L"size" : L"percentOfParent";
        bool ascending = state && state->sort == field ? !state->ascending : code == 4;
        m_treeWorkspace->Command(code, 0, ascending);
    }
}
