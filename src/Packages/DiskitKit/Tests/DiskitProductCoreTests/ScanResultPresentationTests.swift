import XCTest
import DiskitProductCore

final class ScanResultPresentationTests: XCTestCase {
    func testFailureRecoveryPreservesPartialResults() {
        for phase: ProductScanPhase in [.idle, .scanning, .cancelling, .completed, .cancelled, .stale, .failed] {
            XCTAssertEqual(ScanResultPresentation.showsFailureRecovery(phase: phase, hasVisibleResults: false), phase == .failed)
            XCTAssertFalse(ScanResultPresentation.showsFailureRecovery(phase: phase, hasVisibleResults: true))
        }
    }
    func testOnlyCompleteEmptyRootUsesSuccessfulEmptySurface() {
        func empty(_ phase: ProductScanPhase = .completed, revision: Bool = true,
                   stale: Bool = false, complete: Bool = true, issues: UInt64 = 0,
                   nodes: UInt64 = 1, pending: UInt64 = 0, root: Bool = true,
                   members: Int = 0) -> Bool {
            ScanResultPresentation(phase: phase, hasRevision: revision, stale: stale,
                rootComplete: complete, issueCount: issues, discoveredNodes: nodes,
                pendingContainers: pending, focusedOnRoot: root,
                hierarchyMemberCount: members).successfulEmpty
        }
        XCTAssertTrue(empty())
        for phase: ProductScanPhase in [.idle, .scanning, .cancelling, .cancelled, .stale, .failed] {
            XCTAssertFalse(empty(phase))
        }
        XCTAssertFalse(empty(revision: false))
        XCTAssertFalse(empty(stale: true))
        XCTAssertFalse(empty(complete: false))
        XCTAssertFalse(empty(issues: 1))
        XCTAssertFalse(empty(issues: .max))
        XCTAssertFalse(empty(nodes: 0))
        // A zero-byte file or empty subdirectory still counts as an item.
        XCTAssertFalse(empty(nodes: 2))
        XCTAssertFalse(empty(nodes: .max))
        XCTAssertFalse(empty(pending: 1))
        XCTAssertFalse(empty(root: false))
        XCTAssertFalse(empty(members: 1))
        XCTAssertFalse(empty(members: -1))
    }
}
