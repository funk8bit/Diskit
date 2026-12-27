import XCTest
@testable import DiskitProductCore

final class VolumeOverviewCapacityTests: XCTestCase {
    func testReservedBlocksRemainFreeButNotAvailable() {
        let value = VolumeOverviewCapacity(capacity: 1000, free: 400, available: 300)
        XCTAssertEqual(value.usedBytes, 600)
        XCTAssertEqual(value.freeBytes, 400)
        XCTAssertEqual(value.availableBytes, 300)
    }
    func testUnknownAndInvalidCapacityAreNotEmptyDisks() {
        for (total, free): (UInt64?, UInt64?) in [(nil, 1), (1, nil), (0, 0), (1, 2)] {
            let value = VolumeOverviewCapacity(capacity: total, free: free, available: 0)
            XCTAssertFalse(value.known)
            XCTAssertNil(value.usedBytes)
            XCTAssertNil(value.availableBytes)
        }
        let full = VolumeOverviewCapacity(capacity: 1000, free: 0, available: 0)
        XCTAssertEqual(full.usedBytes, 1000)
        XCTAssertTrue(full.known)
    }
    func testExactIntegersAndIndependentAvailability() {
        let value = VolumeOverviewCapacity(capacity: .max, free: .max - 1, available: nil)
        XCTAssertEqual(value.usedBytes, 1)
        XCTAssertEqual(value.freeBytes, UInt64.max - 1)
        XCTAssertNil(value.availableBytes)
        XCTAssertNil(VolumeOverviewCapacity(capacity: 10, free: 2, available: 3).availableBytes)
    }
}
