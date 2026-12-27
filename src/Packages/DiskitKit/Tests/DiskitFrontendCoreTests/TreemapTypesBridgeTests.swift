import Foundation
import XCTest
@testable import DiskitScanner
import DiskitProductCore
@testable import DiskitFrontendCore

final class TreemapTypesBridgeTests: XCTestCase {
    func testExactSummaryTransportAndZeroDenominator() async throws {
        for bytes: UInt64 in [0, 9_007_199_254_740_993] {
            let store = TreeStore(scanID: ScanID(rawValue: 9_007_199_254_740_993),
                root: .init(displayName: "root", kind: .directory, reportedBytes: 3))
            _ = try await store.insert(.init(displayName: "<مرحبا>.odd", kind: .regularFile,
                reportedBytes: bytes), under: store.rootID)
            for record in await store.snapshot().records { try await store.complete(record.id) }
            _ = await store.finishSuccess(unaccountedSpace: nil)
            let snapshot = await store.snapshot()
            let page = try await store.presentationPage(focusedNode: store.rootID, visibleDepth: 12, listPageSize: 200)
            let projection = VisualizationProjector.make(from: page.hierarchy)
            let nodes = projection.items.compactMap { $0.record?.id }
            let histogram = try FileTypeAggregator.aggregate(snapshot: snapshot, root: store.rootID, representedNodes: nodes)
            let scope = FileTypeScope(scan: store.scanID, root: store.rootID, revision: snapshot.revision,
                representedNodes: nodes, requiresIndex: false)
            var state = FileTypeState(); state.setWorkspaceEnabled(true); state.synchronize(scope, scanState: .completed)
            state.complete(try XCTUnwrap(state.takeRequest()), histogram: histogram, index: nil)
            state.emphasize(type: "odd", generation: state.generation)
            let catalog = AggregateCatalog(page: page, hierarchyFraction: SmallObjectAggregator.defaultFractionThreshold)
            let value = try XCTUnwrap(BridgeTreemapTypes(state, graph: state.graph, projection: projection, catalog: catalog))
            let data = try JSONEncoder().encode(value)
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(decoded["scan"] as? String, "9007199254740993")
            XCTAssertEqual(decoded["fileBytes"] as? String, String(bytes))
            XCTAssertEqual(decoded["hierarchyBytes"] as? String, String(bytes + 3))
            XCTAssertEqual(value.rows.first?.bytes, String(bytes))
            XCTAssertEqual(value.rows.first?.count, "1")
            if bytes == 0 { XCTAssertNil(value.rows.first?.fraction) }
            else { XCTAssertEqual(value.rows.first?.fraction, 1) }
            XCTAssertEqual(value.regions?.first?.match, "partial") // root allocation is not a file match
            state.setWorkspaceEnabled(false)
            XCTAssertNil(BridgeTreemapTypes(state, graph: state.graph, projection: projection, catalog: catalog))
        }
    }
}
