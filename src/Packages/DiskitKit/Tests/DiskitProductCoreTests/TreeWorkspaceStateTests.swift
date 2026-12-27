import DiskitProductCore
@testable import DiskitScanner
import XCTest

final class TreeWorkspaceStateTests: XCTestCase {
    private let root = NodeID(rawValue: 0)

    func testAutomaticRevealRespectsNewerCollapseAcrossRefreshAndSuspension() async throws {
        let (store, users, home, tiny) = try await fixture()
        var state = try await workspace(store)
        var scope = try XCTUnwrap(state.context)
        state.select(tiny)
        XCTAssertTrue(state.revealSelection)
        let request = try XCTUnwrap(state.requestReveal(context: scope, automatically: true))
        let path = try await store.treeAncestors(root: root, node: tiny)
        XCTAssertTrue(state.setExpanded(users, false, context: scope))
        XCTAssertFalse(state.complete(request, path: path))
        XCTAssertFalse(state.revealSelection)
        // This also models a native automatic query issued before its collapse
        // snapshot arrives: rejection is a common decision, not a UI heuristic.
        XCTAssertNil(state.requestReveal(context: scope, automatically: true))
        XCTAssertTrue(state.setSort(.init(.name), context: scope))
        scope = try XCTUnwrap(state.context)
        XCTAssertNil(state.requestReveal(context: scope, automatically: true))
        state.cancelRequests()
        scope = try XCTUnwrap(state.context)
        XCTAssertNil(state.requestReveal(context: scope, automatically: true))
        state.synchronize(scan: store.scanID, root: root, revision: Revision(rawValue: scope.revision.rawValue + 1), selection: tiny)
        scope = try XCTUnwrap(state.context)
        XCTAssertNil(state.requestReveal(context: scope, automatically: true))
        state.select(tiny) // repeat selection does not override disclosure
        XCTAssertFalse(state.revealSelection)
        state.select(home)
        XCTAssertNotNil(state.requestReveal(context: scope, automatically: true))
        XCTAssertTrue(state.setExpanded(users, false, context: scope))
        XCTAssertNotNil(state.requestReveal(context: scope)) // explicit reveal remains available
        state.reset()
        XCTAssertFalse(state.revealSelection)
    }

    private func fixture() async throws -> (TreeStore, NodeID, NodeID, NodeID) {
        let store = TreeStore(scanID: ScanID(rawValue: 41), root: .init(displayName: "Fixture", kind: .directory, reportedBytes: 0))
        let users = try await store.insert(.init(displayName: "Users", kind: .directory, reportedBytes: 0), under: root)
        let home = try await store.insert(.init(displayName: "user", kind: .directory, reportedBytes: 0), under: users)
        let tiny = try await store.insert(.init(displayName: "<مرحبا & tiny>", kind: .regularFile, reportedBytes: 1), under: home)
        _ = try await store.insert(.init(displayName: "duplicate", kind: .regularFile, reportedBytes: 10), under: root)
        _ = try await store.insert(.init(displayName: "duplicate", kind: .regularFile, reportedBytes: 10), under: root)
        return (store, users, home, tiny)
    }

    private func workspace(_ store: TreeStore) async throws -> TreeWorkspaceState {
        let page = try await store.treeChildren(.init(scan: store.scanID, root: root, parent: root))
        var state = TreeWorkspaceState()
        state.synchronize(scan: store.scanID, root: root, revision: page.revision, selection: nil)
        return state
    }

    func testRootZeroAndReferenceSelectionRevealDoNotNavigate() async throws {
        let (store, users, home, tiny) = try await fixture()
        var state = try await workspace(store)
        XCTAssertEqual(state.expanded, [root]); XCTAssertNil(state.selection)
        let scope = try XCTUnwrap(state.context)
        var version = state.version
        for id in [root, users, home, tiny] {
            state.select(id)
            let request = try XCTUnwrap(state.requestReveal(context: scope))
            state.select(id) // repeat click must not cancel pending reveal
            let path = try await store.treeAncestors(root: root, node: id)
            XCTAssertTrue(state.complete(request, path: path))
            XCTAssertEqual(state.selection, id); XCTAssertEqual(state.context, scope)
            XCTAssertEqual(state.revealedPath?.node, id)
            XCTAssertGreaterThan(state.version, version)
            version = state.version
            state.select(id)
            XCTAssertEqual(state.version, version)
        }
        XCTAssertEqual(state.expanded, [root, users, home])
        XCTAssertEqual(state.revealedPath?.items.last?.displayName, "<مرحبا & tiny>")
        XCTAssertTrue(state.setExpanded(users, false, context: scope))
        XCTAssertEqual(state.selection, tiny)
        XCTAssertFalse(state.expanded.contains(users))
        state.select(nil); XCTAssertNil(state.selection)
        XCTAssertNil(state.requestReveal(context: scope))
    }

