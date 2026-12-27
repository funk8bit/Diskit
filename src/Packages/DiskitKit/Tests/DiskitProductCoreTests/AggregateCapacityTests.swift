import XCTest
@testable import DiskitScanner
@testable import DiskitProductCore

@MainActor
final class AggregateCapacityTests: XCTestCase {
    private func fixture() async throws -> TreeStore {
        let store = TreeStore(scanID: ScanID(rawValue: 42), root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        _ = try await store.insert(DiscoveredEntry(displayName: "large", kind: .regularFile, reportedBytes: 1_000_000), under: store.rootID)
        for i in 0..<1_205 {
            _ = try await store.insert(DiscoveredEntry(displayName: "tiny-\(i)", kind: .regularFile, reportedBytes: 1), under: store.rootID)
        }
        for i in 0..<2 {
            _ = try await store.insert(DiscoveredEntry(displayName: "medium-\(i)", kind: .regularFile, reportedBytes: 1_000), under: store.rootID)
        }
        return store
    }

    private func catalog(_ store: TreeStore, focus: NodeID = NodeID(rawValue: 0)) async throws -> AggregateCatalog {
        AggregateCatalog(page: try await store.presentationPage(focusedNode: focus, visibleDepth: 3,
            hierarchySmallObjectFractionThreshold: 0.0001, listPageSize: 1_000), hierarchyFraction: 0.0001)
    }

    private func result(_ request: AggregatePageRequest, store: TreeStore) async throws -> SmallObjectMemberPage {
        let context = request.context
        return try await store.smallObjectMemberPage(focusedNode: context.focus, parent: context.group.parent,
            aggregateID: context.group.aggregateID, pageSize: AggregateExpansion.pageSize, pageIndex: request.page,
            fractionThreshold: context.group.fraction, expectedRevision: context.revision)
    }

    func testOriginCutoffsAndAllPagesPreserveRealIdentities() async throws {
        let store = try await fixture()
        let catalog = try await catalog(store)
        let realIDs = Set(await store.snapshot().records.map(\.id.rawValue))
        XCTAssertEqual(Set(catalog.descriptors.map(\.displayID)).count, 2)
        XCTAssertTrue(catalog.descriptors.allSatisfy { !realIDs.contains($0.displayID) })
        for group in catalog.descriptors {
            XCTAssertEqual(group.totalCount, group.origin == .hierarchy ? 1_205 : 1_207)
            var expansion = AggregateExpansion()
            expansion.update(catalog, enabled: true)
            XCTAssertTrue(expansion.open(displayID: group.displayID))
            var members: [ListItem] = []
            for page in 0..<expansion.pages {
                expansion.open(displayID: group.displayID, page: page)
                let request = try XCTUnwrap(expansion.takeRequest())
                XCTAssertNil(expansion.takeRequest())
                let response = try await result(request, store: store)
                XCTAssertTrue(expansion.complete(request, result: response))
                XCTAssertEqual(expansion.state, .ready)
                XCTAssertLessThanOrEqual(expansion.members.count, 200)
                members += expansion.members
            }
            XCTAssertEqual(members.count, group.totalCount)
            XCTAssertEqual(Set(members.map(\.record.id)).count, members.count)
            XCTAssertEqual(members.reduce(UInt64(0)) { $0 + $1.record.aggregateBytes }, group.origin == .hierarchy ? 1_205 : 3_205)
            expansion.open(displayID: group.displayID, page: Int.max)
            XCTAssertEqual(expansion.page, expansion.pages - 1)
            // The page shown keeps its members and asks for none.
            XCTAssertEqual(expansion.state, .ready)
            XCTAssertNil(expansion.takeRequest())
            expansion.open(displayID: group.displayID, page: -100)
            XCTAssertEqual(expansion.page, 0)
        }
    }

    /// Smaller Objects display IDs and the
    /// file-type graph's synthetic IDs both lie above the snapshot's nodes and
    /// never meet, so one selection key names an item of one graph only.
    /// No fixture file has an extension: the graph has one type group, with an
    /// Other files remainder.
    func testAggregateDisplayIDsNeverNameAFileTypeGraphNode() async throws {
        let store = try await fixture()
        let catalog = try await catalog(store)
        let index = try FileTypeIndex.build(snapshot: await store.snapshot(), root: store.rootID)
        let graph = FileTypeGraphPage.make(index: index)
        let groups = Set(catalog.descriptors.map(\.displayID))
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(graph.nodes.filter { $0.synthetic && $0.depth == 1 }.count, 1)
        XCTAssertEqual(groups.intersection(graph.nodes.map(\.id)), [],
            "a Smaller Objects group's display ID names a file-type graph node")
    }

    func testLateResultsAndRevisionChangesCannotRestoreClosedExpansion() async throws {
        let store = try await fixture()
        let original = try await catalog(store)
        let group = try XCTUnwrap(original.descriptors.first)
        var expansion = AggregateExpansion()
        expansion.update(original, enabled: true)
        expansion.open(displayID: group.displayID)
        let old = try XCTUnwrap(expansion.takeRequest())
        let oldResult = try await result(old, store: store)
        expansion.close()
        expansion.open(displayID: group.displayID)
        let reopened = try XCTUnwrap(expansion.takeRequest())
        XCTAssertFalse(expansion.complete(old, result: oldResult))
        XCTAssertTrue(expansion.complete(reopened, result: nil))
        XCTAssertEqual(expansion.state, .failed)
        expansion.open(displayID: group.displayID)
        let beforeRevision = try XCTUnwrap(expansion.takeRequest())
        _ = try await store.insert(DiscoveredEntry(displayName: "new", kind: .regularFile, reportedBytes: 1), under: store.rootID)
        expansion.update(try await catalog(store), enabled: true)
        XCTAssertFalse(expansion.complete(beforeRevision, result: oldResult))
        do {
            _ = try await result(beforeRevision, store: store)
            XCTFail("Expected expired revision")
        } catch { XCTAssertEqual(error as? QueryError, .querySnapshotExpired) }
        XCTAssertNotNil(expansion.takeRequest())
        expansion.update(original, enabled: false)
        XCTAssertEqual(expansion.state, .closed)
        XCTAssertFalse(expansion.open(displayID: group.displayID))
    }

    func testMemberQueryRejectsParentOutsideFocusAndInvalidCutoff() async throws {
        let store = try await fixture()
        let groups = try await catalog(store)
        let group = try XCTUnwrap(groups.descriptors.first)
        do {
            _ = try await store.smallObjectMemberPage(focusedNode: NodeID(rawValue: 1), parent: store.rootID,
                aggregateID: group.aggregateID, pageSize: 200, pageIndex: 0)
            XCTFail("Expected invalid scope")
        } catch { XCTAssertEqual(error as? QueryError, .invalidQuery) }
        for fraction in [Double.nan, .infinity, 0, -1, 1.1] {
            do {
                _ = try await store.smallObjectMemberPage(focusedNode: store.rootID, parent: store.rootID,
                    aggregateID: group.aggregateID, pageSize: 200, pageIndex: 0, fractionThreshold: fraction)
                XCTFail("Expected invalid fraction")
            } catch { XCTAssertEqual(error as? QueryError, .invalidQuery) }
        }
    }

    func testCapacityProgressAndTypedFinalReconciliation() throws {
        let initial = VolumeStatistics(identity: [1], capacityBytes: 1_000, usedBytes: 800)
        func make(_ state: CoreScanState, complete: Bool = true, reconciliation: UnaccountedSpaceRecord? = nil) throws -> CapacityPresentation {
            try XCTUnwrap(CapacityPresentation.make(initial: initial, reconciliation: reconciliation,
                discoveredBytes: 600, state: state, metric: .allocatedBytes, wholeVolumeFocus: true, rootComplete: complete))
        }
        for state in [CoreScanState.active, .cancelling(.requested), .cancelled(.requested)] {
            let value = try make(state)
            XCTAssertEqual(value.accountedBytes, 600)
            XCTAssertEqual(value.unfinishedBytes, 200)
            XCTAssertEqual(value.unaccountedBytes, 0)
            XCTAssertEqual(value.freeBytes, 200)
            XCTAssertFalse(value.isFinal)
        }
        let record = UnaccountedSpaceRecord(bytes: 250, volumeUsedBytes: 850, volumeCapacityBytes: 1_000)
        let value = try make(.completed, reconciliation: record)
        XCTAssertTrue(value.isFinal)
        XCTAssertEqual(value.accountedBytes, 600)
        XCTAssertEqual(value.unaccountedBytes, 250)
        XCTAssertEqual(value.unfinishedBytes, 0)
        XCTAssertEqual(value.freeBytes, 150)
        XCTAssertTrue(try make(.stale, reconciliation: record).stale)
        XCTAssertFalse(try make(.completed, complete: false, reconciliation: record).isFinal)
        XCTAssertFalse(try make(.completed).isFinal)
    }

    func testCapacityClampingAndScopeEligibility() throws {
        for capacity: UInt64 in [0, 1, UInt64.max] {
            let initial = VolumeStatistics(identity: [1], capacityBytes: capacity, usedBytes: UInt64.max)
            let value = try XCTUnwrap(CapacityPresentation.make(initial: initial, reconciliation: nil,
                discoveredBytes: UInt64.max, state: .stale, metric: .allocatedBytes, wholeVolumeFocus: true, rootComplete: true))
            XCTAssertEqual(value.accountedBytes, capacity)
            XCTAssertEqual(value.unfinishedBytes, 0)
            XCTAssertEqual(value.freeBytes, 0)
            XCTAssertEqual(value.allocationExceedsUsed, capacity < UInt64.max)
            XCTAssertTrue(value.isFinal)
            XCTAssertNil(CapacityPresentation.make(initial: initial, reconciliation: nil, discoveredBytes: 0,
                state: .completed, metric: .allocatedBytes, wholeVolumeFocus: false, rootComplete: true))
            XCTAssertNil(CapacityPresentation.make(initial: initial, reconciliation: nil, discoveredBytes: 0,
                state: .completed, metric: .providerReportedBytes, wholeVolumeFocus: true, rootComplete: true))
        }
        XCTAssertNil(CapacityPresentation.make(initial: nil, reconciliation: nil, discoveredBytes: 0,
            state: .completed, metric: .allocatedBytes, wholeVolumeFocus: true, rootComplete: true))
    }
}
