// Opt-in Windows workspace benchmark build only. Drives the production
// routes in-process (scan, window resize, splitter drag, map selection, hover
// details, type emphasis, tree expansion and paging, mode switches) and
// records the time until the native presentation settles. It adds no product
// behavior: actions call the same members native input calls, and every
// decision still comes from the shared core.
#include "pch.h"
#include "MainWindow.xaml.h"

#include <array>
#include <cmath>
#include <coroutine>
#include <optional>

using namespace winrt;
using namespace winrt::Microsoft::UI::Xaml;
using namespace winrt::Microsoft::UI::Xaml::Controls;
using namespace winrt::Windows::Data::Json;
namespace benchmark = diskit::benchmark;

namespace
{
    constexpr uint32_t WarmupSamples = 1;
    constexpr uint32_t MeasuredSamples = 7;
    constexpr double SettleTimeoutMilliseconds = 120'000;

    // Resume after every pending higher-priority item, including snapshot
    // delivery, shared replies, input and layout.
    struct Yield
    {
        Microsoft::UI::Dispatching::DispatcherQueue queue;
        bool await_ready() const noexcept { return false; }
        void await_suspend(std::coroutine_handle<> handle) const
        {
            if (!queue.TryEnqueue(Microsoft::UI::Dispatching::DispatcherQueuePriority::Low,
                    [handle] { handle.resume(); }))
            {
                throw hresult_error(E_FAIL, L"the dispatcher queue refused the benchmark");
            }
        }
        void await_resume() const noexcept {}
    };

    IJsonValue Number(double value) { return JsonValue::CreateNumberValue(value); }
    IJsonValue Text(std::wstring const& value) { return JsonValue::CreateStringValue(value); }

    JsonObject SpanSummary(bool samples)
    {
        JsonObject spans;
        for (auto const& [name, span] : benchmark::Spans())
        {
            JsonObject entry;
            entry.SetNamedValue(L"count", Number(static_cast<double>(span.count)));
            entry.SetNamedValue(L"totalMs", Number(span.total));
            entry.SetNamedValue(L"maximumMs", Number(span.maximum));
            if (samples)
            {
                JsonArray values;
                for (double value : span.samples) values.Append(Number(value));
                entry.SetNamedValue(L"samplesMs", values);
            }
            spans.SetNamedValue(to_hstring(name), entry);
        }
        return spans;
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
}

namespace winrt::DiskitWinApp::implementation
{
    void MainWindow::ConfigureWorkspaceBenchmark(std::wstring const& output, std::wstring const& scanPath)
    {
        m_benchmarkOutput = output;
        m_benchmarkScanPath = scanPath;
        if (m_benchmarkOutput.empty() || m_benchmarkScanPath.empty()) return;
        // Launch condition only: the same native route as the Treemap button.
        SetVisualizationMode(diskit::renderer::Mode::Treemap);
        RunWorkspaceBenchmark();
    }

    std::wstring MainWindow::BenchmarkPending()
    {
        if (m_benchmarkState != L"complete") return L"the scan has not completed";
        auto canvas = VisualizationCanvas();
        // A resize preview scales the previous frame until settlement.
        bool previewing = m_resizePreview;
        if (previewing && !m_benchmarkAllowPreview) return L"a resize preview awaits settlement";
        if (!previewing && (std::abs(canvas.ActualWidth() - m_benchmarkLayoutWidth) > 0.5 ||
            std::abs(canvas.ActualHeight() - m_benchmarkLayoutHeight) > 0.5))
        {
            return L"the chart layout does not match the canvas";
        }
        if (!TreemapActive()) return {};
        if (m_treeFetchScheduled || m_treeRevealNeeded) return L"tree pages are being requested";
        for (auto const& [parent, page] : m_treePages)
        {
            (void)parent;
            if (page.loading) return L"a tree page is loading";
        }
        if (!m_treeWorkspace->Idle()) return L"a shared request awaits its reply";
        auto const& state = m_treeWorkspace->State();
        if (!state) return L"the tree state is absent";
        if (state->selected && m_selectedNode != *state->selected) return L"the selection is not presented";
        auto const& types = m_treeWorkspace->Types();
        if (!types || types->phase != L"ready") return L"File Types are not ready";
        if (types->rows != m_workspaceTypeRows) return L"File Types rows are not presented";
        if (m_paintedEmphasis != types->emphasized) return L"type emphasis is not painted";
        return {};
    }