    func testPagingDuplicateNamesSortAndCollapsePreserveIdentity() async throws {
        let (store, _, _, _) = try await fixture()
        var state = try await workspace(store)
        var scope = try XCTUnwrap(state.context)
        let firstRequest = try XCTUnwrap(state.requestChildren(parent: root, pageSize: 1, context: scope))
        let first = try await store.treeChildren(firstRequest.query)
        XCTAssertTrue(state.complete(firstRequest, page: first))
        state.select(first.items[0].record.id)
        let nextRequest = try XCTUnwrap(state.requestChildren(parent: root, next: true, pageSize: 1, context: scope))
        let next = try await store.treeChildren(nextRequest.query)
        XCTAssertEqual(first.items[0].displayName, next.items[0].displayName)
        XCTAssertNotEqual(first.items[0].record.id, next.items[0].record.id)
        XCTAssertTrue(state.complete(nextRequest, page: next))
        let selected = state.selection
        for field in [TreeSortField.name, .size, .percentOfParent] {
            for ascending in [true, false] {
                XCTAssertTrue(state.setSort(.init(field, ascending: ascending), context: scope))
                scope = try XCTUnwrap(state.context)
                let request = try XCTUnwrap(state.requestChildren(parent: root, context: scope))
                XCTAssertEqual(request.query.sort, .init(field, ascending: ascending))
                let page = try await store.treeChildren(request.query)
                XCTAssertTrue(state.complete(request, page: page))
                XCTAssertEqual(state.selection, selected)
            }
        }
        XCTAssertTrue(state.setExpanded(root, false, context: scope))
        XCTAssertEqual(state.selection, selected)
        XCTAssertNil(state.requestChildren(parent: root, context: scope))
        XCTAssertTrue(state.setExpanded(root, true, context: scope))
        XCTAssertNil(state.requestChildren(parent: root, next: true, context: scope))
    }

    // While a scan runs, the scanner serves the displayed result's
    // revision at its newest state; the workspace takes that newer page or
    // path, and still refuses one older than its context.
    func testNewerPagesAndPathsOfARunningScanComplete() async throws {
        let (store, _, _, tiny) = try await fixture()
        var state = try await workspace(store)
        let scope = try XCTUnwrap(state.context)
        let older = try await store.treeChildren(.init(scan: store.scanID, root: root, parent: root))
        _ = try await store.insert(.init(displayName: "new", kind: .regularFile, reportedBytes: 2), under: root)
        let request = try XCTUnwrap(state.requestChildren(parent: root, context: scope))
        let page = try await store.treeChildren(request.query)
        XCTAssertGreaterThan(page.revision, scope.revision)
        XCTAssertTrue(page.items.contains { $0.displayName == "new" })
        XCTAssertTrue(state.complete(request, page: page))
        state.select(tiny)
        let reveal = try XCTUnwrap(state.requestReveal(context: scope))
        let path = try await store.treeAncestors(root: root, node: tiny, expectedRevision: scope.revision)
        XCTAssertTrue(state.complete(reveal, path: path))
        XCTAssertEqual(state.revealedPath?.revision, page.revision)
        state.synchronize(scan: store.scanID, root: root, revision: page.revision, selection: tiny)
        let current = try XCTUnwrap(state.context)
        let late = try XCTUnwrap(state.requestChildren(parent: root, context: current))
        XCTAssertFalse(state.complete(late, page: older))
    }

    func testLateChildrenAfterCollapseSortRevisionAndNewScan() async throws {
        let (store, _, _, _) = try await fixture()
        var state = try await workspace(store)
        for change in 0..<5 {
            let scope = try XCTUnwrap(state.context)
            _ = state.setExpanded(root, true, context: scope)
            let request = try XCTUnwrap(state.requestChildren(parent: root, context: scope))
            let page = try await store.treeChildren(request.query)
            switch change {
            case 0: _ = state.setExpanded(root, false, context: scope)
            case 1: _ = state.setSort(.init(.name, ascending: true), context: scope)
            case 2: state.cancelRequests()
            case 3:
                _ = try await store.insert(.init(displayName: "new", kind: .regularFile, reportedBytes: 2), under: root)
                let fresh = try await store.treeChildren(.init(scan: store.scanID, root: root, parent: root))
                state.synchronize(scan: store.scanID, root: root, revision: fresh.revision, selection: root)
            default:
                state.synchronize(scan: ScanID(rawValue: 42), root: root, revision: scope.revision, selection: nil)
                XCTAssertNil(state.selection); XCTAssertEqual(state.expanded, [root])
            }
            XCTAssertFalse(state.complete(request, page: page))
            XCTAssertFalse(state.fail(request))
        }
    }

