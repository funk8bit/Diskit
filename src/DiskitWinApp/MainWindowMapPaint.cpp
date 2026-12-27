// Map painting: Direct2D layers in composition surfaces replace one
// XAML shape per block. The shared core still decides geometry, colours, hits,
// labels, outlines and emphasis; these routines only paint that state, in the
// order the XAML shapes were stacked.
#include "pch.h"
#include "MainWindow.xaml.h"
#include "ProductStrings.h"

#include <cmath>
#include <limits>

using namespace winrt;
using namespace Microsoft::UI::Xaml;
using namespace Microsoft::UI::Xaml::Media;

namespace
{
    constexpr uint32_t BaseLayer = 0;
    constexpr uint32_t SelectionLayer = 1;
    constexpr uint32_t FocusLayer = 2;
    constexpr uint32_t MaxMapRecoveries = 3;

    D2D1_COLOR_F Argb(uint32_t argb) noexcept
    {
        return D2D1::ColorF(((argb >> 16) & 0xff) / 255.0f, ((argb >> 8) & 0xff) / 255.0f,
            (argb & 0xff) / 255.0f, ((argb >> 24) & 0xff) / 255.0f);
    }

    D2D1_COLOR_F Native(winrt::Windows::UI::Color color, float opacity = 1.0f) noexcept
    {
        return D2D1::ColorF(color.R / 255.0f, color.G / 255.0f, color.B / 255.0f, color.A / 255.0f * opacity);
    }

    D2D1_RECT_F Inset(diskit::renderer::Rect const& bounds, float inset) noexcept
    {
        float width = std::max(0.0f, bounds.width - inset * 2);
        float height = std::max(0.0f, bounds.height - inset * 2);
        return D2D1::RectF(bounds.x + inset, bounds.y + inset, bounds.x + inset + width, bounds.y + inset + height);
    }

    winrt::Windows::UI::Color BrushColor(Brush const& brush, winrt::Windows::UI::Color fallback)
    {
        auto solid = brush ? brush.try_as<SolidColorBrush>() : nullptr;
        return solid ? solid.Color() : fallback;
    }
}

namespace winrt::DiskitWinApp::implementation
{
    float MainWindow::MapLabelFontSize()
    {
        // XAML scales small text more than large as the Windows text size
        // grows, by its own curve, so the size is read from the width it gives
        // one text with that scaling and without: the same at 100%. The text
        // is long, so rounding its width does not count.
        auto width = [](bool scaled) {
            Controls::TextBlock probe;
            probe.FontFamily(FontFamily(L"Segoe UI"));
            probe.FontSize(12);
            probe.IsTextScaleFactorEnabled(scaled);
            probe.Text(hstring(std::wstring(100, L'x')));
            probe.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
            return probe.DesiredSize().Width;
        };
        return 12.0f * width(true) / width(false);
    }

    winrt::com_ptr<IDWriteTextLayout> MainWindow::LabelLayout(std::wstring const& text, bool semibold)
    {
        auto factory = m_mapSurface ? m_mapSurface->Text() : nullptr;
        if (!factory) return nullptr;
        auto& format = semibold ? m_strongLabelFormat : m_labelFormat;
        if (!format)
        {
            check_hresult(factory->CreateTextFormat(L"Segoe UI", nullptr,
                semibold ? DWRITE_FONT_WEIGHT_SEMI_BOLD : DWRITE_FONT_WEIGHT_NORMAL,
                DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, m_labelFontSize, L"", format.put()));
            format->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
        }
        winrt::com_ptr<IDWriteTextLayout> layout;
        check_hresult(factory->CreateTextLayout(text.c_str(), static_cast<UINT32>(text.size()), format.get(),
            100000.0f, 100000.0f, layout.put()));
        return layout;
    }