    // Waits until the operation's own condition and the general presentation
    // are settled, flushes pending layout, then waits for two more frames.
    winrt::Windows::Foundation::IAsyncAction MainWindow::BenchmarkSettle(
        double start, std::function<bool()> done, std::wstring operation)
    {
        auto queue = DispatcherQueue();
        auto root = Content().as<UIElement>();
        for (;;)
        {
            co_await Yield{ queue };
            auto pending = done() ? BenchmarkPending() : std::wstring(L"the operation has not completed");
            if (pending.empty())
            {
                {
                    DISKIT_BENCHMARK_SPAN("layout.flush");
                    root.UpdateLayout();
                }
                pending = done() ? BenchmarkPending() : std::wstring(L"the operation has not completed");
                if (pending.empty()) break;
            }
            if (benchmark::Now() - start > SettleTimeoutMilliseconds)
            {
                throw hresult_error(E_FAIL, hstring(operation + L" did not settle: " + pending));
            }
        }
        m_benchmarkSettled = benchmark::Now() - start;
        m_benchmarkFrames = 0;
        // Revoked on every exit, a refused Yield's throw included.
        auto rendering = Media::CompositionTarget::Rendering(auto_revoke, [this](auto&&, auto&&) { ++m_benchmarkFrames; });
        while (m_benchmarkFrames < 2)
        {
            co_await Yield{ queue };
            if (benchmark::Now() - start > SettleTimeoutMilliseconds)
            {
                throw hresult_error(E_FAIL, hstring(operation + L" presented no frame"));
            }
        }
        rendering.revoke();
        m_benchmarkFrame = benchmark::Now() - start;
    }

    // Each sample runs every phase in order; each phase is timed from its
    // action through its own settled presentation. The first sample warms up.
    winrt::Windows::Foundation::IAsyncAction MainWindow::BenchmarkMeasure(
        JsonArray metrics,
        std::vector<BenchmarkPhase> phases)
    {
        std::vector<JsonArray> settled(phases.size());
        std::vector<JsonArray> frames(phases.size());
        std::vector<JsonArray> spans(phases.size());
        for (uint32_t sample = 0; sample < WarmupSamples + MeasuredSamples; ++sample)
        {
            for (size_t index = 0; index < phases.size(); ++index)
            {
                auto const& phase = phases[index];
                benchmark::Spans().clear();
                m_benchmarkAllowPreview = phase.allowPreview;
                double start = benchmark::Now();
                benchmark::SampleStart() = start;
                phase.act(sample);
                auto done = phase.done;
                co_await BenchmarkSettle(start, [done, sample] { return done(sample); }, phase.name);
                m_benchmarkAllowPreview = false;
                if (phase.check) phase.check(sample);
                if (sample < WarmupSamples) continue;
                settled[index].Append(Number(m_benchmarkSettled));
                frames[index].Append(Number(m_benchmarkFrame));
                spans[index].Append(SpanSummary(false));
            }
        }
        for (size_t index = 0; index < phases.size(); ++index)
        {
            JsonObject metric;
            metric.SetNamedValue(L"name", Text(phases[index].name));
            metric.SetNamedValue(L"operations", Number(1));
            metric.SetNamedValue(L"settledMs", settled[index]);
            metric.SetNamedValue(L"frameMs", frames[index]);
            metric.SetNamedValue(L"spans", spans[index]);
            metrics.Append(metric);
        }
    }

