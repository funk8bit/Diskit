import XCTest
@testable import DiskitScanner
import DiskitProductCore

@MainActor
final class ProductSessionTests: XCTestCase {
    /// Sorting, with literal expectations from the fixture.
    /// Scanner projection supplies actual rows/weights; the session only owns
    /// the command state, so agreement with itself cannot establish row order.
    func testSortingPilotRetainsSelectionScopeAndPreferences() async throws {
        var session = ProductSession()
        let first = try await fixture(scan: 1)
        XCTAssertEqual(session.rankedSort, .largestFirst)
        XCTAssertEqual(session.resultsMode, .rankedItems)
        XCTAssertEqual(session.apply(.resetScan(ScanID(rawValue: 1))), .scanReset)
        let initial = try await presentation(first, session: session)
        XCTAssertEqual(initial.listItems.map(\.displayName), ["sample.bin", "report.txt", "notes.txt"])
        XCTAssertEqual(initial.listItems.map(\.record.aggregateBytes), [8192, 4096, 2048])
        XCTAssertNil(session.navigation.selection)
        let report = try XCTUnwrap(initial.listItems.first { $0.displayName == "report.txt" }?.record.id)
        session.apply(.select(report))
        let context = session.navigation.context
        XCTAssertEqual(session.navigation.selection, report)
        XCTAssertEqual(session.apply(.setRankedSort(.smallestFirst)), .refreshRankedItems)
        let ascending = try await presentation(first, session: session)
        XCTAssertEqual(ascending.listItems.map(\.displayName), ["notes.txt", "report.txt", "sample.bin"])
        XCTAssertEqual(ascending.listItems.map(\.record.aggregateBytes), [2048, 4096, 8192])
        XCTAssertEqual(session.navigation.selection, report)
        XCTAssertEqual(session.navigation.context, context)
        XCTAssertEqual(ascending.hierarchy.items.map(\.record.id), initial.hierarchy.items.map(\.record.id))
        XCTAssertEqual(ascending.hierarchy.items.map(\.record.aggregateBytes), initial.hierarchy.items.map(\.record.aggregateBytes))
        XCTAssertEqual(session.apply(.setRankedSort(.smallestFirst)), .none)
        XCTAssertEqual(session.navigation.context, context)

        session.apply(.resetScan(nil))
        session.apply(.resetScan(ScanID(rawValue: 2)))
        let second = try await fixture(scan: 2)
        let replaced = try await presentation(second, session: session)
        XCTAssertEqual(replaced.listItems.map(\.displayName), ["notes.txt", "report.txt", "sample.bin"])
        XCTAssertEqual(session.rankedSort, .smallestFirst)
        XCTAssertEqual(session.resultsMode, .rankedItems)
        XCTAssertNil(session.navigation.selection)
        XCTAssertEqual(session.navigation.focus, NodeID(rawValue: 0))
        XCTAssertNotEqual(session.navigation.context, context)
    }

    func testScanResetsKeepEveryPreferencePairAndClearScanBoundState() {
        for sort in [RankedSortDirection.largestFirst, .smallestFirst] {
            for mode in ResultsMode.allCases {
                var session = ProductSession()
                session.apply(.setRankedSort(sort))
                session.apply(.setResultsMode(mode))
                session.apply(.resetScan(ScanID(rawValue: 42)))
                XCTAssertTrue(session.navigation.navigate(to: NodeID(rawValue: 7)))
                session.apply(.select(NodeID(rawValue: 8)))
                let oldContext = session.navigation.context
                // Overview, replacement launch, and accepted scan handle.
                for scan in [nil, nil, ScanID(rawValue: 43)] as [ScanID?] {
                    session.apply(.resetScan(scan))
                    XCTAssertEqual(session.rankedSort, sort)
                    XCTAssertEqual(session.resultsMode, mode)
                    XCTAssertEqual(session.navigation.scan, scan)
                    XCTAssertNil(session.navigation.selection)
                    XCTAssertEqual(session.navigation.history, [NodeID(rawValue: 0)])
                    XCTAssertFalse(session.navigation.canGoBack)
                    XCTAssertNotEqual(session.navigation.context, oldContext)
                }
                // No preference persistence in a newly constructed session.
                let fresh = ProductSession()
                XCTAssertEqual(fresh.rankedSort, .largestFirst)
                XCTAssertEqual(fresh.resultsMode, .rankedItems)
            }
        }
    }

