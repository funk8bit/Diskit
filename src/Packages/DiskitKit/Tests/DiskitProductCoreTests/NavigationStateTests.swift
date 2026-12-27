import XCTest
@testable import DiskitScanner
import DiskitProductCore

final class NavigationStateTests: XCTestCase {
    private func node(_ value: UInt32) -> NodeID { NodeID(rawValue: value) }
    private func active() -> NavigationState {
        var state = NavigationState(); state.reset(scan: ScanID(rawValue: 1)); return state
    }
    func testPointerRepeatClickKeepsSelectionIncludingRootWithoutNavigation() {
        // D2 decision: a repeat click on the selected item keeps it.
        var state = active()
        for id in [node(0), node(7)] {
            state.click(id)
            XCTAssertEqual(state.selection, id)
            state.click(id)
            XCTAssertEqual(state.selection, id)
            state.select(id) // Keyboard/context selection remains idempotent.
            XCTAssertEqual(state.selection, id)
            state.click(id)
            XCTAssertEqual(state.selection, id)
            XCTAssertEqual(state.focus, node(0))
            XCTAssertEqual(state.history, [node(0)])
        }
        state.click(node(7)); state.click(node(8))
        XCTAssertEqual(state.selection, node(8))
    }
    @MainActor
    func testInitialHomeCandidatesUseConcreteDirectHierarchyDirectories() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: DiscoveredEntry(
            displayName: "home", kind: .directory, reportedBytes: 0))
        let directory = try await store.insert(DiscoveredEntry(
            displayName: "resident", kind: .directory, reportedBytes: 1_000_000), under: store.rootID)
        _ = try await store.insert(DiscoveredEntry(displayName: "nested", kind: .directory,
            reportedBytes: 1_000), under: directory)
        for kind in [NodeKind.regularFile, .symbolicLink, .packageDirectory, .other] {
            _ = try await store.insert(DiscoveredEntry(displayName: "sibling-\(kind)", kind: kind,
                reportedBytes: 1_000), under: store.rootID)
        }
        // Tiny sibling files become a synthetic hierarchy group, never a
        // directory candidate. This uses the scanner's actual projection.
        for i in 0..<10 {
            _ = try await store.insert(DiscoveredEntry(displayName: "tiny-\(i)", kind: .regularFile,
                reportedBytes: 1), under: store.rootID)
        }
        let page = try await store.presentationPage(focusedNode: store.rootID, visibleDepth: 3,
            hierarchySmallObjectFractionThreshold: 0.0001, listPageSize: 100)
        XCTAssertFalse(page.hierarchy.smallObjectAggregates.isEmpty)
        let candidates = NavigationState.directDirectoryCandidates(in: page.hierarchy)
        XCTAssertEqual(candidates, [directory])
        var state = active()
        XCTAssertTrue(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: candidates, context: state.context))
        XCTAssertEqual(state.focus, directory)
    }
    func testInitialHomeFocusWaitsForCompletionAndKeepsHistory() {
        var state = active()
        XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: "/home", complete: false,
            directDirectories: [node(7)], context: state.context))
        XCTAssertTrue(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: [node(7)], context: state.context))
        XCTAssertEqual(state.focus, node(7))
        XCTAssertEqual(state.history, [node(0), node(7)])
        XCTAssertTrue(state.back())
        XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: [node(7)], context: state.context))
        XCTAssertEqual(state.focus, node(0))
        XCTAssertTrue(state.forward())
        state.reset(scan: ScanID(rawValue: 2))
        XCTAssertTrue(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: [node(9)], context: state.context))
        XCTAssertEqual(state.focus, node(9))
    }
    func testInitialHomeFocusConsidersEmptyAndAmbiguousRootsOnce() {
        for directories in [[], [node(7), node(8)]] {
            var state = active()
            XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
                directDirectories: directories, context: state.context))
            XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
                directDirectories: [node(7)], context: state.context))
            XCTAssertEqual(state.focus, node(0))
            XCTAssertFalse(state.canGoBack)
        }
    }
    func testInitialHomeFocusRejectsOtherRootsAndInactiveScans() {
        for path in ["", "/", "/tmp", "/home/user", "/tmp/home"] {
            var state = active()
            XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: path, complete: true,
                directDirectories: [node(7)], context: state.context))
            XCTAssertEqual(state.focus, node(0))
        }
        var state = NavigationState()
        XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: [node(7)], context: state.context))
    }
    func testInitialHomeFocusRejectsObsoleteProjectionAndNonrootFocus() {
        var state = active()
        let old = state.context
        state.select(node(8))
        XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: [node(7)], context: old))
        XCTAssertEqual(state.selection, node(8))
        XCTAssertTrue(state.navigate(to: node(9)))
        XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: [node(7)], context: state.context))
        XCTAssertEqual(state.focus, node(9))
        XCTAssertTrue(state.back())
        // Match GTK: the first completed root publication is still eligible
        // when earlier manual navigation kept completion focused elsewhere.
        XCTAssertTrue(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: [node(7)], context: state.context))
        state.reset(scan: ScanID(rawValue: 2))
        XCTAssertFalse(state.focusSoleHomeDirectory(rootPath: "/home", complete: true,
            directDirectories: [node(7)], context: old))
    }
    func testDisabledAndScanReset() {
        var state = NavigationState()
        XCTAssertFalse(state.navigate(to: node(1)))
        XCTAssertFalse(state.back()); XCTAssertFalse(state.forward()); XCTAssertFalse(state.parent())
        state.reset(scan: ScanID(rawValue: 1)); state.navigate(to: node(2)); state.select(node(3))
        let old = state.context
        state.reset(scan: ScanID(rawValue: 2))
        XCTAssertEqual(state.focus, node(0)); XCTAssertNil(state.selection)
        XCTAssertEqual(state.history, [node(0)]); XCTAssertEqual(state.breadcrumbs, [node(0)])
        XCTAssertFalse(state.canGoBack); XCTAssertFalse(state.canGoForward)
        XCTAssertFalse(state.activate(node: node(3), parent: node(2), kind: .regularFile, context: old))
        state.reset()
        XCTAssertNil(state.scan)
    }
    func testBackForwardAndBranchTruncation() {
        var state = active()
        state.navigate(to: node(1)); state.navigate(to: node(2)); state.select(node(4))
        XCTAssertTrue(state.back()); XCTAssertEqual(state.focus, node(1)); XCTAssertNil(state.selection)
        XCTAssertTrue(state.canGoForward)
        XCTAssertTrue(state.forward()); XCTAssertEqual(state.focus, node(2)); XCTAssertFalse(state.canGoForward)
        XCTAssertTrue(state.back()); XCTAssertTrue(state.navigate(to: node(3)))
        XCTAssertEqual(state.history, [node(0), node(1), node(3)])
        XCTAssertFalse(state.forward())
        XCTAssertTrue(state.back()); XCTAssertTrue(state.back()); XCTAssertFalse(state.back())
        XCTAssertEqual(state.focus, node(0)); XCTAssertFalse(state.canGoBack)
    }
    func testNoOpNavigationDoesNotChangeHistoryOrSelection() {
        var state = active()
        state.select(node(5)); let context = state.context
        XCTAssertFalse(state.navigate(to: node(0), retainingSelection: node(9)))
        XCTAssertEqual(state.selection, node(5)); XCTAssertEqual(state.context, context)
        XCTAssertEqual(state.history.count, 1)
    }
    func testActivationRulesAndRetainedFileSelection() {
        var state = active()
        XCTAssertTrue(state.activate(node: node(1), parent: node(0), kind: .packageDirectory, context: state.context))
        XCTAssertEqual(state.focus, node(1)); XCTAssertNil(state.selection)
        state.select(node(3))
        XCTAssertTrue(state.activate(node: node(3), parent: node(2), kind: .regularFile, context: state.context))
        XCTAssertEqual(state.focus, node(2)); XCTAssertEqual(state.selection, node(3))
        XCTAssertFalse(state.activate(node: node(3), parent: node(2), kind: .regularFile, context: state.context))
        XCTAssertEqual(state.history, [node(0), node(1), node(2)])
        XCTAssertFalse(state.activate(node: node(0), parent: nil, kind: .other, context: state.context))
        XCTAssertTrue(state.activate(node: node(4), parent: node(1), kind: .symbolicLink, context: state.context))
        XCTAssertEqual(state.focus, node(1)); XCTAssertEqual(state.selection, node(4))
    }
    func testOpenViewEligibilityMatchesActivationDestination() {
        for kind in [NodeKind.directory, .packageDirectory, .regularFile, .symbolicLink, .other] {
            for parent in [nil, node(0), node(2)] {
                for focus in [node(0), node(1), node(2)] {
                    var state = active()
                    if focus != node(0) { state.navigate(to: focus) }
                    let eligible = NavigationState.canOpenView(node: node(1), parent: parent,
                        kind: kind, focus: focus, synthetic: false)
                    XCTAssertEqual(eligible, state.activate(node: node(1), parent: parent,
                        kind: kind, context: state.context))
                    XCTAssertFalse(NavigationState.canOpenView(node: node(1), parent: parent,
                        kind: kind, focus: focus, synthetic: true))
                }
            }
        }
        XCTAssertFalse(NavigationState.canOpenView(node: node(1), parent: node(2),
            kind: nil, focus: node(0), synthetic: false))
    }
    func testBreadcrumbValidationAndParentNeverUsesPreviousFocus() {
        var state = active()
        state.navigate(to: node(2))
        let previous = state.context
        XCTAssertTrue(state.updateBreadcrumbs([node(0), node(1), node(2)], context: previous))
        XCTAssertTrue(state.canGoToParent)
        state.navigate(to: node(5))
        XCTAssertFalse(state.canGoToParent); XCTAssertFalse(state.parent())
        XCTAssertFalse(state.updateBreadcrumbs([node(0), node(1), node(2)], context: previous))
        XCTAssertFalse(state.updateBreadcrumbs([node(0), node(5), node(5)], context: state.context))
        XCTAssertFalse(state.updateBreadcrumbs([node(5)], context: state.context))
        XCTAssertTrue(state.updateBreadcrumbs([node(0), node(4), node(5)], context: state.context))
        XCTAssertTrue(state.parent()); XCTAssertEqual(state.focus, node(4))
        XCTAssertNil(state.selection); XCTAssertFalse(state.canGoToParent)
    }
    func testLateActivationCannotOverrideNewSelectionOrFocus() {
        var state = active()
        state.select(node(1)); let selected = state.context
        state.select(node(2))
        XCTAssertFalse(state.activate(node: node(1), parent: node(0), kind: .directory, context: selected))
        let context = state.context
        state.navigate(to: node(3)); state.back()
        XCTAssertEqual(state.focus, context.focus)
        XCTAssertFalse(state.activate(node: node(2), parent: node(0), kind: .directory, context: context))
        state.select(nil)
        XCTAssertNil(state.selection)
    }
}
