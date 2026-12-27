import XCTest
@testable import DiskitScanner
import DiskitProductCore

final class ActionEligibilityTests: XCTestCase {
    func testRetainedTreeActionsUseFullAncestryAndGuardScope() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 81), root: .init(
            displayName: "root", kind: .directory, reportedBytes: 0))
        let directory = try await store.insert(.init(displayName: "outer", kind: .directory, reportedBytes: 0), under: store.rootID)
        let nested = try await store.insert(.init(displayName: "inner", kind: .directory, reportedBytes: 0), under: directory)
        let leaf = try await store.insert(.init(displayName: "tiny.txt", kind: .regularFile, reportedBytes: 0), under: nested)
        let page = try await store.treeChildren(.init(scan: store.scanID, root: nested, parent: nested))
        let row = try XCTUnwrap(page.items.first)
        let path = try await store.treeAncestors(root: store.rootID, node: leaf)
        var workspace = TreeWorkspaceState()
        workspace.synchronize(scan: store.scanID, root: nested, revision: page.revision, selection: leaf)
        let context = try XCTUnwrap(workspace.context)
        var collection = GatheredCollection()
        var value = try XCTUnwrap(TreeItemActions(path: path, context: context, collection: collection, gathering: false))
        XCTAssertEqual(value.actions.flags, 3)
        XCTAssertFalse(value.openView) // file's parent is already displayed
        XCTAssertTrue(collection.toggle(.init(id: leaf, name: row.displayName, relativeParentPath: "outer/inner",
            bytes: 0, kind: .regularFile, ancestry: path.items.map { $0.record.id })))
        value = try XCTUnwrap(TreeItemActions(path: path, context: context, collection: collection, gathering: false))
        XCTAssertEqual(value.actions.flags, 7) // direct removal
        XCTAssertTrue(collection.toggle(.init(id: directory, name: "outer", relativeParentPath: "",
            bytes: 0, kind: .directory, ancestry: [store.rootID, directory])))
        value = try XCTUnwrap(TreeItemActions(path: path, context: context, collection: collection, gathering: false))
        XCTAssertEqual(value.actions.flags, 9) // ancestor lies outside displayed subtree
        XCTAssertFalse(value.actions.gather)
        collection.clear()
        value = try XCTUnwrap(TreeItemActions(path: path, context: context, collection: collection, gathering: true))
        XCTAssertEqual(value.actions.flags, 1)
        workspace.synchronize(scan: store.scanID, root: store.rootID, revision: page.revision, selection: leaf)
        XCTAssertTrue(try XCTUnwrap(TreeItemActions(path: path, context: XCTUnwrap(workspace.context),
            collection: collection, gathering: false)).openView)
        workspace.synchronize(scan: store.scanID, root: NodeID(rawValue: 999), revision: page.revision, selection: leaf)
        XCTAssertNil(TreeItemActions(path: path, context: try XCTUnwrap(workspace.context), collection: collection, gathering: false))
        workspace.synchronize(scan: store.scanID, root: nested, revision: Revision(rawValue: page.revision.rawValue + 1), selection: leaf)
        XCTAssertNil(TreeItemActions(path: path, context: try XCTUnwrap(workspace.context), collection: collection, gathering: false))
        workspace.synchronize(scan: ScanID(rawValue: 82), root: nested, revision: page.revision, selection: leaf)
        XCTAssertNil(TreeItemActions(path: path, context: try XCTUnwrap(workspace.context), collection: collection, gathering: false))
    }
    func testConcreteKindsAndOperationLock() {
        for kind in [NodeKind.regularFile, .directory, .packageDirectory, .symbolicLink, .other] {
            for running in [false, true] {
                let actions = ItemActionEligibility(node: NodeID(rawValue: 42), kind: kind,
                                                    synthetic: false, gathering: running)
                XCTAssertTrue(actions.inspect)
                XCTAssertEqual(actions.gather, !running && (kind.isContainer || kind == .regularFile))
            }
        }
    }
    func testSyntheticUnknownAndRootTargets() {
        for kind in [NodeKind.regularFile, .directory, .packageDirectory, .symbolicLink, .other] {
            let synthetic = ItemActionEligibility(node: NodeID(rawValue: UInt32.max), kind: kind,
                                                  synthetic: true, gathering: false)
            XCTAssertFalse(synthetic.inspect); XCTAssertFalse(synthetic.gather)
            let root = ItemActionEligibility(node: NodeID(rawValue: 0), kind: kind,
                                             synthetic: false, gathering: false)
            XCTAssertTrue(root.inspect); XCTAssertFalse(root.gather)
        }
        let unknown = ItemActionEligibility(node: NodeID(rawValue: 1), kind: nil,
                                            synthetic: false, gathering: false)
        XCTAssertFalse(unknown.inspect); XCTAssertFalse(unknown.gather)
    }
    func testScanControlsAcrossLifecycle() {
        for phase in [ProductScanPhase.idle, .scanning, .cancelling, .completed, .stale, .cancelled, .failed] {
            for root in [false, true] {
                let actions = ScanActionEligibility(phase: phase, hasRoot: root)
                XCTAssertFalse(ScanActionEligibility(phase: phase, hasRoot: root, gathering: true).rescan)
                XCTAssertEqual(actions.cancel, phase == .scanning)
                XCTAssertEqual(actions.rescan, root && phase != .scanning && phase != .cancelling)
            }
        }
    }
    func testStaleAllowsGatheredRunButPartialDoesNot() {
        XCTAssertTrue(ScanActionEligibility.gatheredRun(state: .completed))
        XCTAssertTrue(ScanActionEligibility.gatheredRun(state: .stale))
        XCTAssertFalse(ScanActionEligibility.gatheredRun(state: .active))
        XCTAssertFalse(ScanActionEligibility.gatheredRun(state: nil))
    }
}
