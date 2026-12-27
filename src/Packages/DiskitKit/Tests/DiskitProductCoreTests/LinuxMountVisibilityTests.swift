import XCTest
@testable import DiskitProductCore

final class LinuxMountVisibilityTests: XCTestCase {
    func testOverviewRootsAndInternalMounts() {
        XCTAssertTrue(LinuxMountVisibility.includes(path: "/", systemInternal: true))
        XCTAssertTrue(LinuxMountVisibility.includes(path: "/home", systemInternal: true))
        XCTAssertTrue(LinuxMountVisibility.includes(path: "/media/external", systemInternal: false))
        XCTAssertFalse(LinuxMountVisibility.includes(path: "/run", systemInternal: true))
        XCTAssertFalse(LinuxMountVisibility.includes(path: "/run/credentials/service", systemInternal: true))
        XCTAssertFalse(LinuxMountVisibility.includes(path: "/run/user/1000/gvfs", systemInternal: false))
        XCTAssertFalse(LinuxMountVisibility.includes(path: "relative", systemInternal: false))
        XCTAssertFalse(LinuxMountVisibility.includes(path: "", systemInternal: false))
    }
}
