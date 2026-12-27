import struct DiskitProductCore.HierarchyLayout
@testable import DiskitScanner
import DiskitLocalization
import XCTest
import SwiftUI
import os
@testable import Diskit

private actor OperationRecorder {
    private var values: [String] = []

    func append(_ value: String) {
        values.append(value)
    }

    func snapshot() -> [String] {
        values
    }
}

// Adapter-boundary control only: publications still traverse ScanService and the
// production native refresh scheduler. Polling is cancellable, including failures.
private actor ProgressiveTraversalGate {
    private var released: Set<Int> = []
    private var opened = false
    private var entered: Set<Int> = []

    func release(_ batch: Int) { released.insert(batch) }
    func releaseAll() { opened = true }
    func wait(_ batch: Int) async throws {
        entered.insert(batch)
        while !opened && !released.contains(batch) {
            try await Task.sleep(for: .milliseconds(1))
        }
        try Task.checkCancellation()
    }

    nonisolated func token() -> ScanRootToken {
        ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "progressive", kind: .directory, reportedBytes: 0),
                directory: TraversalDirectory { _, _ in
                    TraversalEnumeration(entries: (0..<9).map { batch in
                        TraversalEntry(
                            record: DiscoveredEntry(displayName: "batch-\(batch)", kind: .directory, reportedBytes: 0),
                            directory: TraversalDirectory { _, _ in
                                try await self.wait(batch)
                                return TraversalEnumeration(entries: batch == 8 ? [] : (0..<320).map { index in
                                    TraversalEntry(record: DiscoveredEntry(
                                        displayName: "file-\(batch)-\(index)-日本語." + (index.isMultiple(of: 2) ? "txt" : "pdf"),
                                        kind: .regularFile, reportedBytes: 4096))
                                })
                            })
                    })
                }, metric: .allocatedBytes, mediaClass: .localSolidState)
        }
    }
}

// Holds a root resolution, a traversal or an inspection validation until the
// test releases it, passing or failing. Counts are read without suspension so
// waitUntil can poll them; waiting is cancellable.
private final class HoldGate: Sendable {
    private struct Refused: Error {}
    private struct State { var outcome: Bool?; var entered = 0; var exited = 0 }
    private let state: OSAllocatedUnfairLock<State>

    init(open: Bool = false) { state = OSAllocatedUnfairLock(initialState: State(outcome: open ? true : nil)) }
    var entered: Int { state.withLock { $0.entered } }
    var exited: Int { state.withLock { $0.exited } }
    func hold() { state.withLock { $0.outcome = nil } }
    func release(passing: Bool = true) { state.withLock { $0.outcome = passing } }
    func wait() async throws {
        state.withLock { $0.entered += 1 }
        defer { state.withLock { $0.exited += 1 } }
        while true {
            switch state.withLock({ $0.outcome }) {
            case true?: return
            case false?: throw Refused()
            case nil: try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    // One directory holding one file, with an inspection resolver for the root.
    static func token(root: HoldGate, traversal: HoldGate, inspection: HoldGate) -> ScanRootToken {
        ScanRootToken {
            try await root.wait()
            return ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "held", kind: .directory, reportedBytes: 0,
                    inspectionIdentity: AdapterInspectionIdentity(high: 0, low: 1)),
                directory: TraversalDirectory { _, _ in
                    try await traversal.wait()
                    return TraversalEnumeration(entries: [TraversalEntry(record: DiscoveredEntry(
                        displayName: "file.txt", kind: .regularFile, reportedBytes: 4096))])
                }, metric: .allocatedBytes, mediaClass: .localSolidState,
                inspection: InspectionResolver { _, _ in
                    AdapterInspectionTarget { try await inspection.wait() }
                })
        }
    }
}

// One folder holding file.txt. The first inspection validation after `arm`
// runs the armed action on the main actor, then passes.
private final class InspectionTrigger: Sendable {
    private let action = OSAllocatedUnfairLock<(@MainActor @Sendable () -> Void)?>(initialState: nil)

    var armed: Bool { action.withLock { $0 != nil } }
    func arm(_ body: @escaping @MainActor @Sendable () -> Void) { action.withLock { $0 = body } }