    // Results File Type emphasis belongs to the Sunburst Results pane, which
    // groups the chart by type (D8 decision): the selected type's group and
    // its files share the group's branch. Group pages emphasise nothing.
    std::optional<int32_t> MainWindow::EmphasizedTypeBranch() const
    {
        if (TreemapActive() || !m_fileTypeMode || m_fileTypeState != L"ready" ||
            m_selectedFileType.empty() || !m_groupType.empty()) return std::nullopt;
        for (auto const& item : m_visualizationItems)
        {
            if (item.depth == 1 && item.kind == L"fileTypeGroup" && item.name == m_selectedFileType) return item.branch;
        }
        return std::nullopt;
    }

    uint32_t MainWindow::RegionFillColor(RenderedRegion const& rendered, std::optional<int32_t> typeBranch) const
    {
        uint32_t fillColor = rendered.color;
        // Gathered and operated regions read the same in every mode.
        if (uint32_t gathered = GatheredRegionColor(rendered.id, fillColor); gathered != fillColor) return gathered;
        // Only the selected type is emphasised; other types keep their colours
        // ("No lightening").
        if (!typeBranch || rendered.region.itemIndex >= m_visualizationItems.size()) return fillColor;
        auto const& item = m_visualizationItems[rendered.region.itemIndex];
        if (item.depth == 0 || item.branch != *typeBranch) return fillColor;
        return diskit::renderer::Layout::ColorForEmphasis(fillColor, diskit::renderer::Emphasis::Darkened);
    }

    // Every layer paints with one brush, setting its colour before each use;
    // brushes belong to a device, so a replaced device gets a new one.
    ID2D1SolidColorBrush* MainWindow::MapBrush(ID2D1DeviceContext* context)
    {
        winrt::com_ptr<ID2D1Device> device;
        context->GetDevice(device.put());
        if (!m_mapBrush || device != m_mapBrushDevice)
        {
            m_mapBrush = nullptr;
            check_hresult(context->CreateSolidColorBrush(D2D1::ColorF(0, 0), m_mapBrush.put()));
            m_mapBrushDevice = device;
        }
        return m_mapBrush.get();
    }

    // XAML rectangles stroke inside their bounds; Sunburst paths stroke on
    // their outline. Undrawn deeper levels keep the dashed stroke.
    void MainWindow::StrokeRegion(ID2D1DeviceContext* context, ID2D1SolidColorBrush* brush,
        RenderedRegion const& rendered, float thickness) const
    {
        auto* style = rendered.hidesDepth ? m_dashedStroke.get() : nullptr;
        if (rendered.geometry)
        {
            context->DrawGeometry(rendered.geometry.get(), brush, thickness, style);
        }
        else
        {
            context->DrawRectangle(Inset(rendered.region.bounds, thickness / 2), brush, thickness, style);
        }
    }

