import XCTest
import DiskitProductCore
import DiskitLocalization

final class ScanStatusPresentationTests: XCTestCase {
    func testPhaseGuidanceAndIssuePrecedence() {
        let cases: [(ProductScanPhase, ProductMessageKey, ProductMessageKey)] = [
            (.idle, .status_ready, .guidance_complete),
            (.scanning, .status_progressive, .guidance_scanning),
            (.cancelling, .status_cancelling, .guidance_cancelling),
            (.completed, .status_complete, .guidance_complete),
            (.stale, .status_stale, .guidance_stale),
            (.cancelled, .status_cancelled, .guidance_cancelled),
            (.failed, .status_failed, .guidance_failed)
        ]
        for (phase, title, guidance) in cases {
            for count in [UInt64(0), 1, .max] {
                let value = ScanStatusPresentation(phase: phase, hasRevision: true, issueCount: count)
                // A cancelled scan with issues still says it was cancelled.
                let limited = count > 0 && phase == .completed
                XCTAssertEqual(value.title, ProductMessage(limited ? .status_access_limited : title))
                XCTAssertEqual(value.guidance, ProductMessage(limited ? .guidance_access_limited : guidance))
            }
        }
        XCTAssertEqual(ScanStatusPresentation(phase: .scanning, hasRevision: false, issueCount: 0).title,
                       ProductMessage(.status_starting))
    }
    func testFailureDetailsStayLiteralAndEmptyDetailsUseGuidance() {
        XCTAssertEqual(ScanStatusPresentation(phase: .failed, hasRevision: false, issueCount: 0, error: "").guidance,
                       ProductMessage(.guidance_failed))
        XCTAssertEqual(ScanStatusPresentation(phase: .failed, hasRevision: true, issueCount: 5, error: "literal-{detail}").guidance,
                       ProductMessage(.scan_failed_detail, arguments: ["detail": "literal-{detail}"]))
    }
}