    func token() -> ScanRootToken {
        ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "source", kind: .directory, reportedBytes: 0,
                    inspectionIdentity: AdapterInspectionIdentity(high: 0, low: 1)),
                directory: TraversalDirectory { _, _ in
                    TraversalEnumeration(entries: [TraversalEntry(record: DiscoveredEntry(
                        displayName: "file.txt", kind: .regularFile, reportedBytes: 4096,
                        inspectionIdentity: AdapterInspectionIdentity(high: 0, low: 2)))])
                }, metric: .allocatedBytes, mediaClass: .localSolidState,
                inspection: InspectionResolver { _, _ in
                    AdapterInspectionTarget {
                        let body = self.action.withLock { slot in
                            defer { slot = nil }
                            return slot
                        }
                        await body?()
                    }
                })
        }
    }
}
final class DiskitAppTests: XCTestCase {
    @MainActor
    func testSunburstFileTypeGraphPagingActionsAndChartSwitchRetention() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-sunburst-types-\(UUID().uuidString)", isDirectory: true)
        let nested = fixture.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let bytes = Data(repeating: 7, count: 4096)
        for index in 0..<205 {
            try bytes.write(to: nested.appendingPathComponent("file-\(index).txt"))
        }
        try bytes.write(to: fixture.appendingPathComponent("other.pdf"))
        var opened: [URL] = []
        let model = ScanViewModel(openURL: { opened.append($0); return true })
        model.beginScan(url: fixture, volume: nil)
        disposeScanAtExit(model)
        let types = model.treemapTypes
        try await waitUntil { types.state.phase == .ready }
        XCTAssertFalse(model.treemapWorkspaceActive)
        let hierarchy = model.sunburstSegments
        types.setGrouping(true)
        try await waitUntil { types.graph != nil }
        let group = try XCTUnwrap(types.items.first { $0.node.name == "txt" && $0.node.depth == 1 })
        model.selectSunburstItem(group.node, activate: false)
        XCTAssertEqual(model.selectedNode, group.id)
        XCTAssertEqual(types.state.selectedType, "")
        XCTAssertFalse(model.canInspectSelection)
        XCTAssertFalse(model.canGather(at: group.id))
        model.activateSelection()
        XCTAssertEqual(types.state.selectedType, "txt")
        XCTAssertEqual(types.graph?.pages, 2)
        XCTAssertEqual(types.graph?.members.count, 200)
        let first = try Set(XCTUnwrap(types.graph).members.map(\.id))
        types.selectGroup("txt", page: 1)
        XCTAssertEqual(types.graph?.members.count, 5)
        XCTAssertTrue(try first.isDisjoint(with: XCTUnwrap(types.graph).members.map(\.id)))
        let member = try XCTUnwrap(types.graph?.members.first)
        let node = try XCTUnwrap(types.items.first { $0.id == member.id })
        model.selectSunburstItem(node.node, activate: false)
        XCTAssertTrue(model.canInspectSelection)
        model.openSelection()
        try await waitUntil { opened.count == 1 }
        let file = nested.appendingPathComponent(member.name)
        XCTAssertEqual(opened.first, file)
        XCTAssertTrue(model.toggleGather(at: node.id, selectingTarget: false)) // The chart overlay's Gather.
        await model.gatherPreparationTask?.value
        XCTAssertEqual(model.gatheredFiles.map(\.id), [member.id])
        let segments = types.sunburstSegments
        let shared = HierarchyLayout(items: types.items.map(\.sharedTreemapItem),
            treemap: false, width: 1000, height: 1000)
        XCTAssertEqual(segments.map(\.id), shared.regions.map { $0.item.id })
        for (native, common) in zip(segments, shared.regions) {
            XCTAssertEqual(native.start.radians, common.start, accuracy: 0.000001)
            XCTAssertEqual(native.end.radians - native.start.radians, common.sweep, accuracy: 0.000001)
        }
        model.updateTreemapWorkspace(true)
        try await waitUntil { model.treemapTree.rows[NodeID(rawValue: 0)] != nil }
        model.updateTreemapWorkspace(false)
        XCTAssertEqual(types.state.selectedType, "txt")
        XCTAssertEqual(types.state.page, 1)
        XCTAssertEqual(types.sunburstSegments, segments)
        XCTAssertEqual(model.gatheredFiles.map(\.id), [member.id])
        try FileManager.default.moveItem(at: file, to: fixture.appendingPathComponent("original.txt"))
        try Data("replacement".utf8).write(to: file)
        model.openSelection()
        try await waitUntil { model.actionError != nil }
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(try Data(contentsOf: fixture.appendingPathComponent("original.txt")), bytes)
        types.selectGroup("")
        XCTAssertEqual(types.graph?.selectedType, "")
        types.setGrouping(false)
        XCTAssertEqual(model.sunburstSegments, hierarchy)
        XCTAssertTrue(types.sunburstSegments.isEmpty)
        model.returnToOverview()
        XCTAssertNil(types.state.scope)
        XCTAssertNil(types.graph)
    }

    @MainActor
    func testRankedAggregateAllPagesAndMemberIdentity() async throws {
        let model = ScanViewModel(scanRootToken: { _ in Self.aggregateToken() })
        model.beginScan(url: URL(fileURLWithPath: "/aggregate-fixture"), volume: nil)
        disposeScanAtExit(model)
        try await waitUntil { model.scanState == .complete && !model.listAggregates.isEmpty }
        let group = try XCTUnwrap(model.listAggregates.first)
        XCTAssertEqual(group.memberCount, 1_207)
        XCTAssertTrue(model.openMemberPage(group.id))
        try await waitUntil { model.aggregateExpansion.state == .ready }
        XCTAssertEqual(model.aggregateExpansion.pages, 7)
        var members: [PresentedNode] = []
        for page in 0..<7 {
            model.setAggregatePage(page)
            try await waitUntil { model.aggregateExpansion.state == .ready }
            let loaded = model.memberPageItems
            XCTAssertLessThanOrEqual(loaded.count, 200)
            for member in loaded { XCTAssertTrue(model.canGather(at: member.id)) }
            members += loaded
        }
        XCTAssertEqual(members.count, 1_207)
        XCTAssertEqual(Set(members.map(\.id)).count, 1_207)
        XCTAssertEqual(members.reduce(UInt64(0)) { $0 + $1.bytes }, 3_205)
        let member = try XCTUnwrap(model.memberPageItems.last)
        model.select(member, activate: false)
        XCTAssertEqual(model.selectedNode, member.id)
        XCTAssertEqual(model.focusedNode, NodeID(rawValue: 0))
        // The page shown, asked for again past the last, is not left: its
        // member stays selected, as it is still listed, and its rows are not
        // bound again.
        var memberSends = 0
        let memberSubscription = model.$memberPageItems.dropFirst().sink { _ in memberSends += 1 }
        defer { memberSubscription.cancel() }
        model.setAggregatePage(Int.max)
        XCTAssertEqual(model.aggregateExpansion.page, 6)
        XCTAssertEqual(model.selectedNode, member.id, "a member of the page shown gave way to its group")
        XCTAssertEqual(memberSends, 0, "the page shown was bound again")
        model.setAggregatePage(-1)
        try await waitUntil { model.aggregateExpansion.state == .ready }
        XCTAssertEqual(model.aggregateExpansion.page, 0)
        // A member of the page left gives way to its group.
        XCTAssertEqual(model.selectedNode, group.id)
        // The page shown, opened again, keeps its member selected likewise.
        let first = try XCTUnwrap(model.memberPageItems.first)
        model.select(first, activate: false)
        memberSends = 0
        XCTAssertTrue(model.openMemberPage(group.id))
        XCTAssertEqual(model.aggregateExpansion.state, .ready)
        XCTAssertEqual(model.selectedNode, first.id, "a member of the page shown gave way to its group")
        XCTAssertEqual(memberSends, 0, "the page shown was bound again")
        XCTAssertTrue(model.closeMemberPage())
        XCTAssertNil(model.memberPageGroup)
        XCTAssertTrue(model.memberPageItems.isEmpty)
    }

    /// A Smaller Objects group selects by its display ID, never its first
    /// member's scanner ID; the shared activation opens its member page, and
    /// a second one leaves it open; paging and closing keep the selection, a
    /// listed member giving way to its group; the menu entry reads Collapse
    /// only for the group's own open page, and acts in Ranked Items only (D6
    /// decision).
    @MainActor
    func testSmallerObjectsSelectAndOpenTheirMemberPage() async throws {
        let model = ScanViewModel(scanRootToken: { _ in Self.aggregateToken() })
        model.beginScan(url: URL(fileURLWithPath: "/aggregate-fixture"), volume: nil)
        disposeScanAtExit(model)
        try await waitUntil {
            model.scanState == .complete && !model.listAggregates.isEmpty
                && model.visualizationItems.contains { $0.aggregateMemberCount > 0 }
        }
        let ranked = try XCTUnwrap(model.listAggregates.first)
        let chart = try XCTUnwrap(model.visualizationItems.first { $0.aggregateMemberCount > 0 })
        XCTAssertNotEqual(ranked.id, chart.id, "The ranked and hierarchy groups share an ID")
        XCTAssertEqual(chart.ancestry.last, chart.id)
        XCTAssertNil(model.smallerObjectsMenu(NodeID(rawValue: 0)))
        // A click selects the group without opening its page.
        model.select(chart.node, activate: false)
        XCTAssertEqual(model.selectedNode, chart.id)
        XCTAssertNil(model.memberPageGroup)
        XCTAssertFalse(model.canInspectSelection)
        XCTAssertFalse(model.canGather(at: chart.id))
        XCTAssertFalse(model.canOpenView(at: chart.id))
        XCTAssertEqual(model.smallerObjectsMenu(chart.id)?.collapses, false)
        // A double-click opens it; Return's activation and a second
        // double-click leave it open.
        model.select(chart.node, activate: true)
        XCTAssertEqual(model.memberPageGroup, chart.id)
        try await waitUntil { model.aggregateExpansion.state == .ready }
        // The hierarchy group holds the 1,205 tiny files, 200 to a page.
        XCTAssertEqual(model.aggregateExpansion.pages, 7)
        XCTAssertEqual(model.memberPageItems.count, 200)
        XCTAssertFalse(model.memberPageItems.contains { $0.id == chart.id })
        model.activateSelection()
        XCTAssertEqual(model.memberPageGroup, chart.id)
        XCTAssertEqual(model.smallerObjectsMenu(chart.id)?.collapses, true)
        XCTAssertEqual(model.smallerObjectsMenu(ranked.id)?.collapses, false)
        try await waitUntil { model.aggregateExpansion.state == .ready }
        // Paging keeps an unlisted selection and hands a listed member's to
        // its group.
        model.setAggregatePage(1)
        XCTAssertEqual(model.selectedNode, chart.id)
        try await waitUntil { model.aggregateExpansion.state == .ready }
        let member = try XCTUnwrap(model.memberPageItems.first)
        model.select(member, activate: false)
        model.setAggregatePage(0)
        XCTAssertEqual(model.selectedNode, chart.id)
        try await waitUntil { model.aggregateExpansion.state == .ready }
        // The menu's Collapse closes the page, keeping the selection.
        model.select(try XCTUnwrap(model.memberPageItems.first), activate: false)
        model.toggleMemberPage(chart.id)
        XCTAssertNil(model.memberPageGroup)
        XCTAssertEqual(model.selectedNode, chart.id)
        XCTAssertFalse(model.closeMemberPage())
        // The ranked group selects and opens through Return as well.
        model.selectedNode = ranked.id
        XCTAssertTrue(model.canActivateSelection(focus: nil))
        model.activateSelection()
        XCTAssertEqual(model.memberPageGroup, ranked.id)
        try await waitUntil { model.aggregateExpansion.state == .ready }
        XCTAssertEqual(model.memberPageItems.count, 200)
        // File Types closes the page; there the entry is disabled.
        model.setResultsMode(.fileType)
        XCTAssertNil(model.memberPageGroup)
        XCTAssertEqual(model.selectedNode, ranked.id)
        XCTAssertEqual(model.smallerObjectsMenu(ranked.id)?.enabled, false)
        XCTAssertFalse(model.openMemberPage(ranked.id))
        model.setResultsMode(.rankedItems)
        XCTAssertEqual(model.smallerObjectsMenu(ranked.id)?.enabled, true)
    }

    @MainActor
    func testRankedAggregatePendingCloseNavigationAndReplacement() async throws {
        let model = ScanViewModel(scanRootToken: { _ in Self.aggregateToken() })
        let url = URL(fileURLWithPath: "/aggregate-fixture")
        model.beginScan(url: url, volume: nil)
        disposeScanAtExit(model)
        try await waitUntil { model.scanState == .complete && !model.listAggregates.isEmpty }
        let group = try XCTUnwrap(model.listAggregates.first)
        model.toggleMemberPage(group.id)
        model.toggleMemberPage(group.id)
        model.toggleMemberPage(group.id)
        model.setAggregatePage(6)
        try await waitUntil { model.aggregateExpansion.state == .ready }
        XCTAssertEqual(model.aggregateExpansion.page, 6)
        XCTAssertEqual(model.aggregateExpansion.members.count, 7)
        model.setAggregatePage(1)
        let folder = try XCTUnwrap(model.hierarchy.first { $0.name == "folder" })
        model.navigate(to: folder.id)
        XCTAssertNil(model.aggregateExpansion.context)
        XCTAssertFalse(model.openMemberPage(group.id)) // Old visible rows must not reopen the old scope.
        XCTAssertNil(model.aggregateExpansion.context)
        try await waitUntil { model.breadcrumbs.last?.id == folder.id }
        XCTAssertNil(model.memberPageGroup)
        model.goBack()
        try await waitUntil { model.focusedNode == NodeID(rawValue: 0) && !model.listAggregates.isEmpty }
        model.openMemberPage(try XCTUnwrap(model.listAggregates.first).id)
        let previousScan = model.chartScanIdentity
        model.rescan()
        XCTAssertNil(model.aggregateExpansion.context)
        try await waitUntil { model.chartScanIdentity != previousScan && model.scanState == .complete && !model.listAggregates.isEmpty }
        XCTAssertNil(model.memberPageGroup)
        XCTAssertTrue(model.memberPageItems.isEmpty)
        model.openMemberPage(try XCTUnwrap(model.listAggregates.first).id)
        model.returnToOverview()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(model.aggregateExpansion.context)
        XCTAssertTrue(model.listAggregates.isEmpty)
    }

    /// With the Treemap grouped by file type,
    /// no ID names both a Smaller Objects group and a file-type graph node, so
    /// a selected ranked Smaller Objects row outlines no type group block, and
    /// a selected type group block matches no Results row. Every file of the
    /// fixture lacks an extension, so the graph has one type group.
    @MainActor
    func testSmallerObjectsGroupsAndFileTypeGraphNodesNeverShareAnID() async throws {
        let model = ScanViewModel(scanRootToken: { _ in Self.aggregateToken() })
        model.updateTreemapWorkspace(true)
        model.beginScan(url: URL(fileURLWithPath: "/aggregate-fixture"), volume: nil)
        disposeScanAtExit(model)
        let types = model.treemapTypes
        try await waitUntil { model.scanState == .complete && !model.listAggregates.isEmpty && types.state.phase == .ready }
        let hierarchyGroups = model.visualizationItems.filter { $0.aggregateMemberCount > 0 }.map(\.id.rawValue)
        XCTAssertFalse(hierarchyGroups.isEmpty)
        types.setGrouping(true)
        try await waitUntil { types.graph != nil }
        let graph = try XCTUnwrap(types.graph)
        let ranked = try XCTUnwrap(model.listAggregates.first)
        XCTAssertNil(graph.groupTarget(ranked.id.rawValue), "the ranked Smaller Objects row's ID names a type group block")
        XCTAssertEqual(Set(graph.nodes.map(\.id)).intersection(model.listAggregates.map(\.id.rawValue) + hierarchyGroups), [],
            "a file-type graph node shares its ID with a Smaller Objects group")
    }

    nonisolated private static func aggregateToken() -> ScanRootToken {
        ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0),
                directory: TraversalDirectory { _, _ in
                    var entries = (0..<1_205).map { index in
                        TraversalEntry(record: DiscoveredEntry(displayName: "tiny-\(index)",
                            kind: .regularFile, reportedBytes: 1))
                    }
                    entries += (0..<2).map { index in
                        TraversalEntry(record: DiscoveredEntry(displayName: "medium-\(index)",
                            kind: .regularFile, reportedBytes: 1_000))
                    }
                    entries.append(TraversalEntry(record: DiscoveredEntry(displayName: "folder",
                        kind: .directory, reportedBytes: 0), directory: TraversalDirectory { _, _ in
                            TraversalEnumeration(entries: [TraversalEntry(record: DiscoveredEntry(
                                displayName: "large", kind: .regularFile, reportedBytes: 1_000_000))])
                        }))
                    return TraversalEnumeration(entries: entries)
                }, metric: .allocatedBytes, mediaClass: .localSolidState)
        }
    }

    // A cancellable adapter-boundary fixture. It feeds the real scanner; no scan
    // state or action eligibility is injected.
    nonisolated private static func lifecycleFixtureToken(gateURL: URL) -> ScanRootToken {
        ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "Lifecycle fixture", kind: .directory, reportedBytes: 0),
                directory: TraversalDirectory { _, _ in
                    // Cross the scanner's normal progress coalescing interval
                    // before publishing this small fixture's first batch.
                    try await Task.sleep(for: .milliseconds(250))
                    return TraversalEnumeration(entries: [
                        TraversalEntry(record: DiscoveredEntry(
                            displayName: "שלום ملف {name} %s.txt", kind: .regularFile, reportedBytes: 4096)),
                        TraversalEntry(record: DiscoveredEntry(
                            displayName: "Pending", kind: .directory, reportedBytes: 0),
                            directory: TraversalDirectory { _, _ in
                                let deadline = ContinuousClock.now.advanced(by: .seconds(60))
                                while FileManager.default.fileExists(atPath: gateURL.path) {
                                    try Task.checkCancellation()
                                    guard ContinuousClock.now < deadline else {
                                        throw CancellationError()
                                    }
                                    try await Task.sleep(for: .milliseconds(20))
                                }
                                try Task.checkCancellation()
                                return TraversalEnumeration(entries: [TraversalEntry(record: DiscoveredEntry(
                                    displayName: "recovered.txt", kind: .regularFile, reportedBytes: 8192))])
                            })
                    ])
                }, metric: .allocatedBytes, mediaClass: .localSolidState)
        }
    }

    @MainActor
    func testLifecycleLanguageFixtureCancelsAndRescansThroughScanner() async throws {
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-lifecycle-\(UUID().uuidString)")
        try Data().write(to: gate)
        defer { try? FileManager.default.removeItem(at: gate) }
        let model = ScanViewModel(scanRootToken: { _ in Self.lifecycleFixtureToken(gateURL: gate) })
        model.updateTreemapWorkspace(true)
        model.beginScan(url: gate.deletingLastPathComponent(), volume: nil)
        disposeScanAtExit(model) { try? FileManager.default.removeItem(at: gate) }
        try await waitUntil { model.progress.knownBytes == 4096 && !model.hierarchy.isEmpty }
        XCTAssertEqual(model.scanState, .scanning)
        XCTAssertTrue(model.canCancel)
        XCTAssertFalse(model.canRescan)
        model.cancel()
        try await waitUntil { model.scanState == .cancelled && model.focusedBytes == 4096 }
        XCTAssertFalse(model.canCancel)
        XCTAssertTrue(model.canRescan)
        XCTAssertTrue(FileManager.default.fileExists(atPath: gate.path), "Cancellation must not release the test gate")
        try FileManager.default.removeItem(at: gate)
        model.rescan()
        try await waitUntil { model.scanState == .complete && model.focusedBytes == 12288 }
        XCTAssertFalse(model.canCancel)
        XCTAssertTrue(model.canRescan)
        XCTAssertEqual(model.progress.issueCount, 0)
        model.returnToOverview()
        XCTAssertNil(model.scanState)
        XCTAssertFalse(model.canRescan)
    }

    @MainActor
    func testTreemapProgressiveCancellationDrainsQueuedPublication() async throws {
        let gate = ProgressiveTraversalGate()
        let model = ScanViewModel(scanRootToken: { _ in gate.token() })
        model.updateTreemapWorkspace(true)
        model.beginScan(url: URL(fileURLWithPath: "/diskit-synthetic-cancel"), volume: nil)
        disposeScanAtExit(model) { await gate.releaseAll() }
        let clock = ContinuousClock()
        func delivered(_ condition: () -> Bool) async throws {
            let deadline = clock.now.advanced(by: .seconds(8))
            while !condition() {
                guard clock.now < deadline else {
                    XCTFail("Cancelled publication did not settle")
                    throw NSError(domain: "CancelledPublicationTimeout", code: 1)
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        try await delivered { model.chartScanIdentity != nil && !model.visualizationItems.isEmpty }
        try await Task.sleep(for: .milliseconds(250))
        await gate.release(0)
        // Progress arrives before the 600 ms workspace timer. Cancel in that gap.
        try await delivered { model.progress.knownBytes > 0 }
        XCTAssertLessThan(model.focusedBytes, 320 * 4096)
        model.cancel()
        try await delivered {
            model.scanState == .cancelled && model.focusedBytes == model.progress.knownBytes
                && model.treemapTree.state.context?.revision == model.visualizationRevision
                && model.treemapTree.rows[NodeID(rawValue: 0)]?.record.aggregateBytes == model.focusedBytes
        }
        XCTAssertGreaterThan(model.focusedBytes, 0)
        XCTAssertLessThanOrEqual(model.focusedBytes, 320 * 4096)
        XCTAssertEqual(model.treemapTypes.state.phase, .unavailable)
        XCTAssertNil(model.treemapTypes.state.histogram)
        model.returnToOverview()
        await gate.releaseAll()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertNil(model.scanState)
        XCTAssertTrue(model.visualizationItems.isEmpty)
        XCTAssertNil(model.treemapTree.state.context)
        XCTAssertTrue(model.treemapTree.rows.isEmpty)
        XCTAssertNil(model.treemapTypes.state.scope)
        XCTAssertTrue(model.treemapTypes.regions.isEmpty)
    }

    // The traversal is never released, so only a forwarded cancel ends the scan.
    @MainActor
    func testCancelDuringHeldFirstStartCancelsTheNewScan() async throws {
        let root = HoldGate(), traversal = HoldGate(), inspection = HoldGate()
        let model = ScanViewModel(scanRootToken: { _ in
            HoldGate.token(root: root, traversal: traversal, inspection: inspection)
        })
        model.beginScan(url: URL(fileURLWithPath: "/diskit-held-first-start"), volume: nil)
        disposeScanAtExit(model) { root.release(); traversal.release() }
        try await waitUntil { root.entered == 1 }
        XCTAssertNil(model.chartScanIdentity)
        XCTAssertTrue(model.canCancel)
        model.cancel()
        XCTAssertEqual(model.scanState, .cancelling)
        root.release()
        try await waitUntil { model.scanState == .cancelled }
        XCTAssertNotNil(model.chartScanIdentity)
        XCTAssertTrue(model.canRescan)
    }

    @MainActor
    func testCancelDuringHeldReplacementStartCancelsOnlyTheNewScan() async throws {
        let root = HoldGate(open: true), traversal = HoldGate(open: true), inspection = HoldGate()
        let model = ScanViewModel(scanRootToken: { _ in
            HoldGate.token(root: root, traversal: traversal, inspection: inspection)
        })
        let url = URL(fileURLWithPath: "/diskit-held-replacement")
        model.beginScan(url: url, volume: nil)
        disposeScanAtExit(model) { root.release(); traversal.release() }
        try await waitUntil { model.scanState == .complete }
        let previous = try XCTUnwrap(model.chartScanIdentity)
        root.hold()
        traversal.hold()
        model.rescan()
        try await waitUntil { root.entered == 2 }
        XCTAssertEqual(model.chartScanIdentity, previous)
        model.cancel()
        XCTAssertEqual(model.scanState, .cancelling)
        root.release()
        try await waitUntil { model.scanState == .cancelled }
        XCTAssertNotEqual(model.chartScanIdentity, previous)
        // Cancel during a start that then fails settles as failed, not Cancelling.
        model.returnToOverview()
        root.hold()
        model.beginScan(url: url, volume: nil)
        try await waitUntil { root.entered == 3 }
        model.cancel()
        XCTAssertEqual(model.scanState, .cancelling)
        root.release(passing: false)
        try await waitUntil { model.scanHasEnded }
        guard case .failed = model.scanState else { return XCTFail("The held start should fail") }
        XCTAssertFalse(model.canCancel)
        model.returnToOverview()
        XCTAssertNil(model.scanState)
    }

    @MainActor
    func testTreemapGroupingPagesRetainedMembersAndRestoresHierarchy() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-grouping-\(UUID().uuidString)", isDirectory: true)
        let nested = fixture.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        for index in 0..<405 {
            try Data(repeating: 1, count: 4096).write(to: nested.appendingPathComponent("file-\(index).txt"))
        }
        try Data(repeating: 2, count: 8192).write(to: fixture.appendingPathComponent("outside.pdf"))
        let model = ScanViewModel()
        model.updateTreemapWorkspace(true)
        model.beginScan(url: fixture, volume: nil)
        disposeScanAtExit(model)
        let types = model.treemapTypes
        try await waitUntil { types.state.phase == .ready }
        let hierarchy = model.visualizationItems
        let folder = try XCTUnwrap(model.hierarchy.first { $0.name == "Nested" })
        model.clickTreemapNode(folder.id)
        types.emphasize("pdf")
        types.setGrouping(true)
        try await waitUntil { types.graph != nil }
        XCTAssertEqual(model.selectedNode, folder.id)
        XCTAssertEqual(types.state.emphasizedType, "pdf")
        XCTAssertEqual(model.visualizationItems, hierarchy)
        XCTAssertEqual(model.focusedNode, NodeID(rawValue: 0))
        types.selectGroup("txt")
        XCTAssertEqual(types.graph?.pages, 3)
        XCTAssertEqual(types.graph?.members.count, 200)
        XCTAssertEqual(types.selectedMembers(folder.id).count, 200)
        let first = try Set(XCTUnwrap(types.graph).members.map(\.id))
        let cache = TreemapLayoutCache()
        let viewport = CGRect(x: 0, y: 0, width: 800, height: 500)
        _ = cache.layout(items: types.items, in: viewport, minimumBlockSize: 6,
            revision: model.visualizationRevision, focusedNode: model.focusedNode)
        let misses = cache.missCount
        types.selectGroup("txt", page: 1)
        _ = cache.layout(items: types.items, in: viewport, minimumBlockSize: 6,
            revision: model.visualizationRevision, focusedNode: model.focusedNode)
        XCTAssertEqual(cache.missCount, misses + 1)
        XCTAssertTrue(try first.isDisjoint(with: XCTUnwrap(types.graph).members.map(\.id)))
        types.selectGroup("txt", page: 999)
        XCTAssertEqual(types.graph?.page, 2)
        XCTAssertEqual(types.graph?.members.count, 5)
        let member = try XCTUnwrap(types.graph?.members.last)
        XCTAssertEqual(types.member(member.id)?.relativeParentPath, "Nested")
        XCTAssertTrue(model.canGather(at: member.id))
        XCTAssertTrue(model.toggleGather(at: member.id))
        await model.gatherPreparationTask?.value
        XCTAssertEqual(model.gatheredFiles.last?.id, member.id)
        model.clickTreemapNode(member.id)
        model.clickTreemapNode(member.id)
        XCTAssertEqual(model.selectedNode, member.id)
        XCTAssertEqual(types.state.emphasizedType, "pdf")
        types.setGrouping(false)
        try await waitUntil { types.state.phase == .ready }
        XCTAssertNil(types.graph)
        XCTAssertEqual(model.selectedNode, member.id)
        XCTAssertEqual(model.visualizationItems, hierarchy)
        XCTAssertEqual(types.state.emphasizedType, "pdf")
        types.setGrouping(true)
        model.openView(at: folder.id)
        try await waitUntil { types.graph != nil && types.state.scope?.root == folder.id }
        XCTAssertEqual(types.state.histogram?.rows.map(\.type), ["txt"])
        XCTAssertEqual(types.state.selectedType, "")
        XCTAssertNil(types.state.emphasizedType)
        model.updateTreemapWorkspace(false)
        XCTAssertNotNil(types.graph)
        XCTAssertTrue(types.state.enabled)
        model.updateTreemapWorkspace(true)
        try await waitUntil { types.state.phase == .ready }
        XCTAssertTrue(types.state.enabled)
    }

    @MainActor
    func testTreemapTreePagingRevealSortingAndSharedNavigation() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-tree-\(UUID().uuidString)", isDirectory: true)
        let nested = fixture.appendingPathComponent("Nested/Deep", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        for index in 0..<205 {
            try Data(repeating: 1, count: 4_096).write(to: fixture.appendingPathComponent(String(format: "file-%03d", index)))
        }
        try Data(repeating: 2, count: 8_192).write(to: nested.appendingPathComponent("leaf"))
        let model = ScanViewModel()
        model.updateTreemapWorkspace(true)
        model.beginScan(url: fixture, volume: nil)
        disposeScanAtExit(model)
        try await waitUntil { model.scanState == .complete && model.treemapTree.children[NodeID(rawValue: 0)]?.count == 200 }
        let tree = model.treemapTree
        let root = NodeID(rawValue: 0)
        XCTAssertTrue(tree.more.contains(root))
        model.updateTreemapWorkspace(false)
        XCTAssertTrue(tree.rows.isEmpty)
        model.updateTreemapWorkspace(true)
        try await waitUntil { tree.children[root]?.count == 200 }
        XCTAssertTrue(tree.more.contains(root))
        XCTAssertEqual(tree.rows[root]?.fractionOfParent, 1)
        tree.load(root, next: true)
        try await waitUntil { tree.children[root]?.count == 206 }
        XCTAssertFalse(tree.more.contains(root))
        let directory = try XCTUnwrap(tree.rows.values.first { $0.displayName == "Nested" })
        let leaf = try XCTUnwrap(model.visualizationItems.first { $0.node.name == "leaf" })
        model.select(leaf.node, activate: false)
        try await waitUntil { tree.state.revealedPath?.node == leaf.id }
        XCTAssertTrue(tree.state.expanded.contains(directory.record.id))
        XCTAssertEqual(model.focusedNode, root)
        tree.expand(directory.record.id, false)
        XCTAssertEqual(model.selectedNode, leaf.id)
        XCTAssertFalse(tree.state.revealSelection)
        tree.sort(TreeSortDescriptor(.name, ascending: true))
        try await waitUntil { tree.children[root]?.count == 200 }
        XCTAssertEqual(tree.rows.count, 201, "Discard rows from the old sort's pages and reveal path")
        for ascending in [false, true, false, true] {
            tree.sort(TreeSortDescriptor(.name, ascending: ascending))
            try await waitUntil { tree.children[root]?.count == 200 }
            XCTAssertEqual(tree.rows.count, 201)
        }
        let names = (tree.children[root] ?? []).compactMap { tree.rows[$0]?.displayName }
        XCTAssertEqual(names, names.sorted())
        model.selectTreeNode(root)
        XCTAssertEqual(model.selectedNode, root)
        // Programmatic list synchronization and a repeat pointer click both
        // keep the selection (D2 decision).
        model.select(try XCTUnwrap(model.hierarchy.first { $0.id == root }), activate: false)
        XCTAssertEqual(model.selectedNode, root)
        model.selectTreeNode(root)
        XCTAssertEqual(model.selectedNode, root)
        model.openView(at: directory.record.id)
        try await waitUntil { tree.state.context?.root == directory.record.id }
        XCTAssertTrue(model.canGoBack)
        model.goBack()
        try await waitUntil { tree.state.context?.root == root }
        model.goForward()
        try await waitUntil { tree.state.context?.root == directory.record.id }
        model.returnToOverview()
        XCTAssertNil(tree.state.context)
        XCTAssertTrue(tree.rows.isEmpty)
    }

    /// A completed scan with the workspace tree and file types loaded. The
    /// root holds `Nested` (holding `leaf.dat`) and `top.txt`.
    @MainActor
    private func scanWorkspaceFailureFixture(_ name: String) async throws -> ScanViewModel {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-\(name)-\(UUID().uuidString)", isDirectory: true)
        let nested = fixture.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }
        try Data(repeating: 1, count: 4_096).write(to: fixture.appendingPathComponent("top.txt"))
        try Data(repeating: 2, count: 8_192).write(to: nested.appendingPathComponent("leaf.dat"))
        // Drain fixture creation events before starting live invalidation.
        try await Task.sleep(for: .seconds(1))
        let model = ScanViewModel()
        model.updateTreemapWorkspace(true)
        model.beginScan(url: fixture, volume: nil)
        disposeScanAtExit(model)
        try await waitUntil {
            model.scanState == .complete && model.treemapTree.children[NodeID(rawValue: 0)]?.count == 2
                && model.treemapTypes.state.phase == .ready
        }
        return model
    }

    /// Queries at a revision the scanner no longer holds fail as expired: a
    /// result the running scan has moved past, which the tree does not report.
    private func expired(_ revision: Revision) -> Revision { Revision(rawValue: revision.rawValue &+ 1_000) }

    // A failed reveal of the selection is reported, and Try
    // Again reveals it at the current revision. The failure is a scan the
    // service does not hold; a result the running scan has moved past is no
    // failure.
    @MainActor
    func testTreemapTreeRevealFailureShowsDiagnosticAndRetries() async throws {
        let model = try await scanWorkspaceFailureFixture("tree-reveal-failure")
        let tree = model.treemapTree
        let leaf = try XCTUnwrap(model.visualizationItems.first { $0.node.name == "leaf.dat" })
        let nested = try XCTUnwrap(leaf.node.parent)
        model.select(leaf.node, activate: false)
        try await waitUntil { tree.state.revealedPath?.node == leaf.id }
        let context = try XCTUnwrap(tree.state.context)
        tree.synchronize(scan: ScanID(rawValue: context.scan.rawValue &+ 1_000), root: context.root,
            revision: context.revision, selection: leaf.id)
        let line = ProductText.render(ProductMessage(.tree_reveal_failed,
            messages: ["detail": QueryError.unknownScan.productMessage]))
        try await waitUntil { tree.failures.contains(line) }
        XCTAssertNil(tree.state.revealedPath)
        model.retryTreemapTree()
        try await waitUntil { tree.state.revealedPath?.node == leaf.id && tree.children[nested] != nil }
        XCTAssertEqual(tree.children[nested], [leaf.id])
        XCTAssertEqual(tree.failures, [])
        XCTAssertEqual(tree.state.context?.revision, model.visualizationRevision)
    }

    // A failed file-type query shows its retained diagnostic, and
    // Try Again runs it again for the current scope.
    @MainActor
    func testTreemapFileTypeFailureShowsDiagnosticAndRetries() async throws {
        let model = try await scanWorkspaceFailureFixture("type-failure")
        let types = model.treemapTypes
        let scope = try XCTUnwrap(types.state.scope)
        // The histogram reports the current revision, which the expired scope rejects.
        types.synchronize(scan: scope.scan, root: scope.root, revision: expired(scope.revision), complete: true)
        try await waitUntil { types.state.phase == .failed }
        // The shared core words the detail from the translation table.
        XCTAssertEqual(types.failure, ProductText.render(ProductMessage(.file_type_failed_detail,
            messages: ["detail": QueryError.querySnapshotExpired.productMessage])))
        model.retryTreemapTypes()
        try await waitUntil { types.state.phase == .ready }
        XCTAssertNil(types.failure)
        XCTAssertEqual(types.state.scope?.revision, model.visualizationRevision)
        XCTAssertEqual(types.state.histogram?.summary?.rows.map(\.type).sorted(), ["dat", "txt"])
        types.setGrouping(true)
        try await waitUntil { types.graph != nil }
        XCTAssertEqual(types.state.index?.revision, model.visualizationRevision)
        XCTAssertEqual(types.state.index?.groups.map(\.count).reduce(0, +), 2)
        XCTAssertNil(types.failure)
    }

    /// Collapsing a tree folder releases its
    /// loaded page and rows, as GTK and Windows keep pages only for the
    /// expanded folders shown, and expanding it again shows the loading row
    /// until its first page comes back, not the old children.
    @MainActor
    func testCollapsedTreeFolderReleasesItsPageAndShowsLoadingAgain() async throws {
        let model = try await scanWorkspaceFailureFixture("tree-collapse")
        let tree = model.treemapTree
        let nested = try XCTUnwrap(tree.rows.values.first { $0.displayName == "Nested" }?.record.id)
        tree.expand(nested, true)
        try await waitUntil { tree.children[nested] != nil }
        let leaf = try XCTUnwrap(tree.children[nested]?.first)
        tree.expand(nested, false)
        XCTAssertNil(tree.children[nested], "the collapsed folder kept its page")
        XCTAssertNil(tree.rows[leaf], "the collapsed folder kept its rows")
        // The first page of the next expansion is held on its way.
        let gate = HoldGate()
        let query = tree.childrenQuery
        tree.childrenQuery = { request in
            try await gate.wait()
            return try await query(request)
        }
        addTeardownBlock { @MainActor in gate.release(); tree.childrenQuery = query }
        tree.expand(nested, true)
        XCTAssertTrue(tree.isLoading(nested), "the folder expanded again shows no loading row")
        XCTAssertEqual(tree.visibleChildren(of: nested), [], "the folder expanded again shows its old children")
        gate.release()
        try await waitUntil { tree.children[nested] == [leaf] }
        XCTAssertFalse(tree.isLoading(nested))
    }

    /// A running scan's next page may repeat a
    /// row an earlier page loaded (TreeQueries); the folder lists that row
    /// once, so the outline never gets one item at two places. The query seam
    /// makes the next page repeat the first page's last row.
    @MainActor
    func testTreeNextPageRepeatingALoadedRowListsItOnce() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-tree-repeat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }
        for index in 0..<205 {
            try Data(repeating: 1, count: 4_096).write(to: fixture.appendingPathComponent(String(format: "file-%03d", index)))
        }
        // Let creation events drain before the live FSEvents monitor starts.
        try await Task.sleep(for: .seconds(1))
        let model = ScanViewModel()
        model.updateTreemapWorkspace(true)
        model.beginScan(url: fixture, volume: nil)
        disposeScanAtExit(model)
        let tree = model.treemapTree
        let root = NodeID(rawValue: 0)
        try await waitUntil { model.scanState == .complete && tree.children[root]?.count == 200 && tree.more.contains(root) }
        let repeated = try XCTUnwrap(tree.children[root]?.last.flatMap { tree.rows[$0] })
        let query = tree.childrenQuery
        tree.childrenQuery = { request in
            let page = try await query(request)
            guard request.cursor != nil else { return page }
            return TreeChildrenPage(scan: page.scan, revision: page.revision, root: page.root, parent: page.parent,
                sort: page.sort, totalCount: page.totalCount, items: [repeated] + page.items, nextCursor: page.nextCursor)
        }
        addTeardownBlock { @MainActor in tree.childrenQuery = query }
        tree.load(root, next: true)
        try await waitUntil { !tree.more.contains(root) && tree.requests[root] == nil }
        let children = try XCTUnwrap(tree.children[root])
        XCTAssertEqual(Set(children).count, children.count, "the row the next page repeated is listed twice")
        XCTAssertEqual(children.count, 205)
        XCTAssertEqual(tree.visibleChildren(of: root).filter { $0 == repeated.record.id }.count, 1)
    }

    /// A folder outside its parent's loaded pages shows only
    /// through the selection's revealed path. Once the selection moves off
    /// that path, the folder's page, the pages inside it, their rows and
    /// their requests go, as GTK and Windows keep pages only for the expanded
    /// folders shown; a new path through the folder keeps its page without
    /// asking for it again, and a later path showing it loads it again. The
    /// collapsed root's row query stays. The root's 200 larger files fill its
    /// first page, so its folders come after it. The query seam counts
    /// First's pages and holds Inner's.
    @MainActor
    func testTreeFolderShownOnlyByARevealReleasesItsPageOnceTheSelectionMoves() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-tree-reveal-move-\(UUID().uuidString)", isDirectory: true)
        for folder in ["First/Inner", "Second"] {
            try FileManager.default.createDirectory(at: fixture.appendingPathComponent(folder, isDirectory: true),
                withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }
        for index in 0..<200 {
            try Data(repeating: 1, count: 32_768).write(to: fixture.appendingPathComponent(String(format: "file-%03d", index)))
        }
        for file in ["First/a.dat", "First/Inner/b.dat", "Second/c.dat"] {
            try Data(repeating: 2, count: 4_096).write(to: fixture.appendingPathComponent(file))
        }
        // Let creation events drain before the live FSEvents monitor starts.
        try await Task.sleep(for: .seconds(1))
        let model = ScanViewModel()
        model.updateTreemapWorkspace(true)
        model.beginScan(url: fixture, volume: nil)
        disposeScanAtExit(model)
        let tree = model.treemapTree
        let root = NodeID(rawValue: 0)
        try await waitUntil { model.scanState == .complete && tree.children[root]?.count == 200 && tree.more.contains(root) }
        // Each folder's entries by name, from the scan service rather than the tree.
        let scan = try XCTUnwrap(tree.state.context?.scan)
        func entries(_ parent: NodeID) async throws -> [String: NodeID] {
            let page = try await model.service.treeChildren(TreeChildrenQuery(scan: scan, root: root,
                parent: parent, pageSize: 1_000))
            return Dictionary(uniqueKeysWithValues: page.items.map { ($0.displayName, $0.record.id) })
        }
        let top = try await entries(root)
        let first = try XCTUnwrap(top["First"]), second = try XCTUnwrap(top["Second"])
        let inFirst = try await entries(first)
        let a = try XCTUnwrap(inFirst["a.dat"]), inner = try XCTUnwrap(inFirst["Inner"])
        let inInner = try await entries(inner), inSecond = try await entries(second)
        let b = try XCTUnwrap(inInner["b.dat"]), c = try XCTUnwrap(inSecond["c.dat"])
        XCTAssertEqual(Set(tree.children[root] ?? []).intersection([first, second]), [],
            "a folder is on the root's first page")
        let firstQueries = OSAllocatedUnfairLock(initialState: 0)
        let innerGate = HoldGate(open: true)
        let query = tree.childrenQuery
        tree.childrenQuery = { request in
            if request.parent == first { firstQueries.withLock { $0 += 1 } }
            if request.parent == inner { try await innerGate.wait() }
            return try await query(request)
        }
        addTeardownBlock { @MainActor in innerGate.release(); tree.childrenQuery = query }

        // a.dat's path shows First, outside the root's loaded page.
        model.selectedNode = a
        try await waitUntil { tree.state.revealedPath?.node == a && tree.children[first] != nil && tree.requests.isEmpty }
        XCTAssertTrue(tree.visibleChildren(of: root).contains(first))
        // b.dat's path still passes through First: its page stays, not asked for again.
        let asked = firstQueries.withLock { $0 }
        model.selectedNode = b
        try await waitUntil { tree.state.revealedPath?.node == b && tree.children[inner] != nil && tree.requests.isEmpty }
        XCTAssertEqual(firstQueries.withLock { $0 }, asked, "a folder the new path shows was asked for again")
        // c.dat's path leaves First: its page, the page inside it and their rows go.
        model.selectedNode = c
        try await waitUntil { tree.state.revealedPath?.node == c && tree.children[second] != nil }
        XCTAssertNil(tree.children[first], "the folder no longer shown kept its page")
        XCTAssertNil(tree.children[inner], "a folder inside the folder no longer shown kept its page")
        XCTAssertEqual([first, a, inner, b].filter { tree.rows[$0] != nil }, [], "rows of the folder no longer shown stayed")
        XCTAssertEqual(tree.children[second], [c])
        XCTAssertEqual(tree.visibleChildren(of: root).last, second)
        XCTAssertFalse(tree.visibleChildren(of: root).contains(first))
        // A path showing First again, still expanded, loads its page again,
        // and Inner's inside it, held on its way; Second's page goes.
        innerGate.hold()
        model.selectedNode = first
        try await waitUntil { tree.state.revealedPath?.node == first }
        XCTAssertNil(tree.children[second], "the folder no longer shown kept its page")
        XCTAssertTrue(tree.isLoading(first) || tree.children[first] != nil,
            "the expanded folder shown again shows neither its children nor a loading row")
        try await waitUntil { tree.children[first] != nil }
        XCTAssertEqual(Set(tree.visibleChildren(of: first)), [a, inner])
        let held = try XCTUnwrap(tree.requests[inner], "the expanded folder inside asked for no page")
        // With no selection, no path shows a folder: only the root's page stays,
        // and Inner's page on its way is cancelled.
        model.selectedNode = nil
        XCTAssertEqual(Set(tree.children.keys), [root], "a folder no longer shown kept its page")
        XCTAssertEqual(tree.rows.count, 201, "rows of a folder no longer shown stayed")
        XCTAssertTrue(held.isCancelled, "the request of a folder no longer shown was left running")
        XCTAssertNil(tree.requests[inner])
        innerGate.release()
        await held.value
        XCTAssertNil(tree.children[inner], "the page of a folder no longer shown came back")
        // With the root collapsed, a reload asks for the root's row alone; no
        // path showing a folder leaves that query on its way.
        tree.expand(root, false)
        model.retryTreemapTree()
        XCTAssertNotNil(tree.requests[root], "the collapsed root's row query was cancelled")
        try await waitUntil { tree.rows[root] != nil && tree.requests.isEmpty }
    }

    /// A synchronization that leaves the type
    /// state with no request, as a scope whose scan is not complete does,
    /// cancels the query on its way, whose reply the state would refuse.
    /// Nothing runs between the two synchronizations, so the query is still
    /// on its way at the second.
    @MainActor
    func testTypeScopeWithNoRequestCancelsTheQueryOnItsWay() async throws {
        let model = try await scanWorkspaceFailureFixture("type-scope-cancel")
        let types = model.treemapTypes
        let scope = try XCTUnwrap(types.state.scope)
        // Another revision of the complete scan asks again.
        types.synchronize(scan: scope.scan, root: scope.root, revision: expired(scope.revision), complete: true)
        XCTAssertEqual(types.state.phase, .computing)
        let query = try XCTUnwrap(types.task)
        // The same revision while the scan is not complete takes no request.
        types.synchronize(scan: scope.scan, root: scope.root, revision: expired(scope.revision), complete: false)
        XCTAssertEqual(types.state.phase, .unavailable)
        XCTAssertTrue(query.isCancelled, "the query on its way was left running")
    }

    /// D12: a File Types row click selects its type and a repeat keeps it; a
    /// double-click opens the type's group page only while the charts group by
    /// file type. D7: a type group's menu entry opens its page, or closes it
    /// from the open page.
    @MainActor
    func testFileTypeRowsOpenGroupPagesAndTypeGroupMenusOpenOrClose() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-type-pages-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let bytes = Data(repeating: 7, count: 4096)
        for index in 0..<205 {
            try bytes.write(to: fixture.appendingPathComponent("file-\(index).txt"))
        }
        try bytes.write(to: fixture.appendingPathComponent("other.pdf"))
        // Let creation events drain before the live FSEvents monitor starts.
        try await Task.sleep(for: .seconds(1))
        let model = ScanViewModel()
        model.beginScan(url: fixture, volume: nil)
        disposeScanAtExit(model)
        let types = model.treemapTypes
        try await waitUntil { model.scanState == .complete && types.state.phase == .ready }
        model.setResultsMode(.fileType)
        try await waitUntil { model.fileTypeState == .ready }
        XCTAssertEqual(Set(model.fileTypeRows.map(\.type)), ["pdf", "txt"])

        // Grouped by folder, the charts have no group page: a double-click only selects.
        model.openFileTypePage("txt")
        XCTAssertEqual(model.selectedFileType, "txt")
        XCTAssertNil(types.graph)
        types.setGrouping(true)
        try await waitUntil { types.graph != nil }
        // A click selects and a repeat keeps it; neither opens a page.
        model.selectFileType("pdf")
        model.selectFileType("pdf")
        XCTAssertEqual(model.selectedFileType, "pdf")
        XCTAssertEqual(types.graph?.selectedType, "")

        // A type group's menu entry opens its page; a file has no such menu.
        let group = try XCTUnwrap(types.items.first { $0.node.name == "txt" && $0.node.depth == 1 })
        let file = try XCTUnwrap(types.items.first { types.member($0.id) != nil })
        XCTAssertNil(model.typeGroupMenu(file.id))
        let open = try XCTUnwrap(model.typeGroupMenu(group.id))
        XCTAssertFalse(open.closes)
        XCTAssertTrue(open.enabled)
        model.openOrCloseTypeGroup(group.id)
        XCTAssertEqual(types.graph?.selectedType, "txt")
        // On the open page, the group of its remaining files closes it.
        let remainder = try XCTUnwrap(types.items.first { $0.node.depth == 1 && types.member($0.id) == nil })
        let close = try XCTUnwrap(model.typeGroupMenu(remainder.id))
        XCTAssertTrue(close.closes)
        XCTAssertTrue(close.enabled)
        model.openOrCloseTypeGroup(remainder.id)
        XCTAssertEqual(types.graph?.selectedType, "")

        // Grouped by file type, a File Types double-click opens the group page.
        model.openFileTypePage("txt")
        XCTAssertEqual(model.selectedFileType, "txt")
        XCTAssertEqual(types.graph?.selectedType, "txt")
    }

    /// The open Gather prompt's button for `choice`, while the alert runs modally.
    @MainActor
    private static func gatherPromptButton(_ choice: String) -> NSButton? {
        func buttons(_ view: NSView) -> [NSButton] { [view as? NSButton].compactMap { $0 } + view.subviews.flatMap(buttons) }
        guard let prompt = NSApp.modalWindow, prompt.accessibilityIdentifier() == "gather.prompt",
              let content = prompt.contentView else { return nil }
        return buttons(content).first { $0.accessibilityIdentifier() == "gather.prompt.\(choice)" }
    }

    // Volume resource values and icons can block on a hung network mount.
    // Their query runs off the main actor: the overview waits only briefly,
    // shows Home, and adds the volumes when the query answers.
    @MainActor
    func testSlowVolumeQueryNeverHoldsTheMainActor() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let home = URL(fileURLWithPath: "/disposable-home")
        let share = VolumeChoice(
            id: "/Volumes/Slow share", url: URL(fileURLWithPath: "/Volumes/Slow share"),
            name: "Slow share", format: "SMB", capacity: 10, available: 5,
            isLocal: false, isReadOnly: false
        )
        let clock = ContinuousClock()
        let started = clock.now
        let model = ScanViewModel(homeDirectory: { home }, volumeQuery: { _ in
            // Bounded apart from the test, so a query joined on the main
            // actor fails the elapsed-time assertion instead of hanging.
            _ = release.wait(timeout: .now() + 3)
            return VolumeListing(choices: [share])
        })
        XCTAssertLessThan(started.duration(to: clock.now), .seconds(1))
        XCTAssertEqual(model.volumes.map(\.url), [home])
        release.signal()
        try await waitUntil { model.volumes.count == 2 }
        XCTAssertEqual(model.volumes.map(\.name).last, "Slow share")
        XCTAssertTrue(model.volumes.first?.isHome == true)
    }

    func testGatheredOperationCancellationMarksCurrentAndRemainingInputs() async throws {
        let started = OperationRecorder()
        let inputs = (1...3).map { rawID in
            GatheredFileOperationInput(
                id: NodeID(rawValue: UInt32(rawID)),
                revalidate: {
                    await started.append("validate-\(rawID)")
                },
                perform: {
                    await started.append("perform-\(rawID)")
                    try await Task.sleep(for: .seconds(5))
                }
            )
        }
        let operation = Task {
            await GatheredFileOperationCoordinator.run(inputs)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while await started.snapshot().isEmpty {
            guard clock.now < deadline else {
                XCTFail("Coordinator did not begin in time")
                operation.cancel()
                _ = await operation.value
                return
            }
            await Task.yield()
        }

        operation.cancel()
        let outcomes = await operation.value
        XCTAssertEqual(outcomes.map(\.id), inputs.map(\.id))
        XCTAssertEqual(outcomes.map(\.disposition), [
            .cancelled, .cancelled, .cancelled,
        ])
    }

    /// A Gather run cancelled while its item's preparation waits on
    /// inspection shows neither the collision prompt nor the Permanent Delete
    /// prompt: the item ends Cancelled and nothing changes. The
    /// run's inspection, past the coordinator's cancellation check, cancels
    /// the run through the Cancel button's entry, then passes.
    @MainActor
    func testGatherRunCancelledBeforeItsPromptShowsNoPrompt() async throws {
        for action in [GatheredFileAction.move, .permanentDelete] {
            let label = action.rawValue
            let fixture = FileManager.default.temporaryDirectory
                .appendingPathComponent("diskit-gather-cancel-prompt-\(UUID().uuidString)", isDirectory: true)
            let source = fixture.appendingPathComponent("source", isDirectory: true)
            let destination = fixture.appendingPathComponent("destination", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: fixture) }
            // The scanned file.txt is `item`; a Move meets `occupant` and would ask.
            let item = source.appendingPathComponent("file.txt")
            let occupant = destination.appendingPathComponent("file.txt")
            try Data("item".utf8).write(to: item)
            try Data("occupant".utf8).write(to: occupant)
            // A prompt that shows anyway is recorded and cancelled inside its
            // modal loop, so the run still ends.
            let shown = OSAllocatedUnfairLock<String?>(initialState: nil)
            let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let cancel = DiskitAppTests.gatherPromptButton("cancel") else { return }
                    shown.withLock { $0 = "prompt" }
                    cancel.performClick(nil)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            defer { timer.invalidate() }

            let trigger = InspectionTrigger()
            let model = ScanViewModel(scanRootToken: { _ in trigger.token() })
            model.beginScan(url: source, volume: nil)
            disposeScanAtExit(model)
            try await waitUntil { model.scanState == .complete && model.listItems.contains { $0.name == "file.txt" } }
            let file = try XCTUnwrap(model.listItems.first { $0.name == "file.txt" })
            XCTAssertTrue(model.toggleGather(file), label)
            await model.gatherPreparationTask?.value
            XCTAssertTrue(model.canRunGatheredOperation, label)

            trigger.arm { [weak model] in model?.cancelGatheredOperation() }
            model.runGatheredOperation(action, destination: action == .move ? destination : nil)
            try await waitUntil { model.gatheredOperationState == .finished }

            XCTAssertFalse(trigger.armed, "\(label): the run never inspected file.txt")
            XCTAssertNil(shown.withLock { $0 }, "\(label): a run cancelled before its prompt showed it")
            XCTAssertEqual(model.gatheredOperationDisposition(for: file.id), .cancelled, label)
            XCTAssertEqual(try Data(contentsOf: item), Data("item".utf8), label)
            XCTAssertEqual(try Data(contentsOf: occupant), Data("occupant".utf8), label)
        }
    }

    private struct WaitTimedOut: LocalizedError {
        let errorDescription: String?
    }

    // Throws at its deadline, so the test ends at the unmet condition. No
    // caller tolerates a timeout; one that does must catch this explicitly.
    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(8),
        line: UInt = #line,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            if clock.now >= deadline {
                throw WaitTimedOut(errorDescription:
                    "Timed out after \(timeout) waiting for model state (waitUntil at line \(line))")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // Register right after starting a scan. Runs when the test ends, by return
    // or by throw: releases the test's traversal gates, cancels an active scan,
    // waits (bounded) for its terminal state, then returns to Overview. Until
    // returnToOverview takes effect, the event task keeps the model, its tree
    // and its memory-pressure source alive for the rest of the hosted run.
    @MainActor
    private func disposeScanAtExit(
        _ model: ScanViewModel,
        releasing release: @escaping @Sendable () async -> Void = {}
    ) {
        addTeardownBlock { @MainActor [weak model] in
            await release()
            guard let model, model.scanState != nil else { return }
            try await self.waitUntil {
                // Refused once cancelling or ended; retried until the scan has its ID.
                model.cancel()
                return model.scanHasEnded
            }
            model.returnToOverview()
            XCTAssertNil(model.scanState, "returnToOverview was refused; the scan model is not disposed")
        }
    }
}
