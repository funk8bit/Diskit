import XCTest
@testable import DiskitScanner
import DiskitProductCore

final class TreeItemDetailsTests: XCTestCase {
    func testRetainedPathsMetricsAndScope() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 93), root: .init(displayName: "root", kind: .directory, reportedBytes: 0))
        let directory = try await store.insert(.init(displayName: "<مرحبا & 文書>", kind: .directory, reportedBytes: 0), under: store.rootID)
        let exact: UInt64 = 9_007_199_254_740_993
        let file = try await store.insert(.init(displayName: "literal {name}.txt", kind: .regularFile, reportedBytes: exact), under: directory)
        let path = try await store.treeAncestors(root: store.rootID, node: file)
        var state = TreeWorkspaceState()
        state.synchronize(scan: store.scanID, root: directory, revision: path.revision, selection: nil)
        let details = try XCTUnwrap(TreeItemDetails(path: path, context: XCTUnwrap(state.context)))
        XCTAssertEqual(details.displayPath(root: "/", separator: "/"), "/<مرحبا & 文書>/literal {name}.txt")
        XCTAssertEqual(details.displayPath(root: "/scan", separator: "/"), "/scan/<مرحبا & 文書>/literal {name}.txt")
        XCTAssertEqual(details.displayPath(root: "C:\\scan", separator: "\\"), "C:\\scan\\<مرحبا & 文書>\\literal {name}.txt")
        XCTAssertEqual(details.row.record.reportedBytes, exact)
        XCTAssertEqual(details.row.record.aggregateBytes, exact)
        state.synchronize(scan: store.scanID, root: store.rootID, revision: path.revision, selection: nil)
        let rootPath = try await store.treeAncestors(root: store.rootID, node: store.rootID)
        XCTAssertEqual(try XCTUnwrap(TreeItemDetails(path: rootPath, context: XCTUnwrap(state.context))).displayPath(root: "/scan/", separator: "/"), "/scan/")
        state.synchronize(scan: store.scanID, root: NodeID(rawValue: 999), revision: path.revision, selection: nil)
        XCTAssertNil(TreeItemDetails(path: path, context: try XCTUnwrap(state.context)))
        state.synchronize(scan: store.scanID, root: directory, revision: Revision(rawValue: path.revision.rawValue + 1), selection: nil)
        XCTAssertNil(TreeItemDetails(path: path, context: try XCTUnwrap(state.context)))
        state.synchronize(scan: ScanID(rawValue: 94), root: directory, revision: path.revision, selection: nil)
        XCTAssertNil(TreeItemDetails(path: path, context: try XCTUnwrap(state.context)))
    }
}