    HRESULT MainWindow::PaintMap() try
    {
        if (m_mapPaintDeferred || !m_mapSurface) return S_FALSE;
        auto root = VisualizationCanvas().XamlRoot();
        float scale = root ? static_cast<float>(root.RasterizationScale()) : 1.0f;
        m_mapSurface->Resize(m_layoutWidth, m_layoutHeight, scale);
        if (!m_dashedStroke)
        {
            auto* factory = m_mapSurface->Factory();
            float dash[] = { 2.0f, 1.5f };
            float dot[] = { 1.0f, 5.0f };
            auto properties = D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_FLAT, D2D1_CAP_STYLE_FLAT,
                D2D1_CAP_STYLE_FLAT, D2D1_LINE_JOIN_MITER, 10.0f, D2D1_DASH_STYLE_CUSTOM, 0.0f);
            check_hresult(factory->CreateStrokeStyle(properties, dash, 2, m_dashedStroke.put()));
            check_hresult(factory->CreateStrokeStyle(properties, dot, 2, m_dottedStroke.put()));
        }
        HRESULT result = PaintMapBase();
        if (SUCCEEDED(result)) result = PaintMapSelection();
        if (SUCCEEDED(result)) result = PaintMapFocus();
        return MapPainted(result, true);
    }
    catch (...)
    {
        return MapPainted(to_hresult(), true);
    }

    // A failed layer keeps its previous pixels, which may show another layout
    // than the hits: map hits pause, as during a resize preview, and the error
    // stays presented until PaintMap paints a complete frame.
    HRESULT MainWindow::MapPainted(HRESULT result, bool complete)
    {
        if (SUCCEEDED(result))
        {
            if (complete)
            {
                m_mapRecoveries = 0;
                if (std::exchange(m_mapPaintFailed, false)) MapPaintNotice().IsOpen(false);
            }
            return result;
        }
        if (!std::exchange(m_mapPaintFailed, true)) SetHoveredVisualizationNode(UINT32_MAX, false);
        MapPaintNotice().Title(ps::Text("notice.action-failed"));
        MapPaintNotice().Message(hresult_error(result).message());
        MapPaintRetryButton().Content(box_value(ps::Text("workspace.retry")));
        MapPaintNotice().IsOpen(true);
        LocalizeNotice(MapPaintNotice());
        // simplified: at most MaxMapRecoveries automatic retries, 250 ms
        // apart and doubling; a lasting failure then waits for Try Again or
        // the next draw.
        if (!m_mapRetryTimer)
        {
            m_mapRetryTimer = DispatcherQueue().CreateTimer();
            m_mapRetryTimer.IsRepeating(false);
            m_mapRetryTimer.Tick([weak = get_weak()](auto&&, auto&&) {
                if (auto window = weak.get()) window->RecoverMapPaint();
            });
        }
        if (m_mapRecoveries < MaxMapRecoveries && !m_mapRetryTimer.IsRunning())
        {
            m_mapRetryTimer.Interval(std::chrono::milliseconds(250 << m_mapRecoveries));
            m_mapRetryTimer.Start();
        }
        return result;
    }

    // Device replacement and retries after a failure repaint automatically,
    // within one budget that a complete frame or Try Again renews, so a lasting
    // device loss or failure stops instead of repainting without bound.
    void MainWindow::RecoverMapPaint()
    {
        if (m_mapRecoveries >= MaxMapRecoveries) return;
        ++m_mapRecoveries;
        PaintMap();
    }

    HRESULT MainWindow::PaintMapBase() try
    {
        if (m_mapPaintDeferred || !m_mapSurface) return S_FALSE;
        DISKIT_BENCHMARK_SPAN("map.paintBase");
        auto text = BrushColor(ThemeTextBrushProbe().Foreground(), winrt::Windows::UI::Color{ 255, 0, 0, 0 });
        auto accent = BrushColor(ThemeBrushProbe().Background(), winrt::Windows::UI::Color{ 255, 0, 120, 212 });
        // Segment boundaries: the theme text colour at GTK's 46% opacity.
        auto separator = text;
        separator.A = static_cast<uint8_t>(separator.A * 0.46);
        bool treemap = TreemapActive();
        auto typeBranch = EmphasizedTypeBranch();
        return MapPainted(m_mapSurface->Draw(BaseLayer, [&](ID2D1DeviceContext* context) {
            winrt::com_ptr<ID2D1SolidColorBrush> brush;
            brush.copy_from(MapBrush(context));
            auto paintBlock = [&](RenderedRegion const& rendered) {
                brush->SetColor(Argb(RegionFillColor(rendered, typeBranch)));
                if (rendered.geometry) context->FillGeometry(rendered.geometry.get(), brush.get());
                else context->FillRectangle(Inset(rendered.region.bounds, 0), brush.get());
                brush->SetColor(Native(rendered.hidesDepth ? accent : separator));
                StrokeRegion(context, brush.get(), rendered, rendered.hidesDepth ? 2.0f : 1.0f);
            };
            if (!treemap)
            {
                context->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
                // Thousands of arcs: one fill per colour costs a fraction of
                // one per arc. Arcs never overlap, so the result is the same.
                // The lists keep their capacity between paints.
                auto& byColor = m_arcsByColor;
                for (auto& [color, geometries] : byColor) geometries.clear();
                for (auto const& rendered : m_renderedRegions)
                {
                    if (rendered.geometry) byColor[RegionFillColor(rendered, typeBranch)].push_back(rendered.geometry.get());
                    else
                    {
                        brush->SetColor(Argb(RegionFillColor(rendered, typeBranch)));
                        context->FillRectangle(Inset(rendered.region.bounds, 0), brush.get());
                    }
                }
                for (auto const& [color, geometries] : byColor)
                {
                    if (geometries.empty()) continue;
                    winrt::com_ptr<ID2D1GeometryGroup> group;
                    check_hresult(m_mapSurface->Factory()->CreateGeometryGroup(D2D1_FILL_MODE_WINDING,
                        const_cast<ID2D1Geometry**>(geometries.data()), static_cast<UINT32>(geometries.size()), group.put()));
                    brush->SetColor(Argb(color));
                    context->FillGeometry(group.get(), brush.get());
                }
                // Colours this paint did not use go.
                std::erase_if(byColor, [](auto const& entry) { return entry.second.empty(); });
                for (auto const& rendered : m_renderedRegions)
                {
                    brush->SetColor(Native(rendered.hidesDepth ? accent : separator));
                    StrokeRegion(context, brush.get(), rendered, rendered.hidesDepth ? 2.0f : 1.0f);
                }
                return;
            }
            // Axis-aligned blocks tile without seams when snapped to pixels.
            context->SetAntialiasMode(D2D1_ANTIALIAS_MODE_ALIASED);
            auto regions = m_productTreemap.Regions();
            // A neutral fill under each directory shows its own allocation.
            brush->SetColor(D2D1::ColorF(128 / 255.0f, 128 / 255.0f, 128 / 255.0f, 64 / 255.0f));
            for (uint32_t index : m_treemapFills) context->FillRectangle(Inset(regions[index].bounds, 0), brush.get());
            for (auto const& rendered : m_renderedRegions) paintBlock(rendered);
            // Type emphasis shades and hatches leaf blocks only.
            for (auto const& [bounds, mark] : m_emphasisMarks)
            {
                if (mark == EmphasisMark::Shade)
                {
                    brush->SetColor(D2D1::ColorF(128 / 255.0f, 128 / 255.0f, 128 / 255.0f, 209 / 255.0f));
                    context->FillRectangle(Inset(bounds, 0), brush.get());
                }
                else if (mark != EmphasisMark::Outline)
                {
                    // Diagonal hatching clipped to the block: mixed or unknown
                    // coverage is disclosed, never painted as wholly matching.
                    brush->SetColor(Native(text, 0.9f));
                    context->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
                    context->PushAxisAlignedClip(Inset(bounds, 0), D2D1_ANTIALIAS_MODE_ALIASED);
                    for (float x = bounds.x - bounds.height; x < bounds.x + bounds.width; x += 9.0f)
                    {
                        context->DrawLine({ x, bounds.y + bounds.height }, { x + bounds.height, bounds.y }, brush.get(),
                            1.0f, mark == EmphasisMark::DottedHatch ? m_dottedStroke.get() : nullptr);
                    }
                    context->PopAxisAlignedClip();
                    context->SetAntialiasMode(D2D1_ANTIALIAS_MODE_ALIASED);
                }
            }
            for (uint32_t index : m_treemapBorders)
            {
                auto const& region = regions[index];
                float thickness = region.hiddenDepth > 0 ? 2.5f : 2.0f;
                brush->SetColor(D2D1::ColorF(0, 0, 0, 217 / 255.0f));
                context->DrawRectangle(Inset(region.bounds, thickness / 2), brush.get(), thickness,
                    region.hiddenDepth > 0 ? m_dashedStroke.get() : nullptr);
            }
            bool rightToLeft = VisualizationCanvas().FlowDirection() == FlowDirection::RightToLeft;
            D2D1_MATRIX_3X2_F transform{};
            context->GetTransform(&transform);
            for (auto const& label : m_productTreemap.Labels())
            {
                auto layout = m_labelLayouts.find(label.id);
                if (layout == m_labelLayouts.end()) continue;
                float x = static_cast<float>(label.x);
                float y = static_cast<float>(label.y);
                brush->SetColor(D2D1::ColorF(26 / 255.0f, 31 / 255.0f, 38 / 255.0f, 1.0f));
                context->FillRectangle(D2D1::RectF(x, y, x + static_cast<float>(label.width),
                    y + static_cast<float>(label.height)), brush.get());
                brush->SetColor(D2D1::ColorF(1, 1, 1, 1));
                // A right-to-left map is mirrored as a whole; its text is not.
                if (rightToLeft)
                {
                    context->SetTransform(D2D1::Matrix3x2F::Scale(-1.0f, 1.0f,
                        D2D1::Point2F(x + static_cast<float>(label.width) / 2, 0)) * transform);
                }
                context->DrawTextLayout({ x, y }, layout->second.get(), brush.get(), D2D1_DRAW_TEXT_OPTIONS_CLIP);
                if (rightToLeft) context->SetTransform(transform);
            }
        }), false);
    }
    catch (...)
    {
        return MapPainted(to_hresult(), false);
    }

    HRESULT MainWindow::PaintMapSelection() try
    {
        if (m_mapPaintDeferred || !m_mapSurface) return S_FALSE;
        DISKIT_BENCHMARK_SPAN("map.paintSelection");
        auto accent = BrushColor(ThemeBrushProbe().Background(), winrt::Windows::UI::Color{ 255, 0, 120, 212 });
        auto onAccent = BrushColor(ThemeOnAccentBrushProbe().Background(), winrt::Windows::UI::Color{ 255, 255, 255, 255 });
        return MapPainted(m_mapSurface->Draw(SelectionLayer, [&](ID2D1DeviceContext* context) {
            winrt::com_ptr<ID2D1SolidColorBrush> brush;
            brush.copy_from(MapBrush(context));
            // On a type page every file shares one colour, so the shade alone
            // barely shows: shaded descendants also take a hatch of
            // thin accent lines, each edged in the on-accent colour so it reads
            // over any fill. It runs against the Treemap's type-emphasis hatch,
            // and gathered items keep their accent outline instead.
            auto hatch = [&](ID2D1Geometry* area, D2D1_ANTIALIAS_MODE maskMode) {
                context->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
                context->PushLayer(D2D1::LayerParameters1(D2D1::InfiniteRect(), area, maskMode), nullptr);
                for (float x = -m_layoutHeight; x < m_layoutWidth; x += 7.0f)
                {
                    brush->SetColor(Native(accent));
                    context->DrawLine({ x, 0 }, { x + m_layoutHeight, m_layoutHeight }, brush.get(), 1.5f);
                    brush->SetColor(Native(onAccent));
                    context->DrawLine({ x + 2.0f, 0 }, { x + 2.0f + m_layoutHeight, m_layoutHeight }, brush.get(), 1.0f);
                }
                context->PopLayer();
            };
            // Directly gathered items a run has not changed are outlined in the
            // accent; operated items keep their black fill alone.
            std::unordered_set<uint32_t> outlined;
            std::unordered_set<uint32_t> direct;
            for (auto const& row : m_gatheredRows)
            {
                direct.insert(row.id);
                if (!m_gatheredOperated.contains(row.id)) outlined.insert(row.id);
            }
            // Everything under a gathered folder is included, so drawn
            // descendants take an accent shade; operated ones keep
            // their black fill alone.
            auto shaded = [&](uint32_t id) {
                return m_gatheredCovered.contains(id) && !direct.contains(id) && !m_gatheredOperated.contains(id);
            };
            auto shade = Native(accent, 0.4f);
            // Gathered items read the same in every mode: Sunburst segments
            // take the accent outline too (Sunburst has no selection dim).
            if (!TreemapActive())
            {
                if (outlined.empty() && m_gatheredCovered.empty()) return;
                context->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
                // Arcs never overlap: one fill for every shaded arc.
                std::vector<ID2D1Geometry*> arcs;
                for (auto const& rendered : m_renderedRegions)
                {
                    if (!rendered.geometry || !shaded(rendered.id)) continue;
                    arcs.push_back(rendered.geometry.get());
                }
                if (!arcs.empty())
                {
                    winrt::com_ptr<ID2D1GeometryGroup> group;
                    check_hresult(m_mapSurface->Factory()->CreateGeometryGroup(D2D1_FILL_MODE_WINDING,
                        arcs.data(), static_cast<UINT32>(arcs.size()), group.put()));
                    brush->SetColor(shade);
                    context->FillGeometry(group.get(), brush.get());
                    hatch(group.get(), D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
                }
                brush->SetColor(Native(accent));
                for (auto const& rendered : m_renderedRegions)
                {
                    if (outlined.contains(rendered.id)) StrokeRegion(context, brush.get(), rendered, 2.5f);
                }
                // The view folder has no region: gathered, its centre takes
                // the outline inside its edge.
                if (auto centre = m_productSunburst.Center(); centre && !m_visualizationItems.empty() &&
                    outlined.contains(m_visualizationItems.front().id))
                {
                    float radius = static_cast<float>(centre->radius) - 1.25f;
                    if (radius > 0) context->DrawEllipse(D2D1::Ellipse({ static_cast<float>(centre->x),
                        static_cast<float>(centre->y) }, radius, radius), brush.get(), 2.5f);
                }
                return;
            }
            if (!m_treemapDrawn) return;
            context->SetAntialiasMode(D2D1_ANTIALIAS_MODE_ALIASED);
            auto const& outline = m_selectionOutline;
            float x = static_cast<float>(outline.x);
            float y = static_cast<float>(outline.y);
            D2D1_RECT_F region = D2D1::RectF(x, y, x + static_cast<float>(std::max(0.0, outline.width)),
                y + static_cast<float>(std::max(0.0, outline.height)));
            // Gathered blocks, leaf or container, keep their colour under an
            // accent outline and stay undimmed, like the selected block.
            std::vector<diskit::renderer::Rect> gathered;
            // The outermost shaded blocks: each shade covers the blocks nested
            // in it once, and stays undimmed like the gathered folder.
            std::vector<diskit::renderer::Rect> shades;
            if (!outlined.empty() || !m_gatheredCovered.empty())
            {
                for (auto const& shared : m_productTreemap.Regions())
                {
                    if (shared.bounds.width < 0.5f || shared.bounds.height < 0.5f) continue;
                    if (outlined.contains(shared.id)) gathered.push_back(shared.bounds);
                    if (!shaded(shared.id) || shared.itemIndex >= m_visualizationItems.size()) continue;
                    auto const& item = m_visualizationItems[shared.itemIndex];
                    if (!item.hasParent || !shaded(item.parent)) shades.push_back(shared.bounds);
                }
                // The view folder has no region; its block is the whole map,
                // which a gathered one outlines and keeps undimmed,
            // and one inside a gathered folder shades, its blocks
                // having a shaded parent.
                if (!m_visualizationItems.empty())
                {
                    uint32_t view = m_visualizationItems.front().id;
                    if (outlined.contains(view)) gathered.push_back({ 0, 0, m_layoutWidth, m_layoutHeight });
                    if (shaded(view)) shades.push_back({ 0, 0, m_layoutWidth, m_layoutHeight });
                }
            }
            if (m_selectionOutlineDrawn)
            {
                // Dim everything outside the shared region and the gathered
                // blocks (even-odd), identically for tree and map input;
                // geometry and hits stay unchanged.
                brush->SetColor(D2D1::ColorF(0, 0, 0, 180 / 255.0f));
                auto* factory = m_mapSurface->Factory();
                std::vector<D2D1_RECT_F> clear{ region };
                for (auto const* list : { &gathered, &shades })
                {
                    for (auto const& bounds : *list)
                    {
                        clear.push_back(D2D1::RectF(bounds.x, bounds.y, bounds.x + bounds.width, bounds.y + bounds.height));
                    }
                }
                // Treemap blocks are nested or disjoint. A block inside another
                // undimmed one is dropped, so even-odd never re-dims an overlap.
                // simplified: an O(n²) containment scan over the selected,
                // gathered and outermost shaded blocks; union the geometries if
                // gathering grows to thousands of items.
                std::sort(clear.begin(), clear.end(), [](auto const& a, auto const& b) {
                    return (a.right - a.left) * (a.bottom - a.top) > (b.right - b.left) * (b.bottom - b.top);
                });
                std::vector<winrt::com_ptr<ID2D1RectangleGeometry>> rectangles;
                rectangles.emplace_back();
                check_hresult(factory->CreateRectangleGeometry(D2D1::RectF(0, 0, m_layoutWidth, m_layoutHeight),
                    rectangles.back().put()));
                std::vector<D2D1_RECT_F> kept;
                for (auto const& rect : clear)
                {
                    if (std::any_of(kept.begin(), kept.end(), [&](auto const& outer) {
                        constexpr float Slack = 0.5f;
                        return rect.left >= outer.left - Slack && rect.top >= outer.top - Slack &&
                            rect.right <= outer.right + Slack && rect.bottom <= outer.bottom + Slack;
                    })) continue;
                    kept.push_back(rect);
                    rectangles.emplace_back();
                    check_hresult(factory->CreateRectangleGeometry(rect, rectangles.back().put()));
                }
                std::vector<ID2D1Geometry*> parts;
                for (auto const& rectangle : rectangles) parts.push_back(rectangle.get());
                winrt::com_ptr<ID2D1GeometryGroup> group;
                check_hresult(factory->CreateGeometryGroup(D2D1_FILL_MODE_ALTERNATE, parts.data(),
                    static_cast<UINT32>(parts.size()), group.put()));
                context->FillGeometry(group.get(), brush.get());
            }
            brush->SetColor(shade);
            for (auto const& bounds : shades) context->FillRectangle(Inset(bounds, 0), brush.get());
            if (!shades.empty())
            {
                // Block labels in shaded blocks stay clear of the hatch: each
                // lies inside one outermost shade, so even-odd leaves it a hole.
                // simplified: assumes labels never overlap one another.
                auto* factory = m_mapSurface->Factory();
                std::vector<winrt::com_ptr<ID2D1RectangleGeometry>> rectangles;
                auto add = [&](D2D1_RECT_F const& rect) {
                    rectangles.emplace_back();
                    check_hresult(factory->CreateRectangleGeometry(rect, rectangles.back().put()));
                };
                for (auto const& bounds : shades) add(Inset(bounds, 0));
                for (auto const& label : m_productTreemap.Labels())
                {
                    if (!shaded(label.id)) continue;
                    add(D2D1::RectF(static_cast<float>(label.x), static_cast<float>(label.y),
                        static_cast<float>(label.x + label.width), static_cast<float>(label.y + label.height)));
                }
                std::vector<ID2D1Geometry*> parts;
                for (auto const& rectangle : rectangles) parts.push_back(rectangle.get());
                winrt::com_ptr<ID2D1GeometryGroup> group;
                check_hresult(factory->CreateGeometryGroup(D2D1_FILL_MODE_ALTERNATE, parts.data(),
                    static_cast<UINT32>(parts.size()), group.put()));
                hatch(group.get(), D2D1_ANTIALIAS_MODE_ALIASED);
                context->SetAntialiasMode(D2D1_ANTIALIAS_MODE_ALIASED);
            }
            // Match and gathered outlines stay visible over the dim, under the outline.
            brush->SetColor(Native(accent));
            for (auto const& [bounds, mark] : m_emphasisMarks)
            {
                if (mark == EmphasisMark::Outline) context->DrawRectangle(Inset(bounds, 1.0f + 1.25f), brush.get(), 2.5f);
            }
            for (auto const& bounds : gathered) context->DrawRectangle(Inset(bounds, 1.0f + 1.25f), brush.get(), 2.5f);
            if (m_selectionOutlineDrawn)
            {
                diskit::renderer::Rect bounds{ region.left, region.top, region.right - region.left, region.bottom - region.top };
                brush->SetColor(D2D1::ColorF(0, 0, 0, 1));
                context->DrawRectangle(Inset(bounds, 2.0f), brush.get(), 4.0f);
                brush->SetColor(D2D1::ColorF(1, 1, 1, 1));
                context->DrawRectangle(Inset(bounds, 2.0f), brush.get(), 2.0f);
            }
        }), false);
    }
    catch (...)
    {
        return MapPainted(to_hresult(), false);
    }

    HRESULT MainWindow::PaintMapFocus() try
    {
        if (m_mapPaintDeferred || !m_mapSurface) return S_FALSE;
        DISKIT_BENCHMARK_SPAN("map.paintFocus");
        auto text = BrushColor(ThemeTextBrushProbe().Foreground(), winrt::Windows::UI::Color{ 255, 0, 0, 0 });
        auto accent = BrushColor(ThemeBrushProbe().Background(), winrt::Windows::UI::Color{ 255, 0, 120, 212 });
        bool treemap = TreemapActive();
        // Sunburst outlines the selection in File Types too (D8 decision),
        // and the Results list's Smaller Objects group as its chart group.
        uint32_t selected = !treemap ? ChartNode(m_selectedNode) : UINT32_MAX;
        // The type selected in Results File Types, darkened in the chart, is
        // outlined as a selected group is.
        uint32_t selectedType = UINT32_MAX;
        if (EmphasizedTypeBranch())
        {
            for (auto const& item : m_visualizationItems)
            {
                if (item.depth == 1 && item.kind == L"fileTypeGroup" && item.name == m_selectedFileType) selectedType = item.id;
            }
        }
        uint32_t current = m_visualizationFocused ? m_currentVisualizationNode : UINT32_MAX;
        return MapPainted(m_mapSurface->Draw(FocusLayer, [&](ID2D1DeviceContext* context) {
            context->SetAntialiasMode(treemap ? D2D1_ANTIALIAS_MODE_ALIASED : D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
            winrt::com_ptr<ID2D1SolidColorBrush> brush;
            brush.copy_from(MapBrush(context));
            // Strongest last: hovered over current over selected.
            std::pair<uint32_t, std::pair<winrt::Windows::UI::Color, float>> strokes[] = {
                { selectedType, { text, 2.5f } },
                { selected, { text, 2.5f } },
                { current, { accent, 3.5f } },
                { m_hoveredNode, { accent, 4.0f } },
            };
            for (auto const& [id, style] : strokes)
            {
                if (id == UINT32_MAX) continue;
                RenderedRegion const* rendered = nullptr;
                if (auto found = m_renderedIndex.find(id); found != m_renderedIndex.end()) rendered = &m_renderedRegions[found->second];
                // A bordered Treemap container is a hit target and keyboard
                // stop too, so it is stroked at its shared bounds.
                // simplified: a linear scan of the bordered containers per
                // stroke, at most three per paint and bounded by the 10,000-item
                // presentation limit; index them by id if that limit grows.
                RenderedRegion border{};
                if (!rendered && treemap)
                {
                    auto regions = m_productTreemap.Regions();
                    for (uint32_t index : m_treemapBorders)
                    {
                        auto const& region = regions[index];
                        if (region.id != id) continue;
                        border = RenderedRegion{ region.id, region.color,
                            { region.id, static_cast<uint32_t>(region.itemIndex), region.bounds, 0, 0, 0, 0, region.color, false },
                            nullptr, region.hiddenDepth > 0 };
                        rendered = &border;
                        break;
                    }
                }
                // The Treemap's view folder has no region; its block is the
                // whole map.
                if (!rendered && treemap && id == current && !m_visualizationItems.empty() && id == m_visualizationItems.front().id)
                {
                    border.region.bounds = { 0, 0, m_layoutWidth, m_layoutHeight };
                    rendered = &border;
                }
                if (!rendered) continue;
                // An undrawn deeper level keeps the accent, as the selected outline did.
                brush->SetColor(Native(rendered->hidesDepth ? accent : style.first));
                StrokeRegion(context, brush.get(), *rendered, style.second);
            }
        }), false);
    }
    catch (...)
    {
        return MapPainted(to_hresult(), false);
    }

    void MainWindow::ApplyAllRegionEmphasis()
    {
        PaintMapBase();
        PaintMapFocus();
    }
}
