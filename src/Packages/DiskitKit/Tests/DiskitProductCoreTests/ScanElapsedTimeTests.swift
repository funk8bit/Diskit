import XCTest
@testable import DiskitProductCore

final class ScanElapsedTimeTests: XCTestCase {
    func testTerminalDurationFreezesAndNewScanResets() {
        var time = ScanElapsedTime()
        XCTAssertEqual(time.milliseconds(at: 100_000_000), 0)
        time.start(at: 1_000_000)
        XCTAssertEqual(time.milliseconds(at: 3_500_000), 2)
        time.finish(at: 5_000_000)
        time.finish(at: 900_000_000)
        XCTAssertEqual(time.milliseconds(at: 1_000_000_000), 4)
        time.start(at: 2_000_000_000)
        XCTAssertEqual(time.milliseconds(at: 2_001_000_000), 1)
    }
    func testClockRegressionDoesNotUnderflow() {
        var time = ScanElapsedTime()
        time.finish(at: 0)
        time.start(at: 10_000_000)
        XCTAssertEqual(time.milliseconds(at: 1), 0)
        time.finish(at: 1)
        XCTAssertEqual(time.milliseconds(at: .max), 0)
    }
}
