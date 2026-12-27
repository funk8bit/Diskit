import Foundation
@testable import DiskitFrontendCore
import DiskitProductCore
@testable import DiskitScanner
import XCTest

final class TreeWorkspaceBridgeTests: XCTestCase {
    func testExactJSONTransportPreservesBytesOwnershipAndUnavailableMetrics() async throws {
        let exact = UInt64(9_007_199_254_740_993)
        let store = TreeStore(scanID: ScanID(rawValue: exact), root: .init(
            displayName: "<root & مرحبا>", kind: .directory, reportedBytes: 0))
        let file = try await store.insert(.init(displayName: "huge.bin", kind: .regularFile,
            reportedBytes: exact), under: store.rootID)
        _ = try await store.insert(.init(displayName: "unknown", kind: .regularFile,
            reportedBytes: nil, flags: [.metadataUnavailable]), under: store.rootID)
        let page = try await store.treeChildren(.init(scan: store.scanID, root: store.rootID, parent: store.rootID))
        let rows = page.items.map(BridgeTreeRow.init)
        let data = try JSONEncoder().encode(rows)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(decoded[0]["aggregateBytes"] as? String, String(exact))
        XCTAssertEqual(decoded[0]["reportedBytes"] as? String, String(exact))
        XCTAssertEqual(decoded[0]["parentWeight"] as? String, String(exact))
        XCTAssertEqual(rows[0].id, file.rawValue)
        XCTAssertEqual(rows[0].storageOwner, page.items[0].record.storageOwner?.rawValue)
        XCTAssertEqual(rows[0].flags, page.items[0].record.flags.rawValue)
        XCTAssertNil(decoded[1]["reportedBytes"])
        XCTAssertEqual(decoded[1]["aggregateBytes"] as? String, "0")
        XCTAssertEqual(BridgeTreeRow(page.parent).name, "<root & مرحبا>")
        var state = TreeWorkspaceState()
        state.synchronize(scan: store.scanID, root: store.rootID, revision: Revision(rawValue: exact), selection: store.rootID)
        let workspace = try XCTUnwrap(BridgeTreeWorkspace(state))
        XCTAssertEqual(workspace.scan, String(exact)); XCTAssertEqual(workspace.revision, String(exact))
        XCTAssertEqual(workspace.selected, 0)
        let actionReply = BridgeTreeItemActions(request: String(UInt64.max), workspace: workspace,
            node: file.rawValue, flags: 7, openView: false, item: rows[0])
        let actionData = try JSONEncoder().encode(actionReply)
        let actionJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: actionData) as? [String: Any])
        XCTAssertEqual(actionJSON["request"] as? String, String(UInt64.max))
        XCTAssertEqual((actionJSON["item"] as? [String: Any])?["aggregateBytes"] as? String, String(exact))
        XCTAssertEqual(actionJSON["flags"] as? UInt32, 7)
        let detailReply = BridgeTreeItemDetails(request: String(UInt64.max), workspace: workspace,
            node: file.rawValue, path: "/<root & مرحبا>/huge.bin", item: rows[0])
        let detailJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(detailReply)) as? [String: Any])
        XCTAssertEqual(detailJSON["path"] as? String, "/<root & مرحبا>/huge.bin")
        XCTAssertEqual((detailJSON["item"] as? [String: Any])?["reportedBytes"] as? String, String(exact))
        XCTAssertEqual((detailJSON["workspace"] as? [String: Any])?["generation"] as? String, workspace.generation)
        let empty = TreeStore(scanID: ScanID(rawValue: 1), root: .init(displayName: "empty", kind: .directory, reportedBytes: 0))
        let emptyPage = try await empty.treeChildren(.init(scan: empty.scanID, root: empty.rootID, parent: empty.rootID))
        XCTAssertNil(BridgeTreeRow(emptyPage.parent).fractionOfParent)
        XCTAssertEqual(BridgeTreeRow(emptyPage.parent).parentWeight, "0")
    }
}
