import DiskitLocalization
import DiskitProductCore
import DiskitScanner
import XCTest

final class StaleCausePresentationTests: XCTestCase {
    func testEveryCauseHasStaleLineTextAndPathsStayVerbatim() {
        let path = "C:\\Users\\me\\{name} 100%.iso"
        let expected: [(SnapshotStaleCause, ProductMessageKey, String)] = [
            (.sizeChanged(path: path), .stale_cause_size_changed, "Changed: \(path)"),
            (.uncertainChange(path: path, .renamed), .stale_cause_renamed, "Renamed or moved: \(path)"),
            (.uncertainChange(path: path, .restatFailed), .stale_cause_restat_failed,
             "A change could not be measured: \(path)"),
            (.uncertainChange(path: path, .kindChanged), .stale_cause_kind_changed,
             "Replaced by a different kind of item: \(path)"),
            (.uncertainChange(path: path, .sharedStorage), .stale_cause_shared_storage,
             "A linked or cloned file changed: \(path)"),
            (.uncertainChange(path: path, .incompleteEntry), .stale_cause_incomplete_entry,
             "Changed where the scan had incomplete information: \(path)"),
            (.uncertainChange(path: path, .unwatchedDirectory), .stale_cause_unwatched_directory,
             "New folder whose contents are not followed: \(path)"),
            (.rootChanged(path: path), .stale_cause_root_changed,
             "The scanned folder was moved, replaced or removed: \(path)"),
            (.unlocatedChange(.overflow), .stale_cause_overflow, "Too many changes arrived to follow"),
            (.unlocatedChange(.watchFailed), .stale_cause_watch_failed, "Change monitoring stopped"),
            (.unlocatedChange(.unspecified), .stale_cause_unspecified,
             "Files changed after this result was presented"),
            (.trackingLimit, .stale_cause_tracking_limit, "Too many changed items to follow"),
            (.filesystemOperation, .stale_cause_filesystem_operation, "Changed by an action in this app"),
        ]
        for (cause, key, english) in expected {
            XCTAssertEqual(cause.message.key, key)
            XCTAssertEqual(cause.message.english, english)
        }
    }

    func testStatusLineNestsTheCause() {
        let line = SnapshotStaleCause.sizeChanged(path: "/data/big.iso").statusLine
        XCTAssertEqual(line.key, .status_stale_cause)
        XCTAssertEqual(line.english, "Snapshot stale \u{2014} Changed: /data/big.iso")
    }
}
