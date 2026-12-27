import XCTest
@testable import DiskitScanner
@testable import DiskitProductCore

@MainActor
final class TreemapTypeEmphasisTests: XCTestCase {
    private func fixture() async throws -> (TreeStore, NodeID) {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: .init(displayName: "root", kind: .directory, reportedBytes: 7))
        _ = try await store.insert(.init(displayName: "big.JPEG", kind: .regularFile, reportedBytes: 900), under: store.rootID)
        let folder = try await store.insert(.init(displayName: "mixed", kind: .directory, reportedBytes: 3), under: store.rootID)
        for (name, bytes) in [("tiny.jpg", UInt64(10)), ("README", 5), ("<مرحبا>.odd", 0)] {
            _ = try await store.insert(.init(displayName: name, kind: .regularFile, reportedBytes: bytes), under: folder)
        }
        _ = try await store.insert(.init(displayName: "small.txt", kind: .regularFile, reportedBytes: 2), under: store.rootID)
        for record in await store.snapshot().records { try await store.complete(record.id) }
        _ = await store.finishSuccess(unaccountedSpace: nil)
        return (store, folder)
    }
    private func values(_ store: TreeStore, root: NodeID? = nil, threshold: Double = 0.1, depth: Int = 12) async throws
        -> (VisualizationProjectionPage, FileTypeHistogram, FileTypeIndex, FileTypeScope) {
        let root = root ?? store.rootID
        let page = try await store.presentationPage(focusedNode: root, visibleDepth: depth,
            hierarchySmallObjectFractionThreshold: threshold, listPageSize: 200)
        let projection = VisualizationProjector.make(from: page.hierarchy)
        let nodes = projection.items.compactMap { $0.record?.id }
        let snapshot = await store.snapshot()
        let histogram = try FileTypeAggregator.aggregate(snapshot: snapshot, root: root, representedNodes: nodes)
        return (projection, histogram, try FileTypeIndex.build(snapshot: snapshot, root: root),
            FileTypeScope(scan: snapshot.scan, root: root, revision: snapshot.revision, representedNodes: nodes, requiresIndex: true))
    }
    func testSummaryCountsOwnedBytesUnknownTypesAndMixedRemainder() async throws {
        let (store, _) = try await fixture()
        let (projection, histogram, _, _) = try await values(store)
        XCTAssertEqual(histogram.totalAllocatedBytes, 917)
        XCTAssertEqual(histogram.summary?.hierarchyBytes, 927)
        XCTAssertEqual(histogram.summary?.incomplete, false)
        XCTAssertEqual(histogram.summary?.rows.reduce(0) { $0 + $1.count }, 5)
        XCTAssertEqual(histogram.summary?.rows.first { $0.type == "jpg" }?.count, 2)
        XCTAssertEqual(histogram.summary?.rows.first { $0.type == "no type" }?.bytes, 5)
        XCTAssertEqual(histogram.summary?.rows.first { $0.type == "odd" }?.count, 1)
        let aggregate = try XCTUnwrap(projection.items.first { $0.record == nil })
        let regions = TreemapTypeRegion.hierarchy(projection, histogram: histogram, type: "jpg")
        let mixed = try XCTUnwrap(regions.first { $0.id == aggregate.id })
        XCTAssertEqual(mixed.match, .partial); XCTAssertEqual(mixed.matchingBytes, 10)
        XCTAssertEqual(mixed.fileBytes, 17); XCTAssertEqual(mixed.fileCount, 4)
        XCTAssertEqual(mixed.matchingFiles, 1)
        XCTAssertEqual(regions.first { $0.id.rawValue == 1 }?.match, .match)
        let extensionless = TreemapTypeRegion.hierarchy(projection, histogram: histogram, type: "no type")
        XCTAssertEqual(extensionless.first { $0.id == aggregate.id }?.matchingBytes, 5)
        XCTAssertEqual(extensionless.first { $0.id.rawValue == 1 }?.match, TreemapTypeRegion.Match.none)
        let cleared = TreemapTypeRegion.hierarchy(projection, histogram: histogram, type: nil)
        XCTAssertTrue(cleared.allSatisfy { $0.match == .inactive })
    }
    func testEmphasisIsIndependentOfGroupingPagesAndWorkspaceSelection() async throws {
        let (store, _) = try await fixture()
        let (projection, histogram, index, scope) = try await values(store)
        var state = FileTypeState(); state.setWorkspaceEnabled(true)
        state.synchronize(scope, scanState: .completed)
        state.complete(try XCTUnwrap(state.takeRequest()), histogram: histogram, index: index)
        var tree = TreeWorkspaceState()
        tree.synchronize(scan: scope.scan, root: scope.root, revision: scope.revision, selection: store.rootID)
        let version = tree.version, expanded = tree.expanded
        let items = projection.items.map { item in
            VisualizationItem(node: PresentedNode(id: item.id, parent: item.parent, name: item.displayName ?? "aggregate",
                kind: item.record?.kind ?? .other, bytes: item.weight, depth: item.depth), branch: item.branchIndex,
                ancestry: item.ancestry, aggregateMemberCount: item.aggregateMemberCount)
        }
        let layout = HierarchyLayout(items: items, treemap: true, width: 800, height: 600)
        let bounds = layout.regions.map(\.bounds)
        let geometry = try XCTUnwrap(layout.treemapWorkspace)
        let selection = geometry.selection(store.rootID)
        for type in ["jpg", "jpg", "no type", nil] as [String?] {
            XCTAssertTrue(state.emphasize(type: type, generation: state.generation))
            XCTAssertNil(state.graph); XCTAssertFalse(state.enabled)
            XCTAssertEqual(tree.selection, store.rootID); XCTAssertEqual(tree.expanded, expanded)
            XCTAssertEqual(tree.version, version)
            XCTAssertEqual(layout.regions.map(\.bounds), bounds)
            XCTAssertEqual(geometry.selection(store.rootID), selection)
        }
        XCTAssertFalse(state.emphasize(type: "JPEG", generation: state.generation))
        state.setEnabled(true); state.select(type: "jpg", page: 9)
        XCTAssertTrue(state.emphasize(type: "no type", generation: state.generation))
        XCTAssertEqual(state.selectedType, "jpg"); XCTAssertEqual(state.page, 0)
        let graph = try XCTUnwrap(state.graph)
        XCTAssertTrue(TreemapTypeRegion.grouped(graph, histogram: histogram, type: state.emphasizedType).allSatisfy { $0.match == .none })
        state.setWorkspaceEnabled(false)
        XCTAssertFalse(state.emphasize(type: "jpg", generation: state.generation))
        XCTAssertEqual(state.graph?.selectedType, "jpg")
    }
    func testScopeRoundTripScanRevisionAndDisabledRepliesCannotWin() async throws {
        let (store, folder) = try await fixture()
        let (_, histogram, index, scope) = try await values(store)
        let (_, nestedHistogram, nestedIndex, nested) = try await values(store, root: folder)
        var state = FileTypeState(); state.setWorkspaceEnabled(true); state.synchronize(scope, scanState: .completed)
        let old = try XCTUnwrap(state.takeRequest())
        state.synchronize(nested, scanState: .completed)
        let away = try XCTUnwrap(state.takeRequest())
        state.synchronize(scope, scanState: .completed)
        let fresh = try XCTUnwrap(state.takeRequest())
        XCTAssertFalse(state.complete(old, histogram: histogram, index: index))
        XCTAssertFalse(state.complete(away, histogram: nestedHistogram, index: nestedIndex))
        XCTAssertTrue(state.complete(fresh, histogram: histogram, index: index))
        XCTAssertFalse(state.emphasize(type: "jpg", generation: old.generation))
        XCTAssertTrue(state.emphasize(type: "jpg", generation: state.generation))
        _ = await store.markStale()
        let (_, staleHistogram, staleIndex, staleScope) = try await values(store)
        state.synchronize(staleScope, scanState: .stale)
        XCTAssertNil(state.histogram); XCTAssertEqual(state.emphasizedType, "jpg")
        let stale = try XCTUnwrap(state.takeRequest())
        state.setWorkspaceEnabled(false); state.setWorkspaceEnabled(true)
        XCTAssertFalse(state.complete(stale, histogram: staleHistogram, index: staleIndex))
        XCTAssertTrue(state.complete(try XCTUnwrap(state.takeRequest()), histogram: staleHistogram, index: staleIndex))
        XCTAssertEqual(state.emphasizedType, "jpg")
        state.synchronize(nested, scanState: .completed); XCTAssertNil(state.emphasizedType)
        state.reset(); XCTAssertNil(state.scope); XCTAssertNil(state.emphasizedType)
        XCTAssertFalse(state.complete(fresh, histogram: histogram, index: index))
    }
    func testDepthLimitedAndMissingMappingsDiscloseInsteadOfGuessing() async throws {
        let (store, folder) = try await fixture()
        let (projection, histogram, _, _) = try await values(store, threshold: 0, depth: 1)
        let region = try XCTUnwrap(TreemapTypeRegion.hierarchy(projection, histogram: histogram, type: "jpg").first { $0.id == folder })
        XCTAssertEqual(region.match, .partial); XCTAssertEqual(region.fileCount, 3)
        let legacy = FileTypeHistogram(scan: histogram.scan, revision: histogram.revision, root: histogram.root,
            totalAllocatedBytes: histogram.totalAllocatedBytes, rows: histogram.rows, regionMappings: histogram.regionMappings)
        XCTAssertTrue(TreemapTypeRegion.hierarchy(projection, histogram: legacy, type: "jpg").allSatisfy { $0.match == .unknown })
        let (_, nested, _, _) = try await values(store, root: folder)
        XCTAssertTrue(TreemapTypeRegion.hierarchy(projection, histogram: nested, type: "jpg").isEmpty)
    }
    func testIncompleteEmptyAndIncompatibleSummary() async throws {
        let empty = TreeStore(scanID: ScanID(rawValue: 3), root: .init(displayName: "empty", kind: .directory, reportedBytes: 4))
        let discovering = try FileTypeAggregator.aggregate(snapshot: await empty.snapshot(), root: empty.rootID, representedNodes: [])
        XCTAssertEqual(discovering.summary?.incomplete, true)
        try await empty.complete(empty.rootID)
        _ = await empty.finishSuccess(unaccountedSpace: nil)
        let (_, histogram, index, scope) = try await values(empty)
        XCTAssertEqual(histogram.summary?.hierarchyBytes, 4)
        XCTAssertEqual(histogram.totalAllocatedBytes, 0)
        XCTAssertTrue(histogram.summary?.rows.isEmpty == true)
        var state = FileTypeState(); state.setWorkspaceEnabled(true); state.synchronize(scope, scanState: .completed)
        state.complete(try XCTUnwrap(state.takeRequest()), histogram: histogram, index: index)
        XCTAssertEqual(state.phase, .empty)
        XCTAssertFalse(state.emphasize(type: "no type", generation: state.generation))
        XCTAssertTrue(state.emphasize(type: nil, generation: state.generation))
        let (store, _) = try await fixture()
        let (_, full, fullIndex, fullScope) = try await values(store)
        state.synchronize(fullScope, scanState: .completed)
        let wrongMapping = FileTypeHistogram(scan: full.scan, revision: full.revision, root: full.root,
            totalAllocatedBytes: full.totalAllocatedBytes, rows: full.rows, regionMappings: full.regionMappings,
            summary: full.summary, regionSummaries: [])
        state.complete(try XCTUnwrap(state.takeRequest()), histogram: wrongMapping, index: fullIndex)
        XCTAssertEqual(state.phase, .failed); XCTAssertNil(state.histogram)
    }

    func testGroupedPagesAndOtherTypesKeepPartialCoverage() async throws {
        // A completed fixture with enough groups and members for both remainders.
        let wide = TreeStore(scanID: ScanID(rawValue: 2), root: .init(displayName: "wide", kind: .directory, reportedBytes: 0))
        for i in 0..<205 { _ = try await wide.insert(.init(displayName: "\(i).txt", kind: .regularFile, reportedBytes: 2), under: wide.rootID) }
        for i in 0..<130 { _ = try await wide.insert(.init(displayName: "f.type\(i)", kind: .regularFile, reportedBytes: 1), under: wide.rootID) }
        for record in await wide.snapshot().records { try await wide.complete(record.id) }
        _ = await wide.finishSuccess(unaccountedSpace: nil)
        let (_, histogram, index, _) = try await values(wide)
        let overview = FileTypeGraphPage.make(index: index)
        let omitted = try XCTUnwrap(index.groups.last?.type)
        let other = try XCTUnwrap(overview.nodes.last)
        let regions = TreemapTypeRegion.grouped(overview, histogram: histogram, type: omitted)
        XCTAssertEqual(regions.first { $0.id.rawValue == other.id }?.match, .partial)
        XCTAssertEqual(regions.first { $0.id.rawValue == other.id }?.matchingFiles, 1)
        let page = FileTypeGraphPage.make(index: index, selectedType: "txt", page: 1)
        let pageRegions = TreemapTypeRegion.grouped(page, histogram: histogram, type: "txt")
        XCTAssertTrue(pageRegions.allSatisfy { $0.match == .match })
        XCTAssertEqual(pageRegions.last?.fileCount, 200); XCTAssertEqual(pageRegions.last?.matchingBytes, 400)
    }
}