    JsonObject MainWindow::BenchmarkShape()
    {
        JsonObject shape;
        uint32_t leaves = 0;
        uint32_t containers = 0;
        for (auto const& region : m_productTreemap.Regions()) (region.container ? containers : leaves) += 1;
        shape.SetNamedValue(L"visualizationItems", Number(static_cast<double>(m_visualizationItems.size())));
        shape.SetNamedValue(L"treemapRegions", Number(static_cast<double>(m_productTreemap.Regions().size())));
        shape.SetNamedValue(L"treemapLeaves", Number(leaves));
        shape.SetNamedValue(L"treemapContainers", Number(containers));
        shape.SetNamedValue(L"treemapLabels", Number(static_cast<double>(m_productTreemap.Labels().size())));
        // Painted primitives: blocks, container fills and borders.
        shape.SetNamedValue(L"paintedShapes", Number(static_cast<double>(
            m_renderedRegions.size() + m_treemapFills.size() + m_treemapBorders.size())));
        shape.SetNamedValue(L"emphasisShapes", Number(static_cast<double>(m_emphasisMarks.size())));
        shape.SetNamedValue(L"treeNodes", Number(static_cast<double>(m_treeNodes.size())));
        shape.SetNamedValue(L"treePages", Number(static_cast<double>(m_treePages.size())));
        uint32_t pageRows = 0;
        for (auto const& [parent, page] : m_treePages)
        {
            (void)parent;
            pageRows = std::max(pageRows, static_cast<uint32_t>(page.rows.size()));
        }
        shape.SetNamedValue(L"largestTreePage", Number(pageRows));
        uint32_t realized = 0;
        if (m_treeList && m_treeList.ItemsPanelRoot()) realized = m_treeList.ItemsPanelRoot().Children().Size();
        shape.SetNamedValue(L"realizedTreeContainers", Number(realized));
        shape.SetNamedValue(L"typeRows", Number(static_cast<double>(m_workspaceTypeRows.size())));
        shape.SetNamedValue(L"rankedRows", Number(static_cast<double>(m_rankedRows.size())));
        shape.SetNamedValue(L"canvasWidth", Number(VisualizationCanvas().ActualWidth()));
        shape.SetNamedValue(L"canvasHeight", Number(VisualizationCanvas().ActualHeight()));
        return shape;
    }