    func testModeAndSortRoundTripsPreserveNavigationAndSelection() {
        var session = ProductSession()
        session.apply(.resetScan(ScanID(rawValue: 1)))
        XCTAssertTrue(session.navigation.navigate(to: NodeID(rawValue: 7)))
        session.apply(.select(NodeID(rawValue: 8)))
        let context = session.navigation.context
        for mode in [ResultsMode.fileType, .rankedItems] {
            XCTAssertEqual(session.apply(.setResultsMode(mode)), .resultsModeChanged)
            XCTAssertEqual(session.apply(.setResultsMode(mode)), .none)
            for sort in [RankedSortDirection.smallestFirst, .largestFirst] {
                XCTAssertEqual(session.apply(.setRankedSort(sort)), .refreshRankedItems)
                XCTAssertEqual(session.navigation.context, context)
                XCTAssertEqual(session.navigation.selection, NodeID(rawValue: 8))
                XCTAssertEqual(session.navigation.history, [NodeID(rawValue: 0), NodeID(rawValue: 7)])
            }
        }
    }

    /// A selection the session already holds changes nothing, as when a host
    /// mirrors a click's or a navigation's selection back into the session; a
    /// new one advances the navigation generation once.
    func testOnlyANewSelectionAdvancesTheNavigationGeneration() {
        var session = ProductSession()
        session.apply(.resetScan(ScanID(rawValue: 1)))
        var generation = session.navigation.context.generation
        func expect(_ advance: UInt64, _ step: String, line: UInt = #line) {
            XCTAssertEqual(session.navigation.context.generation, generation &+ advance, step, line: line)
            generation = session.navigation.context.generation
        }
        session.apply(.select(nil))
        expect(0, "the empty selection again")
        for node in [NodeID(rawValue: 8), NodeID(rawValue: 0)] {
            XCTAssertEqual(session.apply(.click(node)), .selectionChanged)
            expect(1, "a click on another node")
            session.apply(.select(session.navigation.selection))
            XCTAssertEqual(session.apply(.click(node)), .selectionChanged)
            expect(0, "the held selection again")
            XCTAssertEqual(session.navigation.selection, node)
        }
        XCTAssertEqual(session.apply(.navigate(NodeID(rawValue: 7), retainingSelection: NodeID(rawValue: 9))),
                       .navigationChanged)
        expect(1, "a navigation")
        session.apply(.select(session.navigation.selection))
        expect(0, "the navigation's selection again")
        XCTAssertEqual(session.navigation.selection, NodeID(rawValue: 9))
        session.apply(.select(nil))
        expect(1, "a cleared selection")
    }

    private func fixture(scan: UInt64) async throws -> TreeStore {
        let store = TreeStore(scanID: ScanID(rawValue: scan),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        for (name, bytes) in [("notes.txt", UInt64(2048)), ("report.txt", 4096), ("sample.bin", 8192)] {
            let id = try await store.insert(.init(displayName: name, kind: .regularFile, reportedBytes: bytes), under: store.rootID)
            try await store.complete(id)
        }
        try await store.complete(store.rootID)
        _ = await store.finishSuccess(unaccountedSpace: nil)
        return store
    }

    private func presentation(_ store: TreeStore, session: ProductSession) async throws -> ScanPresentationPage {
        try await store.presentationPage(focusedNode: session.navigation.focus, visibleDepth: 3,
            listPageSize: 100, listAscending: session.rankedSort.ascending)
    }
}
