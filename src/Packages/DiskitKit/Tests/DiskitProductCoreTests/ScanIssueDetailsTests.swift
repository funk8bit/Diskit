import XCTest
import DiskitProductCore
@testable import DiskitScanner

final class ScanIssueDetailsTests: XCTestCase {
    func testDistinctSortedCodesExcludeOtherIssueCategories() {
        let details = ScanIssueDetails(warnings: [
            .recoverableIO(code: 36), .permissionDenied,
            .recoverableIO(code: 5), .recoverableIO(code: 36),
            .recoverableIO(code: .max), .recoverableIO(code: .min)
        ])
        XCTAssertEqual(details.recoverableIOCodes, [.min, 5, 36, .max])
        XCTAssertEqual(ScanIssueDetails().recoverableIOCodes, [])
        XCTAssertEqual(ScanIssueDetails(warnings: [.permissionDenied]).recoverableIOCodes, [])
    }

    func testEveryTerminalRetainsCodesThroughInvalidationAndNewScanClearsThem() {
        let scan = ScanID(rawValue: 1)
        let revision = Revision(rawValue: 2)
        let progress = ScanProgress(discoveredNodes: 3, completedContainers: 1,
            pendingContainers: 0, knownBytes: 0, issueCount: 2)
        let warnings: [EntryIssue] = [.recoverableIO(code: 36), .recoverableIO(code: 5)]
        let timings = ScanStageTimings(directoryEnumeration: .zero, adapterMetadata: .zero,
            storeInsertion: .zero, eventDelivery: .zero, terminalReconciliation: .zero,
            cancellationDrain: nil, enumeratedDirectories: 1, insertedNodes: 3,
            deliveredEventsBeforeTerminal: 1)
        let events: [ScanEvent] = [
            .finished(ScanFinished(scan: scan, revision: revision, progress: progress,
                warnings: warnings, elapsed: .zero, completeness: .complete, stageTimings: timings)),
            .cancelled(ScanCancelled(scan: scan, revision: revision, reason: .requested,
                progress: progress, warnings: warnings, elapsed: .zero,
                completeness: .complete, stageTimings: timings)),
            .failed(ScanFailed(scan: scan, revision: revision, error: .rootLost,
                progress: progress, warnings: warnings, elapsed: .zero,
                completeness: .complete, stageTimings: timings))
        ]
        for event in events {
            var details = ScanIssueDetails()
            details.consume(event)
            XCTAssertEqual(details.recoverableIOCodes, [5, 36])
            details.consume(.snapshotInvalidated(ScanInvalidation(scan: scan, revision: revision)))
            XCTAssertEqual(details.recoverableIOCodes, [5, 36])
            details.consume(.started(ScanStarted(scan: scan, revision: revision,
                metric: .allocatedBytes, progress: progress)))
            XCTAssertEqual(details.recoverableIOCodes, [])
            details.consume(.changed(ScanChangeNotice(scan: scan, revision: revision, progress: progress)))
            XCTAssertEqual(details.recoverableIOCodes, [])
        }
    }
}