    func testRevealCannotUndoNewSelectionClearCollapseOrScopeRoundTrip() async throws {
        let (store, users, home, tiny) = try await fixture()
        var state = try await workspace(store)
        let path = try await store.treeAncestors(root: root, node: tiny)
        for change in 0..<5 {
            let scope = try XCTUnwrap(state.context)
            state.select(tiny)
            let request = try XCTUnwrap(state.requestReveal(context: scope))
            switch change {
            case 0: state.select(home)
            case 1: state.select(nil)
            case 2: _ = state.setExpanded(users, false, context: scope)
            case 3:
                state.synchronize(scan: store.scanID, root: home, revision: scope.revision, selection: tiny)
                state.synchronize(scan: store.scanID, root: root, revision: scope.revision, selection: tiny)
            default: state.reset()
            }
            XCTAssertFalse(state.complete(request, path: path))
            XCTAssertNil(state.revealedPath)
        }
    }

    func testSupersededRequestsAndRetryRejectDuplicateCompletion() async throws {
        let (store, _, _, tiny) = try await fixture()
        var state = try await workspace(store)
        let scope = try XCTUnwrap(state.context)
        let first = try XCTUnwrap(state.requestChildren(parent: root, context: scope))
        let second = try XCTUnwrap(state.requestChildren(parent: root, context: scope))
        let page = try await store.treeChildren(second.query)
        XCTAssertFalse(state.complete(first, page: page))
        XCTAssertTrue(state.fail(second)); XCTAssertFalse(state.fail(second))
        let retry = try XCTUnwrap(state.requestChildren(parent: root, context: scope))
        XCTAssertTrue(state.complete(retry, page: page)); XCTAssertFalse(state.complete(retry, page: page))
        state.select(tiny)
        let old = try XCTUnwrap(state.requestReveal(context: scope))
        let current = try XCTUnwrap(state.requestReveal(context: scope))
        let path = try await store.treeAncestors(root: root, node: tiny)
        XCTAssertFalse(state.complete(old, path: path))
        XCTAssertTrue(state.complete(current, path: path)); XCTAssertFalse(state.complete(current, path: path))
    }

    // An expansion or collapse that changes nothing is accepted and
    // advances no version, so the bridge publishes nothing for it; a collapse
    // that ends a reveal still changes the state.
    func testOnlyAnExpansionThatChangesTheStateAdvancesItsVersion() async throws {
        let (store, users, _, tiny) = try await fixture()
        var state = try await workspace(store)
        let scope = try XCTUnwrap(state.context)
        var version = state.version
        func expand(_ node: NodeID, _ value: Bool, changes: Bool, line: UInt = #line) {
            XCTAssertTrue(state.setExpanded(node, value, context: scope), line: line)
            XCTAssertEqual(state.version, changes ? version &+ 1 : version, line: line)
            version = state.version
        }
        expand(users, true, changes: true)
        expand(users, true, changes: false)
        expand(root, true, changes: false)
        expand(users, false, changes: true)
        expand(users, false, changes: false)
        // A collapse of a collapsed folder still stops the selection's
        // automatic reveal, then changes nothing.
        state.select(tiny)
        version = state.version
        XCTAssertTrue(state.revealSelection)
        expand(users, false, changes: true)
        XCTAssertFalse(state.revealSelection)
        expand(users, false, changes: false)
        // It also ends an explicit reveal held.
        let request = try XCTUnwrap(state.requestReveal(context: scope))
        expand(users, false, changes: true)
        XCTAssertFalse(state.accepts(request))
        expand(users, false, changes: false)
        XCTAssertEqual(state.expanded, [root])
    }

    func testMismatchedPayloadFailsClosedAndExpansionSurvivesScopeChange() async throws {
        let (store, users, home, tiny) = try await fixture()
        var state = try await workspace(store)
        let scope = try XCTUnwrap(state.context)
        _ = state.setExpanded(users, true, context: scope)
        let request = try XCTUnwrap(state.requestChildren(parent: root, context: scope))
        let wrongPage = try await store.treeChildren(.init(scan: store.scanID, root: root, parent: users))
        XCTAssertFalse(state.complete(request, page: wrongPage))
        state.select(tiny)
        let reveal = try XCTUnwrap(state.requestReveal(context: scope))
        let wrongPath = try await store.treeAncestors(root: users, node: tiny)
        XCTAssertFalse(state.complete(reveal, path: wrongPath))
        state.synchronize(scan: store.scanID, root: home, revision: scope.revision, selection: tiny)
        XCTAssertEqual(state.expanded, [root, users, home])
        XCTAssertFalse(state.setSort(.init(.name), context: scope))
        XCTAssertFalse(state.setExpanded(users, false, context: scope))
        XCTAssertNil(state.requestChildren(parent: home, context: scope))
        XCTAssertNil(state.requestReveal(context: scope))
    }
}