    winrt::fire_and_forget MainWindow::RunWorkspaceBenchmark()
    {
        auto strong = get_strong();
        auto queue = DispatcherQueue();
        JsonObject report;
        report.SetNamedValue(L"schema", Number(1));
        report.SetNamedValue(L"benchmark", Text(L"windows-workspace"));
        report.SetNamedValue(L"root", Text(m_benchmarkScanPath));
        report.SetNamedValue(L"warmupSamples", Number(WarmupSamples));
        JsonArray metrics;
        std::wstring failure;
        std::vector<std::wstring> invariants;
        HWND handle{};
        try
        {
            check_hresult(this->try_as<::IWindowNative>()->get_WindowHandle(&handle));
            // A fixed restored window, so every run lays out the same canvas.
            ShowWindow(handle, SW_RESTORE);
            SetWindowPos(handle, nullptr, 40, 40, 1600, 1000, SWP_NOZORDER | SWP_NOACTIVATE);
            // The default splitter positions, not the saved ones: a saved upper
            // share of 0.74 left the map at its minimum height, which the
            // splitter-drag step could not change.
            m_upperFraction = 0.45;
            m_treeFraction = 0.70;
            ApplyWorkspaceFractions();
            // Let the window present before the scan starts.
            for (uint32_t frame = 0; frame < 30; ++frame) co_await Yield{ queue };

            // Scan: progressive publications through terminal presentation.
            // Arrivals are measured from the scan action, as each phase's are
            // from its own.
            benchmark::Spans().clear();
            double scanStart = benchmark::Now();
            benchmark::SampleStart() = scanStart;
            StartScan(m_benchmarkScanPath);
            co_await BenchmarkSettle(scanStart, [] { return true; }, L"scan");
            JsonObject scan;
            scan.SetNamedValue(L"settledMs", Number(m_benchmarkSettled));
            scan.SetNamedValue(L"frameMs", Number(m_benchmarkFrame));
            scan.SetNamedValue(L"spans", SpanSummary(true));
            report.SetNamedValue(L"scan", scan);
            report.SetNamedValue(L"shape", BenchmarkShape());

            auto const& state = m_treeWorkspace->State();
            if (!state) throw hresult_error(E_FAIL, L"no tree state after the scan");
            uint32_t root = state->root;

            // Two distinct, retained, non-synthetic, non-root regions: files
            // first (largest first), then directories when every presented
            // leaf is an aggregate of smaller items.
            std::vector<diskit::product::TreemapRegion> candidates;
            for (auto const& region : m_productTreemap.Regions())
            {
                if (region.itemIndex == 0 || region.itemIndex >= m_visualizationItems.size()) continue;
                auto const& item = m_visualizationItems[region.itemIndex];
                if (item.aggregate || item.kind == L"fileTypeGroup") continue;
                candidates.push_back(region);
            }
            std::sort(candidates.begin(), candidates.end(), [](auto const& lhs, auto const& rhs) {
                if (lhs.container != rhs.container) return !lhs.container;
                return lhs.bounds.width * lhs.bounds.height > rhs.bounds.width * rhs.bounds.height;
            });
            if (candidates.size() < 2) throw hresult_error(E_FAIL, L"fewer than two selectable regions");
            std::array<diskit::product::TreemapRegion, 2> targets{ candidates[0], candidates[1] };
            JsonArray targetIds;
            for (auto const& target : targets)
            {
                JsonObject entry;
                entry.SetNamedValue(L"id", Number(target.id));
                entry.SetNamedValue(L"container", JsonValue::CreateBooleanValue(target.container));
                targetIds.Append(entry);
            }
            report.SetNamedValue(L"targets", targetIds);

            // Window resize and splitter drag: one size change each. A step
            // counts once its frame is presented (a scaled preview frame
            // counts); settled waits for the shared layout at the new size.
            float previousWidth = 0;
            auto resize = [&](uint32_t sample, int base) {
                previousWidth = static_cast<float>(VisualizationCanvas().ActualWidth());
                int width = sample % 2 ? base : base - static_cast<int>((sample / 2) % 4 + 1) * 40;
                SetWindowPos(handle, nullptr, 0, 0, width, 1000 - static_cast<int>(sample % 3) * 24,
                    SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
            };
            auto resized = [&](uint32_t) {
                return std::abs(VisualizationCanvas().ActualWidth() - previousWidth) > 0.5;
            };
            // A step presents the scaled previous frame with map hits paused;
            // a settled frame restores current geometry and hits.
            auto center = [&] {
                auto const& target = targets[0];
                return std::pair{ target.bounds.x + target.bounds.width * 0.5f,
                    target.bounds.y + target.bounds.height * 0.5f };
            };
            auto previewing = [&](uint32_t) {
                auto [x, y] = center();
                if (!m_resizePreview) invariants.push_back(L"a size change presented no resize preview");
                else if (HitVisualization(x, y) != UINT32_MAX) invariants.push_back(L"a resize preview kept map hits");
            };
            auto settledFrame = [&](uint32_t) {
                if (m_resizePreview) invariants.push_back(L"a settled frame kept the resize preview");
                bool hit = false;
                for (auto const& region : m_productTreemap.Regions())
                {
                    if (region.id != targets[0].id) continue;
                    hit = HitVisualization(region.bounds.x + region.bounds.width * 0.5f,
                        region.bounds.y + region.bounds.height * 0.5f) != UINT32_MAX;
                }
                if (!hit) invariants.push_back(L"a settled frame has no map hit at the target");
            };
            BenchmarkPhase resizeStep{ L"window-resize-step", [&](uint32_t sample) { resize(sample, 1600); }, resized };
            resizeStep.allowPreview = true;
            resizeStep.check = previewing;
            co_await BenchmarkMeasure(metrics, { resizeStep });
            co_await BenchmarkSettle(benchmark::Now(), [] { return true; }, L"settle resize steps");
            BenchmarkPhase resizeSettled{ L"window-resize-settled", [&](uint32_t sample) { resize(sample, 1580); }, resized };
            resizeSettled.check = settledFrame;
            co_await BenchmarkMeasure(metrics, { resizeSettled });
            SetWindowPos(handle, nullptr, 0, 0, 1600, 1000, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
            co_await BenchmarkSettle(benchmark::Now(), [] { return true; }, L"restore size");

            float previousHeight = 0;
            auto drag = [&](uint32_t sample) {
                previousHeight = static_cast<float>(VisualizationCanvas().ActualHeight());
                AdjustWorkspaceFraction(true, sample % 2 ? -0.02 : 0.02, false);
            };
            auto dragged = [&](uint32_t) {
                return std::abs(VisualizationCanvas().ActualHeight() - previousHeight) > 0.5;
            };
            BenchmarkPhase dragStep{ L"splitter-drag-step", drag, dragged };
            dragStep.allowPreview = true;
            dragStep.check = previewing;
            co_await BenchmarkMeasure(metrics, { dragStep });
            co_await BenchmarkSettle(benchmark::Now(), [] { return true; }, L"settle drag steps");
            BenchmarkPhase dragSettled{ L"splitter-drag-settled", drag, dragged };
            dragSettled.check = settledFrame;
            co_await BenchmarkMeasure(metrics, { dragSettled });
            m_upperFraction = 0.45;
            ApplyWorkspaceFractions();
            // The drags are not the person's layout, so leaving Treemap saves none.
            m_workspacePreferencesDirty = false;
            co_await BenchmarkSettle(benchmark::Now(), [] { return true; }, L"restore splitter");

            // Map selection: the pointer command for alternating leaves,
            // through reveal of the selected tree row and the map outline.
            co_await BenchmarkMeasure(metrics, { { L"map-selection",
                [&](uint32_t sample) {
                    auto const& target = targets[sample % 2];
                    m_currentVisualizationNode = target.id;
                    m_treeWorkspace->Command(7, target.id);
                },
                [&](uint32_t sample) {
                    auto const& current = m_treeWorkspace->State();
                    uint32_t id = targets[sample % 2].id;
                    auto selected = TreeNodeID(WorkspaceTree().SelectedNode());
                    return current && current->selected == id && m_selectedNode == id &&
                        m_selectionOutlineDrawn && selected == id;
                } } });
            if (m_selectionOutline.representation != 1) invariants.push_back(L"map selection outline is not exact");

            // Hover: alternating leaves through retained full-path details.
            co_await BenchmarkMeasure(metrics, { { L"map-hover-details",
                [&](uint32_t sample) {
                    auto const& target = targets[sample % 2];
                    SetHoveredVisualizationNode(target.id, true,
                        target.bounds.x + target.bounds.width * 0.5f,
                        target.bounds.y + target.bounds.height * 0.5f);
                },
                [&](uint32_t sample) {
                    return m_chartDetailsNode == targets[sample % 2].id &&
                        VisualizationCallout().Visibility() == Visibility::Visible &&
                        CalloutPath().Visibility() == Visibility::Visible &&
                        !CalloutPath().Text().empty();
                } } });
            // Pointer movement within the same target only moves the details.
            co_await BenchmarkMeasure(metrics, { { L"map-hover-move",
                [&](uint32_t sample) {
                    auto const& target = targets[(WarmupSamples + MeasuredSamples - 1) % 2];
                    SetHoveredVisualizationNode(target.id, true,
                        target.bounds.x + target.bounds.width * (0.3f + 0.05f * static_cast<float>(sample % 4)),
                        target.bounds.y + target.bounds.height * 0.5f);
                },
                [](uint32_t) { return true; } } });
            SetHoveredVisualizationNode(UINT32_MAX, false);

            // Independent type emphasis, alternating the two largest types.
            std::vector<std::wstring> types;
            for (auto const& row : m_workspaceTypeRows)
            {
                if (types.size() < 2) types.push_back(row.type);
            }
            if (types.empty()) throw hresult_error(E_FAIL, L"no File Types rows");
            auto emphasis = [&types](uint32_t sample) -> std::optional<std::wstring> {
                if (types.size() == 1 && sample % 2) return std::nullopt;
                return types[sample % types.size()];
            };
            BenchmarkPhase typeEmphasis{ L"type-emphasis",
                [&](uint32_t sample) { m_treeWorkspace->Emphasize(emphasis(sample)); },
                [&](uint32_t sample) { return m_paintedEmphasis == emphasis(sample); } };
            // Each sample checks its own action: a requested emphasis paints
            // matches, a cleared one leaves none painted.
            typeEmphasis.check = [&](uint32_t sample) {
                if (emphasis(sample))
                {
                    if (m_paintedTypeMatches.empty()) invariants.push_back(L"type emphasis painted no matches");
                }
                else if (!m_paintedTypeMatches.empty() || !m_emphasisMarks.empty())
                {
                    invariants.push_back(L"cleared type emphasis left painted matches");
                }
            };
            co_await BenchmarkMeasure(metrics, { typeEmphasis });
            m_treeWorkspace->Emphasize(std::nullopt);
            co_await BenchmarkSettle(benchmark::Now(), [this] { return !m_paintedEmphasis; }, L"clear emphasis");

            // Tree: expansion and collapse of the first root directory, and
            // next/first page replacement of the first parent with a next page.
            std::optional<uint32_t> directory;
            if (auto page = m_treePages.find(root); page != m_treePages.end())
            {
                for (auto const& row : page->second.rows)
                {
                    if (row.hasChildren && row.kind == L"directory") { directory = row.id; break; }
                }
            }
            auto expanded = [this](uint32_t id) {
                auto const& current = m_treeWorkspace->State();
                return current && current->expanded.contains(id);
            };
            auto pageReady = [this](uint32_t id, bool later) {
                auto found = m_treePages.find(id);
                return found != m_treePages.end() && !found->second.loading &&
                    found->second.later == later && found->second.error.empty() && !found->second.rows.empty();
            };
            if (directory)
            {
                uint32_t id = *directory;
                if (expanded(id))
                {
                    m_treeWorkspace->Command(0, id);
                    co_await BenchmarkSettle(benchmark::Now(), [&] { return !expanded(id); }, L"initial collapse");
                }
                co_await BenchmarkMeasure(metrics, {
                    { L"tree-expand",
                        [&](uint32_t) { m_treeWorkspace->Command(1, id); },
                        [&](uint32_t) { return expanded(id) && pageReady(id, false); } },
                    { L"tree-collapse",
                        [&](uint32_t) { m_treeWorkspace->Command(0, id); },
                        [&](uint32_t) { return !expanded(id); } } });
                m_treeWorkspace->Command(1, id);
                co_await BenchmarkSettle(benchmark::Now(), [&] { return expanded(id) && pageReady(id, false); },
                    L"expand for paging");
            }
            std::optional<uint32_t> paged;
            for (uint32_t candidate : { directory.value_or(root), root })
            {
                auto found = m_treePages.find(candidate);
                if (!paged && found != m_treePages.end() && found->second.next) paged = candidate;
            }
            if (paged)
            {
                uint32_t id = *paged;
                co_await BenchmarkMeasure(metrics, {
                    { L"tree-next-page",
                        [&](uint32_t) { RequestTreePage(id, true); },
                        [&](uint32_t) { return pageReady(id, true); } },
                    { L"tree-first-page",
                        [&](uint32_t) { RequestTreePage(id, false); },
                        [&](uint32_t) { return pageReady(id, false); } } });
            }
            report.SetNamedValue(L"interactionShape", BenchmarkShape());

            // Mode switches through the Sunburst and back to the workspace.
            co_await BenchmarkMeasure(metrics, {
                { L"mode-to-sunburst",
                    [&](uint32_t) { SetVisualizationMode(diskit::renderer::Mode::Sunburst); },
                    [&](uint32_t) { return !TreemapActive(); } },
                { L"mode-to-treemap",
                    [&](uint32_t) { SetVisualizationMode(diskit::renderer::Mode::Treemap); },
                    [&](uint32_t) { return TreemapActive() && pageReady(root, false); } } });
        }
        catch (hresult_error const& error)
        {
            failure = error.message().c_str();
        }
        catch (std::exception const& error)
        {
            failure = to_hstring(error.what()).c_str();
        }
        report.SetNamedValue(L"metrics", metrics);
        JsonArray invariantFailures;
        for (auto const& invariant : invariants) invariantFailures.Append(Text(invariant));
        report.SetNamedValue(L"invariantFailures", invariantFailures);
        report.SetNamedValue(L"status", Text(failure.empty() && invariants.empty() ? L"pass" : L"fail"));
        if (!failure.empty()) report.SetNamedValue(L"failure", Text(failure));
        std::wstring publication;
        if (DWORD error = WriteDiagnosticFile(m_benchmarkOutput, Utf8(report.Stringify().c_str()), true, publication))
        {
            // A run whose report is missing or stale must not end like a
            // completed one: the Windows error becomes the exit code.
            ReportDiagnosticFailure(L"The workspace benchmark report was not published: " + publication);
            TerminateProcess(GetCurrentProcess(), error);
        }
        Close();
    }
}
