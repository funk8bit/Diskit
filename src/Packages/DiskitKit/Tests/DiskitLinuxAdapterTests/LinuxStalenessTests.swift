import CDiskitLinux
import Dispatch
import DiskitScanner
import Foundation
import Glibc
@testable import DiskitLinuxAdapter
import XCTest

/// The size-relevant rule through the real inotify watch.
final class LinuxStalenessTests: XCTestCase {
    private var fixtureURL: URL!

    override func setUpWithError() throws {
        fixtureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskitLinuxStalenessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let fixtureURL {
            _ = chmod(fixtureURL.appendingPathComponent("sealed").path, 0o700)
            try? FileManager.default.removeItem(at: fixtureURL)
        }
        fixtureURL = nil
    }

    // MARK: - Live watch

    func testVisibleNestedGrowthInvalidatesWithItsPath() async throws {
        let nested = fixtureURL.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let file = nested.appendingPathComponent("mutable.bin")
        try Data([1]).write(to: file)
        let (service, handle) = try await completedScan()
        let before = try await service.summary(handle.id)

        await service.snapshotDidBecomeVisible(handle.id)
        try Data(count: 1_048_576).write(to: file)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("nested", "mutable.bin")))
        let after = try await service.summary(handle.id)
        XCTAssertEqual(after.state, .stale)
        XCTAssertEqual(after.nodeCount, before.nodeCount)
        XCTAssertEqual(after.root.aggregateBytes, before.root.aggregateBytes)
    }

    func testInvalidationBaselineBeginsAtResultPresentation() async throws {
        let file = fixtureURL.appendingPathComponent("mutable.bin")
        try Data([1]).write(to: file)
        let (service, handle) = try await completedScan()

        try Data(count: 1_048_576).write(to: file)
        try await Task.sleep(for: .milliseconds(150))
        let beforePresentation = try await service.summary(handle.id).state
        XCTAssertEqual(beforePresentation, .completed)

        await service.snapshotDidBecomeVisible(handle.id)
        try await Task.sleep(for: .milliseconds(250))
        let atPresentation = try await service.summary(handle.id).state
        XCTAssertEqual(atPresentation, .completed)

        try Data(count: 2_097_152).write(to: file)
        let cause = await waitForInvalidation(handle)
        XCTAssertNotNil(cause)
        let after = try await service.summary(handle.id).state
        XCTAssertEqual(after, .stale)
    }

    func testIrrelevantChurnKeepsTheSnapshotCurrent() async throws {
        try anchor()
        let small = fixtureURL.appendingPathComponent("small.bin")
        try Data(count: 100).write(to: small)
        let log = fixtureURL.appendingPathComponent("app.log")
        try Data(count: 10).write(to: log)
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)

        for round in 0 ..< 20 {
            try Data(repeating: UInt8(round), count: 100).write(to: small)
            let temporary = fixtureURL.appendingPathComponent(".tmp\(round)")
            try Data(count: 1_000).write(to: temporary)
            try FileManager.default.removeItem(at: temporary)
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(count: 10))
            try handle.close()
            let marker = fixtureURL.appendingPathComponent("marker", isDirectory: true)
            try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
            try FileManager.default.removeItem(at: marker)
            _ = chmod(small.path, round.isMultiple(of: 2) ? 0o600 : 0o644)
        }
        let folder = fixtureURL.appendingPathComponent("new folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(count: 10).write(to: folder.appendingPathComponent("note.txt"))
        try await Task.sleep(for: .seconds(1))
        let state = try await service.summary(handle.id).state
        XCTAssertEqual(state, .completed)

        // The watch was live: a visible change still stales.
        try Data(count: 1_048_576).write(to: fixtureURL.appendingPathComponent("download.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("download.bin")))
    }

    func testAtomicSavesAndFileRenamesAreMeasured() async throws {
        try anchor()
        let file = fixtureURL.appendingPathComponent("report.txt")
        try Data(count: 10).write(to: file)
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        // An editor's save: write a temporary file, rename it over the original.
        for round in 0 ..< 5 {
            let replacement = fixtureURL.appendingPathComponent(".report.txt.\(round)")
            try Data(count: 20 + round).write(to: replacement)
            XCTAssertEqual(rename(replacement.path, file.path), 0)
        }
        try FileManager.default.moveItem(at: file, to: fixtureURL.appendingPathComponent("report-old.txt"))
        try await Task.sleep(for: .seconds(1))
        let state = try await service.summary(handle.id).state
        XCTAssertEqual(state, .completed)
        try Data(count: 1_048_576).write(to: fixtureURL.appendingPathComponent("visible.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("visible.bin")))
    }

    func testNewFoldersAreFollowedIncludingEntriesWrittenBeforeTheirWatch() async throws {
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        // Created and filled at once, before the monitor can watch the folders.
        let deep = fixtureURL.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data(count: 1_048_576).write(to: deep.appendingPathComponent("big.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("a", "b", "c", "big.bin")))
    }

    func testGrowthInsideAFolderCreatedAfterPresentationIsMeasured() async throws {
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        let folder = fixtureURL.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("part.bin")
        try Data(count: 10).write(to: file)
        try await Task.sleep(for: .milliseconds(500))
        let quiet = try await service.summary(handle.id).state
        XCTAssertEqual(quiet, .completed)
        try Data(count: 1_048_576).write(to: file)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("downloads", "part.bin")))
    }

    func testAFolderCreatedDuringTheScanIsStillWatched() async throws {
        try anchor()
        let (service, handle) = try await completedScan()
        // After the scan, before presentation: not in the snapshot, but watched.
        let folder = fixtureURL.appendingPathComponent("late", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try await Task.sleep(for: .milliseconds(250))
        await service.snapshotDidBecomeVisible(handle.id)
        try Data(count: 1_048_576).write(to: folder.appendingPathComponent("big.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("late", "big.bin")))
    }

    func testANewFolderThatCannotBeWatchedFallsBackToStale() async throws {
        try XCTSkipIf(geteuid() == 0, "root can watch an unreadable folder")
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        XCTAssertEqual(mkdir(fixtureURL.appendingPathComponent("sealed").path, 0), 0)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .uncertainChange(path: display("sealed"), .unwatchedDirectory))
    }

    func testRenamingAPresentedFolderIsMeasured() async throws {
        let folder = fixtureURL.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(count: 10).write(to: folder.appendingPathComponent("a.jpg"))
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("raw", isDirectory: true), withIntermediateDirectories: false)
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        let renamed = fixtureURL.appendingPathComponent("photos-2026", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: renamed)
        try await Task.sleep(for: .seconds(1))
        let state = try await service.summary(handle.id).state
        XCTAssertEqual(state, .completed)
        // The moved folders' watches follow them to their new paths.
        try Data(count: 1_048_576).write(to: renamed.appendingPathComponent("raw/new.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("photos-2026", "raw", "new.bin")))
    }

    func testAFolderMovedIntoPlaceIsCounted() async throws {
        let small = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent(fixtureURL.lastPathComponent + "-small", isDirectory: true)
        let large = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent(fixtureURL.lastPathComponent + "-large", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: small)
            try? FileManager.default.removeItem(at: large)
        }
        try FileManager.default.createDirectory(at: small, withIntermediateDirectories: false)
        try Data(count: 10).write(to: small.appendingPathComponent("inner"))
        try FileManager.default.createDirectory(
            at: large.appendingPathComponent("nested", isDirectory: true), withIntermediateDirectories: true)
        try Data(count: 1_048_576).write(to: large.appendingPathComponent("nested/big.bin"))
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: small, to: fixtureURL.appendingPathComponent("arrived-small"))
        try await Task.sleep(for: .seconds(1))
        let state = try await service.summary(handle.id).state
        XCTAssertEqual(state, .completed)
        // Moved-in contents are listed and counted, however deep.
        try FileManager.default.moveItem(at: large, to: fixtureURL.appendingPathComponent("arrived-large"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("arrived-large", "nested", "big.bin")))
    }

    func testAFolderSwapLikeFirefoxStaysCurrent() async throws {
        // Firefox's Safe Browsing update: build a copy, rename the shown
        // folder away, rename the copy into place, remove the old one.
        let store = fixtureURL.appendingPathComponent("safebrowsing", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: false)
        for index in 0 ..< 8 { try Data(count: 1_000).write(to: store.appendingPathComponent("list\(index).vlpset")) }
        // As in a real home folder, the store and its copy are far below the
        // visible threshold (here 128 MiB / 1000), even while both exist.
        try anchor(bytes: 134_217_728)
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        for round in 0 ..< 3 {
            let updating = fixtureURL.appendingPathComponent("safebrowsing-updating", isDirectory: true)
            let backup = fixtureURL.appendingPathComponent("safebrowsing-backup", isDirectory: true)
            try FileManager.default.createDirectory(at: updating, withIntermediateDirectories: false)
            for index in 0 ..< 8 {
                try Data(count: 1_000 + round).write(to: updating.appendingPathComponent("list\(index).vlpset"))
            }
            try FileManager.default.moveItem(at: store, to: backup)
            try FileManager.default.moveItem(at: updating, to: store)
            try FileManager.default.removeItem(at: backup)
        }
        try await Task.sleep(for: .seconds(1))
        let state = try await service.summary(handle.id).state
        XCTAssertEqual(state, .completed)
        try Data(count: 1_048_576).write(to: store.appendingPathComponent("visible.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("safebrowsing", "visible.bin")))
    }

    func testAPathBeneathAFormerFileIsAKindChange() async throws {
        let entry = fixtureURL.appendingPathComponent("entry")
        try Data(count: 10).write(to: entry)
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.removeItem(at: entry)
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: false)
        try Data(count: 10).write(to: entry.appendingPathComponent("inner"))
        let cause = await waitForInvalidation(handle)
        XCTAssertTrue(
            cause == .uncertainChange(path: display("entry"), .kindChanged)
                || cause == .uncertainChange(path: display("entry", "inner"), .kindChanged),
            "cause: \(String(describing: cause))"
        )
    }

    func testANewHardLinkIsBoundedByItsAllocation() async throws {
        let owner = fixtureURL.appendingPathComponent("owner.bin")
        try Data(count: 10).write(to: owner)
        let large = fixtureURL.appendingPathComponent("large.bin")
        try Data(repeating: 5, count: 16_777_216).write(to: large)
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        // A small file's link cannot change a total visibly, however counted.
        XCTAssertEqual(link(owner.path, fixtureURL.appendingPathComponent("alias.bin").path), 0)
        try await Task.sleep(for: .seconds(1))
        let state = try await service.summary(handle.id).state
        XCTAssertEqual(state, .completed)
        // A large one could.
        XCTAssertEqual(link(large.path, fixtureURL.appendingPathComponent("large-alias.bin").path), 0)
        guard case .uncertainChange(_, .sharedStorage) = await waitForInvalidation(handle) else {
            XCTFail("expected a shared-storage fallback")
            return
        }
    }

    func testAChangeThroughAFollowedLinkFallsBackToStale() async throws {
        let target = fixtureURL.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data(count: 10).write(to: target.appendingPathComponent("nested.bin"))
        XCTAssertEqual(symlink("target", fixtureURL.appendingPathComponent("inside-link").path), 0)
        try anchor()
        let (service, handle) = try await completedScan(linkPolicy: .followWithinRoot)
        await service.snapshotDidBecomeVisible(handle.id)
        // Below the visible threshold at its real path; the linked path is
        // one watch with two paths, and the followed one cannot be measured.
        try Data(count: 20).write(to: target.appendingPathComponent("nested.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .uncertainChange(path: display("inside-link", "nested.bin"), .incompleteEntry))
    }

    func testRenamingTheRootInvalidates() async throws {
        let renamed = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent(fixtureURL.lastPathComponent + "-renamed", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: renamed) }
        try Data([1]).write(to: fixtureURL.appendingPathComponent("file"))
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: fixtureURL, to: renamed)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .rootChanged(path: display()))
    }

    func testRemovingTheRootInvalidates() async throws {
        // Removing contents first is a size change of its own, so the root is
        // empty and its own removal decides.
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.removeItem(at: fixtureURL)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .rootChanged(path: display()))
    }

    // MARK: - Re-stat

    func testRestatMeasuresAsTheScan() async throws {
        let file = fixtureURL.appendingPathComponent("measured.bin")
        try Data(count: 70_000).write(to: file)
        let folder = fixtureURL.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(count: 10).write(to: folder.appendingPathComponent("inner.bin"))
        XCTAssertEqual(symlink("folder", fixtureURL.appendingPathComponent("link").path), 0)
        let (service, handle) = try await completedScan()
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let scanned = try XCTUnwrap(hierarchy.items.first { $0.displayName == "measured.bin" }?.record)

        let resolved = try LinuxMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        let root = resolved.directory.rootLease
        let adapter = LinuxMetadataAdapter()
        func restat(_ components: String...) -> SnapshotRestat {
            LinuxMetadataAdapter.restat(
                SnapshotChangePath(components: components.map { Array($0.utf8) }, displayPath: ""),
                root: root,
                rootPath: fixtureURL.path,
                adapter: adapter
            )
        }
        XCTAssertEqual(restat("measured.bin"), .present(
            kind: .regularFile, bytes: try XCTUnwrap(scanned.reportedBytes), sharedStorage: false))
        guard case .present(.directory, _, false) = restat() else {
            return XCTFail("root: \(restat())")
        }
        guard case .present(.regularFile, _, false) = restat("folder", "inner.bin") else {
            return XCTFail("nested: \(restat("folder", "inner.bin"))")
        }
        guard case .present(.symbolicLink, _, false) = restat("link") else {
            return XCTFail("link: \(restat("link"))")
        }
        XCTAssertEqual(restat("missing.bin"), .notFound)
        XCTAssertEqual(restat("missing", "below.bin"), .notFound)
        XCTAssertEqual(restat("measured.bin", "below"), .notFound)
        // A path through a link is not the scan's path.
        XCTAssertEqual(restat("link", "inner.bin"), .failed)

        XCTAssertEqual(link(file.path, fixtureURL.appendingPathComponent("alias.bin").path), 0)
        guard case .present(.regularFile, _, true) = restat("measured.bin") else {
            return XCTFail("linked: \(restat("measured.bin"))")
        }

        // A replaced root is gone, though a folder stands at its path.
        let moved = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent(fixtureURL.lastPathComponent + "-moved", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.moveItem(at: fixtureURL, to: moved)
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: false)
        XCTAssertEqual(restat(), .notFound)
    }

    // MARK: - Records and notices

    func testRecordsParseAndRejectTruncation() throws {
        var bytes: [UInt8] = []
        func append(_ descriptor: Int32, _ mask: UInt32, _ cookie: UInt32, _ name: [UInt8], padded: Int) {
            withUnsafeBytes(of: descriptor.littleEndian) { bytes += $0 }
            withUnsafeBytes(of: mask.littleEndian) { bytes += $0 }
            withUnsafeBytes(of: cookie.littleEndian) { bytes += $0 }
            withUnsafeBytes(of: UInt32(padded).littleEndian) { bytes += $0 }
            bytes += name + [UInt8](repeating: 0, count: padded - name.count)
        }
        append(3, UInt32(IN_CREATE), 0, Array("new.txt".utf8), padded: 16)
        append(1, UInt32(IN_DELETE_SELF), 0, [], padded: 0)
        append(4, UInt32(IN_MOVED_FROM), 7, [0xFF, 0x41], padded: 16)
        let records = bytes.withUnsafeBytes { LinuxWatchRecord.parse($0) }
        XCTAssertEqual(records, [
            LinuxWatchRecord(descriptor: 3, mask: UInt32(IN_CREATE), cookie: 0, name: Array("new.txt".utf8)),
            LinuxWatchRecord(descriptor: 1, mask: UInt32(IN_DELETE_SELF), cookie: 0, name: []),
            LinuxWatchRecord(descriptor: 4, mask: UInt32(IN_MOVED_FROM), cookie: 7, name: [0xFF, 0x41]),
        ])
        XCTAssertNil(Array(bytes.dropLast()).withUnsafeBytes { LinuxWatchRecord.parse($0) })
        XCTAssertNil(Array(bytes.prefix(10)).withUnsafeBytes { LinuxWatchRecord.parse($0) })
    }

    func testRecordsBecomeLocatedNotices() {
        func notices(_ mask: Int32, _ name: String, in directories: [[String]]) -> [SnapshotChangeNotice] {
            LinuxChangeNotices.notices(
                for: LinuxWatchRecord(descriptor: 1, mask: UInt32(mask), cookie: 0, name: Array(name.utf8)),
                directories: directories.map { $0.map { Array($0.utf8) } },
                displayRoot: "/data"
            )
        }
        func path(_ components: String...) -> SnapshotChangePath {
            LinuxChangeNotices.path(components.map { Array($0.utf8) }, displayRoot: "/data")
        }
        XCTAssertEqual(notices(IN_MODIFY, "f", in: [["a"]]), [.located(path("a", "f"), .changed)])
        XCTAssertEqual(notices(IN_CREATE, "f", in: [["a"]]), [
            .located(path("a", "f"), .created), .located(path("a"), .changed),
        ])
        XCTAssertEqual(notices(IN_MOVED_TO | IN_ISDIR, "d", in: [[]]), [
            .located(path("d"), .renamedTo), .located(path(), .changed),
        ])
        // One watch, two paths: a folder also reached through a followed link.
        XCTAssertEqual(notices(IN_DELETE, "f", in: [["t"], ["l"]]), [
            .located(path("t", "f"), .removed), .located(path("t"), .changed),
            .located(path("l", "f"), .removed), .located(path("l"), .changed),
        ])
        XCTAssertEqual(notices(IN_Q_OVERFLOW, "", in: []), [.unlocated(.overflow)])
        XCTAssertEqual(notices(IN_UNMOUNT, "", in: [["a"]]), [.unlocated(.watchFailed)])
        XCTAssertEqual(notices(IN_IGNORED, "", in: [["a"]]), [])
        XCTAssertEqual(notices(IN_DELETE_SELF, "", in: [[]]), [.located(path(), .removed)])
        XCTAssertEqual(notices(IN_MOVE_SELF, "", in: [[]]), [.located(path(), .renamedUnpaired)])
        // A watched folder's own move is reported by its parent.
        XCTAssertEqual(notices(IN_MOVE_SELF, "", in: [["a"]]), [])
        // The parent watch reports only the root's own name.
        func parent(_ mask: Int32, _ name: String) -> [SnapshotChangeNotice] {
            LinuxChangeNotices.parentNotices(
                for: LinuxWatchRecord(descriptor: 2, mask: UInt32(mask), cookie: 0, name: Array(name.utf8)),
                rootName: Array("data".utf8),
                displayRoot: "/data"
            )
        }
        XCTAssertEqual(parent(IN_DELETE | IN_ISDIR, "data"), [.located(path(), .removed)])
        XCTAssertEqual(parent(IN_MOVED_FROM | IN_ISDIR, "data"), [.located(path(), .renamedUnpaired)])
        XCTAssertEqual(parent(IN_DELETE, "sibling"), [])
        XCTAssertEqual(path("a", "b").displayPath, "/data/a/b")
        XCTAssertEqual(LinuxChangeNotices.path([Array("x".utf8)], displayRoot: "/").displayPath, "/x")
        XCTAssertEqual(LinuxChangeNotices.displayRoot("/data//"), "/data")
        XCTAssertEqual(LinuxChangeNotices.displayRoot("/"), "/")
        XCTAssertTrue(LinuxChangeNotices.addsDirectory(LinuxWatchRecord(
            descriptor: 1, mask: UInt32(IN_CREATE | IN_ISDIR), cookie: 0, name: [0x61])))
        XCTAssertFalse(LinuxChangeNotices.addsDirectory(LinuxWatchRecord(
            descriptor: 1, mask: UInt32(IN_CREATE), cookie: 0, name: [0x61])))
    }

    // MARK: - Injected watch failures

    func testAWatchCopiesAScannedPathsNamesOnceAndKeepsThem() {
        func node(_ name: String, in parent: LinuxRelativePath?) -> LinuxRelativePath {
            Array(name.utf8).withUnsafeBytes { LinuxRelativePath.make(parent: parent, name: $0) }
        }
        let folder = node("b", in: node("a", in: nil))
        let names = [Array("a".utf8), Array("b".utf8)]
        var paths = LinuxWatchPaths.scanned(folder)
        XCTAssertTrue(paths.contains(folder))
        XCTAssertTrue(paths.contains(names))
        let first = paths.names()
        XCTAssertEqual(first, [names])
        // Every later record reads the names the first one copied.
        let second = paths.names()
        XCTAssertEqual(second, [names])
        XCTAssertEqual(first.withUnsafeBufferPointer { $0.baseAddress }, second.withUnsafeBufferPointer { $0.baseAddress })
        XCTAssertEqual(
            first[0][1].withUnsafeBufferPointer { $0.baseAddress },
            second[0][1].withUnsafeBufferPointer { $0.baseAddress }
        )
        XCTAssertTrue(paths.contains(folder))
    }

    func testARecordBeforeMonitoringBuildsNoNoticeAndCopiesNoNames() async throws {
        // A record read before monitoring begins is the snapshot's baseline:
        // no notice is built for it, so its watch's names are not copied.
        // After presentation the first record copies them, for its notices.
        let sub = fixtureURL.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        let inotify = try InotifyPipe()
        let root = open(fixtureURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(root, 0)
        let subDescriptor = open(sub.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(subDescriptor, 0)
        defer { close(subDescriptor) }
        let identity = try LinuxMetadataAdapter().fileMetadata(descriptor: root).identity
        let monitor = LinuxInvalidationMonitor(
            root: LinuxRootLease(descriptor: root, identity: identity),
            rootPath: fixtureURL.path,
            inotify: inotify.calls
        )
        monitor.addWatch(descriptor: root, path: nil)
        monitor.addWatch(
            descriptor: subDescriptor,
            path: Array("sub".utf8).withUnsafeBytes { LinuxRelativePath.make(parent: nil, name: $0) }
        )
        let watches = inotify.folderWatches
        guard watches.count == 2 else { return XCTFail("expected the root's and sub's watches: \(watches)") }
        try inotify.send([record(watches[1], IN_CLOSE_WRITE, "before.bin")])
        monitor.beginMonitoring()
        XCTAssertEqual(monitor.namedWatchCount, 0)
        try inotify.send([record(watches[1], IN_CLOSE_WRITE, "after.bin")])
        let first = await withTaskGroup(of: [SnapshotChangeNotice]?.self) { group in
            group.addTask {
                for await batch in monitor.notices { return batch }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        XCTAssertEqual(first, [located(.changed, "sub", "after.bin")])
        XCTAssertEqual(monitor.namedWatchCount, 1)
    }

    func testAWatchRefusedPastTheLimitReportsIncompleteMonitoring() async throws {
        let refused = LinuxInotifyCalls(
            initialize: LinuxInotifyCalls.system.initialize,
            addWatch: { _, _, _ in errno = ENOSPC; return -1 }
        )
        let first = try await firstNotices(refused)
        XCTAssertEqual(first, [.unlocated(.watchFailed)])
    }

    func testAMissingInotifyInstanceReportsIncompleteMonitoring() async throws {
        let missing = LinuxInotifyCalls(
            initialize: { errno = EMFILE; return -1 },
            addWatch: LinuxInotifyCalls.system.addWatch
        )
        let first = try await firstNotices(missing)
        XCTAssertEqual(first, [.unlocated(.watchFailed)])
    }

    func testAScanAddsNoWatchAfterOneRefusedPastTheLimit() async throws {
        for index in 0 ..< 6 {
            try FileManager.default.createDirectory(
                at: fixtureURL.appendingPathComponent("d\(index)/inner", isDirectory: true),
                withIntermediateDirectories: true)
        }
        // The adds of the root's parent, the root and the first folder the
        // root's listing finds succeed; the next is refused.
        let limit = WatchLimit(allowing: 3)
        let attribution = LinuxScannerAttribution()
        let adapter = LinuxMetadataAdapter(scannerAttribution: attribution)
        var listed = 0
        // The monitor is released on return, which ends its notices after
        // those it has delivered.
        let notices = try { () throws -> AsyncStream<[SnapshotChangeNotice]> in
            let resolved = try adapter.resolveRoot(atPath: fixtureURL.path)
            let monitor = LinuxInvalidationMonitor(
                root: resolved.directory.rootLease,
                rootPath: fixtureURL.path,
                inotify: limit.calls
            )
            // As the scan does: the root is watched as it is resolved, and
            // every folder is listed with the monitor.
            resolved.directory.isWatched = monitor.addWatch(
                descriptor: resolved.directory.descriptor,
                path: nil
            )
            var pending = [resolved.directory]
            while let folder = pending.popLast() {
                let listing = try adapter.monitoredEnumeration(
                    folder,
                    linkPolicy: .doNotFollow,
                    mountPolicy: .stayInRootScope,
                    invalidationMonitor: monitor
                ) { $0 }
                listed += 1
                pending += listing.entries.compactMap(\.directory)
            }
            // Created before presentation; the root's watch reports it as
            // monitoring begins.
            try FileManager.default.createDirectory(
                at: fixtureURL.appendingPathComponent("late", isDirectory: true),
                withIntermediateDirectories: false)
            monitor.beginMonitoring()
            return monitor.notices
        }()
        var batches: [[SnapshotChangeNotice]] = []
        for await batch in notices { batches.append(batch) }
        XCTAssertEqual(listed, 13)
        XCTAssertEqual(limit.addCount, 4, "adds after the refused one: \(limit.addCount - 4)")
        // The adapter tried only the first folder's add and the refused one.
        XCTAssertEqual(attribution.snapshot().watchInstallCount, 2)
        XCTAssertEqual(batches, [[.unlocated(.watchFailed)]])
    }

    // MARK: - Injected listing failures

    func testAMovedInFolderThatCannotBeOpenedForListingIsReportedUnwatched() async throws {
        var listing = LinuxListingCalls.system
        listing.open = { _ in errno = EMFILE; return -1 }
        let batch = try await noticesAfterAFolderArrives(listing)
        XCTAssertTrue(batch.contains(located(.unwatchedDirectory, "arrived")), "\(batch)")
        XCTAssertFalse(batch.contains(located(.created, "arrived", "nested")), "\(batch)")
    }

    func testAMovedInFolderWhoseListingFailsPartWayIsReportedUnwatched() async throws {
        var listing = LinuxListingCalls.system
        // Every entry is read, then the stream's end is an error instead.
        listing.read = {
            let entry = readdir($0)
            if entry == nil { errno = EIO }
            return entry
        }
        let batch = try await noticesAfterAFolderArrives(listing)
        XCTAssertTrue(batch.contains(located(.unwatchedDirectory, "arrived")), "\(batch)")
        XCTAssertTrue(batch.contains(located(.unwatchedDirectory, "arrived", "nested")), "\(batch)")
        // What was read before the failure is still reported.
        XCTAssertTrue(batch.contains(located(.created, "arrived", "nested", "big.bin")), "\(batch)")
    }

    func testAMovedInEntryWhoseTypeCannotBeCheckedIsReportedUnwatched() async throws {
        var listing = LinuxListingCalls.system
        listing.read = Self.readWithoutEntryTypes
        listing.status = { _, _, _ in errno = EIO; return -1 }
        let batch = try await noticesAfterAFolderArrives(listing)
        XCTAssertTrue(batch.contains(located(.unwatchedDirectory, "arrived")), "\(batch)")
        // The entry is reported; whether it is a folder to follow is unknown.
        XCTAssertTrue(batch.contains(located(.created, "arrived", "nested")), "\(batch)")
        XCTAssertFalse(batch.contains(located(.created, "arrived", "nested", "big.bin")), "\(batch)")
    }

    func testAMovedInFolderWithoutEntryTypesIsListedThroughItsTypeChecks() async throws {
        var listing = LinuxListingCalls.system
        listing.read = Self.readWithoutEntryTypes
        let batch = try await noticesAfterAFolderArrives(listing)
        XCTAssertTrue(batch.contains(located(.created, "arrived", "nested", "big.bin")), "\(batch)")
        XCTAssertTrue(batch.contains(located(.created, "arrived", "file.bin")), "\(batch)")
        XCTAssertFalse(batch.contains { notice in
            if case .located(_, .unwatchedDirectory) = notice { return true }
            return false
        }, "\(batch)")
    }

    func testAListingFailureBeforePresentationReportsIncompleteMonitoring() async throws {
        var listing = LinuxListingCalls.system
        listing.open = { _ in errno = EMFILE; return -1 }
        let late = fixtureURL.appendingPathComponent("late", isDirectory: true)
        let first = try await firstNotices(.system, listing: listing, before: {
            try FileManager.default.createDirectory(at: late, withIntermediateDirectories: false)
        })
        XCTAssertEqual(first, [.unlocated(.watchFailed)])
    }

    // MARK: - Watches of folders moved out of the root

    func testFoldersMovedOutOfTheRootGiveUpTheirWatches() async throws {
        let outside = try makeOutsideFolder()
        defer { try? FileManager.default.removeItem(at: outside) }
        let ledger = WatchLedger()
        let count = 16
        var baseline = 0
        let seen = try await firstNotices(ledger.calls, through: located(.created, "marker.bin"), after: {
            XCTAssertEqual(ledger.liveCount, baseline + 2 * count)
            for index in 0 ..< count {
                let moved = outside.appendingPathComponent("d\(index)", isDirectory: true)
                try FileManager.default.moveItem(at: fixtureURL.appendingPathComponent("d\(index)"), to: moved)
                try Data(count: 10).write(to: moved.appendingPathComponent("inner/outside.bin"))
            }
            try Data(count: 10).write(to: fixtureURL.appendingPathComponent("marker.bin"))
        }, before: {
            baseline = ledger.liveCount
            for index in 0 ..< count {
                try FileManager.default.createDirectory(
                    at: fixtureURL.appendingPathComponent("d\(index)/inner", isDirectory: true),
                    withIntermediateDirectories: true)
            }
        })
        let notices = try XCTUnwrap(seen)
        XCTAssertTrue(notices.contains(located(.created, "marker.bin")), "\(notices)")
        XCTAssertFalse(notices.contains(where: Self.isUnlocated), "\(notices)")
        // The marker's batch is delivered after the queue that held the moves
        // drained, by when every moved-out folder's watch is gone, so the
        // kernel queues nothing for what happens in them outside the root.
        XCTAssertEqual(ledger.removalCount, 2 * count)
        XCTAssertEqual(ledger.liveCount, baseline)
        XCTAssertFalse(notices.contains { notice in
            if case let .located(path, _) = notice { return path.displayPath.hasSuffix("outside.bin") }
            return false
        }, "\(notices)")
    }

    func testMovesWithinTheRootStayCoveredWhileAMovedOutFolderIsRetired() async throws {
        let outside = try makeOutsideFolder()
        defer { try? FileManager.default.removeItem(at: outside) }
        // The monitor waits at the watch of `gate` while the moves are made,
        // so it reads all of them before the queue next drains.
        let ledger = WatchLedger(gate: "gate")
        var baseline = 0
        func folder(_ name: String) -> URL { fixtureURL.appendingPathComponent(name, isDirectory: true) }
        let seen = try await firstNotices(ledger.calls, through: located(.created, "marker.bin"), after: {
            XCTAssertEqual(ledger.liveCount, baseline + 4)
            try FileManager.default.createDirectory(at: folder("gate"), withIntermediateDirectories: false)
            guard ledger.waitAtGate() else {
                ledger.openGate()
                return XCTFail("the monitor never reached the watch of gate")
            }
            do {
                defer { ledger.openGate() }
                try FileManager.default.moveItem(at: folder("leaving"), to: outside.appendingPathComponent("leaving"))
                // Out of the root and straight back in under another name.
                try FileManager.default.moveItem(
                    at: folder("bouncing"), to: outside.appendingPathComponent("bouncing"))
                try FileManager.default.moveItem(at: outside.appendingPathComponent("bouncing"), to: folder("returned"))
                try FileManager.default.moveItem(at: folder("kept"), to: folder("kept-2026"))
            }
            try Data(count: 10).write(to: folder("kept-2026").appendingPathComponent("inner/new.bin"))
            try Data(count: 10).write(to: folder("returned").appendingPathComponent("new.bin"))
            try Data(count: 10).write(to: fixtureURL.appendingPathComponent("marker.bin"))
        }, before: {
            baseline = ledger.liveCount
            for name in ["leaving", "bouncing", "kept/inner"] {
                try FileManager.default.createDirectory(at: folder(name), withIntermediateDirectories: true)
            }
        })
        let notices = try XCTUnwrap(seen)
        XCTAssertTrue(notices.contains(located(.created, "kept-2026", "inner", "new.bin")), "\(notices)")
        XCTAssertTrue(notices.contains(located(.created, "returned", "new.bin")), "\(notices)")
        XCTAssertFalse(notices.contains(where: Self.isUnlocated), "\(notices)")
        // Only the folder that stayed outside gave up its watch; the one
        // that came back and the renamed ones kept theirs. `gate` added one.
        XCTAssertEqual(ledger.removalCount, 1)
        XCTAssertEqual(ledger.liveCount, baseline + 4)
    }

    func testARecordForARetiredWatchDoesNotEndMonitoring() async throws {
        let notices = try await noticesAfterSubLeaves(InotifyPipe()) { _, sub in
            // An event that races the removal can be queued after the
            // watch's IN_IGNORED, which drops the monitor's entry for it.
            [record(sub, IN_IGNORED), record(sub, IN_MODIFY, "late.bin")]
        }
        XCTAssertTrue(notices.contains(located(.created, "marker.bin")), "\(notices)")
        XCTAssertFalse(notices.contains(where: Self.isUnlocated), "\(notices)")
    }

    func testARecordForAWatchNeverAddedStillEndsMonitoring() async throws {
        let inotify = try InotifyPipe()
        let first = try await firstNotices(inotify.calls) {
            try inotify.send([record(99, IN_MODIFY, "stray.bin")])
        }
        XCTAssertEqual(first, [.unlocated(.unspecified)])
    }

    func testARefusedWatchRemovalEndsMonitoringUnlessTheWatchIsAlreadyGone() async throws {
        // EINVAL: the kernel has removed the watch itself, as when its folder
        // is deleted outside the root.
        let gone = try await noticesAfterSubLeaves(InotifyPipe(removalError: EINVAL))
        XCTAssertTrue(gone.contains(located(.created, "marker.bin")), "\(gone)")
        XCTAssertFalse(gone.contains(where: Self.isUnlocated), "\(gone)")
        let refused = try await noticesAfterSubLeaves(InotifyPipe(removalError: EBADF))
        XCTAssertEqual(refused.last, .unlocated(.watchFailed), "\(refused)")
    }

    // MARK: - Beneath-root opens without openat2

    func testTheWalkWithoutOpenat2StaysOnTheRootsMount() throws {
        try makeMountedFixture(under: fixtureURL)
        let root = open(fixtureURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(root, 0)
        defer { close(root) }
        typealias Lookup = @convention(c) (Int32, UnsafeMutablePointer<UInt64>?) -> Int32
        /// The walk's descriptor, closed, or the code it failed with.
        func walk(_ path: String, _ lookup: Lookup) -> Int32 {
            let descriptor = du_linux_walk_directory_beneath(root, path, lookup)
            let code = errno
            guard descriptor >= 0 else { return code }
            close(descriptor)
            return 0
        }
        // The host's own lookup places the fixture's folders on one mount.
        XCTAssertEqual(walk("plain/inner", du_linux_mount_id), 0)
        XCTAssertEqual(walk("mounted/inner", du_linux_mount_id), 0)
        XCTAssertEqual(walk("missing/inner", du_linux_mount_id), ENOENT)
        XCTAssertEqual(walk("plain/inner", mountedFolderLookup), 0)
        XCTAssertEqual(walk("mounted", mountedFolderLookup), EXDEV)
        XCTAssertEqual(walk("mounted/inner", mountedFolderLookup), EXDEV)
        // A mount that cannot be read is refused, not reported as missing.
        XCTAssertEqual(walk("plain", { _, _ in errno = ENOENT; return -1 }), EXDEV)
    }

    func testRestatWithoutOpenat2DoesNotMeasureThroughAnotherMount() throws {
        try makeMountedFixture(under: fixtureURL)
        let resolved = try LinuxMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        let adapter = LinuxMetadataAdapter()
        func restat(_ components: String...) -> SnapshotRestat {
            LinuxMetadataAdapter.restat(
                SnapshotChangePath(components: components.map { Array($0.utf8) }, displayPath: ""),
                root: resolved.directory.rootLease,
                rootPath: fixtureURL.path,
                adapter: adapter,
                beneathOpen: Self.walkAcrossAMount
            )
        }
        guard case .present(.regularFile, _, false) = restat("plain", "inner", "file.bin") else {
            return XCTFail("same mount: \(restat("plain", "inner", "file.bin"))")
        }
        XCTAssertEqual(restat("mounted", "file.bin"), .failed)
        XCTAssertEqual(restat("mounted", "inner", "file.bin"), .failed)
    }

    func testAFolderOnAnotherMountIsNotWatchedWithoutOpenat2() async throws {
        let staged = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent(fixtureURL.lastPathComponent + "-staged", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staged) }
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        try makeMountedFixture(under: staged)
        let arrived = fixtureURL.appendingPathComponent("arrived", isDirectory: true)
        let first = try await firstNotices(.system, beneathOpen: Self.walkAcrossAMount) {
            try FileManager.default.moveItem(at: staged, to: arrived)
        }
        let batch = try XCTUnwrap(first)
        func notice(_ kind: SnapshotChangeKind, _ components: String...) -> SnapshotChangeNotice {
            .located(
                LinuxChangeNotices.path(components.map { Array($0.utf8) }, displayRoot: fixtureURL.path),
                kind
            )
        }
        // The folder on the root's mount is listed; the other is reported
        // unwatched and nothing inside it is listed.
        XCTAssertTrue(batch.contains(notice(.created, "arrived", "plain", "inner")), "\(batch)")
        XCTAssertTrue(batch.contains(notice(.unwatchedDirectory, "arrived", "mounted")), "\(batch)")
        XCTAssertFalse(batch.contains(notice(.created, "arrived", "mounted", "inner")), "\(batch)")
        XCTAssertFalse(batch.contains(notice(.created, "arrived", "mounted", "file.bin")), "\(batch)")
    }

    // MARK: - Helpers

    /// The beneath-root open made where `openat2` is unavailable, with
    /// `mounted` folders on another mount.
    private static let walkAcrossAMount = LinuxBeneathOpen(open: {
        du_linux_walk_directory_beneath($0, $1, mountedFolderLookup)
    })

    /// `plain/inner/file.bin`, `mounted/file.bin` and `mounted/inner/file.bin`.
    private func makeMountedFixture(under folder: URL) throws {
        for name in ["plain/inner", "mounted/inner"] {
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
        }
        for name in ["plain/inner/file.bin", "mounted/file.bin", "mounted/inner/file.bin"] {
            try Data(count: 10).write(to: folder.appendingPathComponent(name))
        }
    }

    /// Reads entries as a filesystem that reports no entry types does.
    private static let readWithoutEntryTypes: @Sendable (OpaquePointer) -> UnsafeMutablePointer<dirent>? = {
        let entry = readdir($0)
        entry?.pointee.d_type = UInt8(DT_UNKNOWN)
        return entry
    }

    /// The first batch after a folder holding `nested/big.bin` and `file.bin`
    /// is moved into the monitored fixture root as `arrived`.
    private func noticesAfterAFolderArrives(_ listing: LinuxListingCalls) async throws -> [SnapshotChangeNotice] {
        let staged = try makeOutsideFolder()
        defer { try? FileManager.default.removeItem(at: staged) }
        try FileManager.default.createDirectory(
            at: staged.appendingPathComponent("nested", isDirectory: true), withIntermediateDirectories: false)
        try Data(count: 10).write(to: staged.appendingPathComponent("nested/big.bin"))
        try Data(count: 10).write(to: staged.appendingPathComponent("file.bin"))
        let first = try await firstNotices(.system, listing: listing, after: {
            try FileManager.default.moveItem(at: staged, to: fixtureURL.appendingPathComponent("arrived"))
        })
        return try XCTUnwrap(first)
    }

    /// An empty folder beside the fixture root, outside what is monitored.
    private func makeOutsideFolder() throws -> URL {
        let outside = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent(fixtureURL.lastPathComponent + "-outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        return outside
    }

    private func located(_ kind: SnapshotChangeKind, _ components: String...) -> SnapshotChangeNotice {
        .located(LinuxChangeNotices.path(components.map { Array($0.utf8) }, displayRoot: fixtureURL.path), kind)
    }

    private func record(_ watch: Int32, _ mask: Int32, cookie: UInt32 = 0, _ name: String = "") -> LinuxWatchRecord {
        LinuxWatchRecord(descriptor: watch, mask: UInt32(mask), cookie: cookie, name: Array(name.utf8))
    }

    private static func isUnlocated(_ notice: SnapshotChangeNotice) -> Bool {
        if case .unlocated = notice { return true }
        return false
    }

    /// Every batch through the creation of `marker.bin`, or through the end
    /// of monitoring, from a monitor reading `inotify`'s records: the folder
    /// `sub` is created and watched before presentation and moved out of the
    /// root after it; once its watch is removed, the records `afterRemoval`
    /// makes from the root's and `sub`'s watches are queued before the
    /// marker's.
    private func noticesAfterSubLeaves(
        _ inotify: InotifyPipe,
        afterRemoval: (_ root: Int32, _ sub: Int32) -> [LinuxWatchRecord] = { _, _ in [] }
    ) async throws -> [SnapshotChangeNotice] {
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
        let seen = try await firstNotices(inotify.calls, through: located(.created, "marker.bin"), after: {
            let watches = inotify.folderWatches
            guard watches.count == 2 else { return XCTFail("expected the root's and sub's watches: \(watches)") }
            try inotify.send([record(watches[0], IN_MOVED_FROM | IN_ISDIR, cookie: 7, "sub")])
            guard inotify.waitForRemoval() else { return XCTFail("the watch of sub was never removed") }
            XCTAssertEqual(inotify.removedWatches, [watches[1]])
            try inotify.send(afterRemoval(watches[0], watches[1]) + [record(watches[0], IN_CREATE, "marker.bin")])
        }, before: {
            let watches = inotify.folderWatches
            guard watches.count == 1 else { return XCTFail("expected the root's watch alone: \(watches)") }
            try inotify.send([record(watches[0], IN_CREATE | IN_ISDIR, "sub")])
        })
        return try XCTUnwrap(seen)
    }

    /// The first batch from a monitor on the fixture root that makes these
    /// calls, once monitoring begins and `change` is made, or with `awaited`
    /// every batch up to the one holding that notice or ending monitoring;
    /// nil after five seconds without it. `preparation` runs once the root
    /// is watched, before monitoring begins; it is declared last so that a
    /// trailing closure is `change`.
    private func firstNotices(
        _ inotify: LinuxInotifyCalls,
        beneathOpen: LinuxBeneathOpen = .system,
        listing: LinuxListingCalls = .system,
        through awaited: SnapshotChangeNotice? = nil,
        after change: () throws -> Void = {},
        before preparation: () throws -> Void = {}
    ) async throws -> [SnapshotChangeNotice]? {
        let descriptor = open(fixtureURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        let identity = try LinuxMetadataAdapter().fileMetadata(descriptor: descriptor).identity
        let monitor = LinuxInvalidationMonitor(
            root: LinuxRootLease(descriptor: descriptor, identity: identity),
            rootPath: fixtureURL.path,
            inotify: inotify,
            beneathOpen: beneathOpen,
            listing: listing
        )
        monitor.addWatch(descriptor: descriptor, path: nil)
        try preparation()
        monitor.beginMonitoring()
        try change()
        return await withTaskGroup(of: [SnapshotChangeNotice]?.self) { group in
            group.addTask {
                var seen: [SnapshotChangeNotice] = []
                for await batch in monitor.notices {
                    seen += batch
                    // Monitoring ends at its first unlocated notice.
                    let ended = batch.contains { notice in
                        if case .unlocated = notice { return true }
                        return false
                    }
                    guard let awaited, !seen.contains(awaited), !ended else { return seen }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func completedScan(
        linkPolicy: LinkPolicy = .doNotFollow
    ) async throws -> (ScanService, ScanHandle) {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: LinuxMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
            linkPolicy: linkPolicy,
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case .failed = event { break }
        }
        XCTAssertTrue(finished)
        return (service, handle)
    }

    /// The invalidation's cause, or nil after five seconds without one.
    private func waitForInvalidation(_ handle: ScanHandle) async -> SnapshotStaleCause? {
        await withTaskGroup(of: SnapshotStaleCause?.self) { group in
            group.addTask {
                for await event in handle.events {
                    if case let .snapshotInvalidated(value) = event { return value.cause }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// An 8 MiB file, so incidental allocation changes stay below the visible
    /// threshold and only the change under test can stale the snapshot.
    private func anchor(bytes: Int = 8_388_608) throws {
        try Data(count: bytes).write(to: fixtureURL.appendingPathComponent("anchor.bin"))
    }

    /// The display path the Linux watch reports beneath the fixture root.
    private func display(_ components: String...) -> String {
        LinuxChangeNotices.path(components.map { Array($0.utf8) }, displayRoot: fixtureURL.path).displayPath
    }
}

/// A mount lookup that places a folder named `mounted`, and every folder
/// inside one, on a second mount.
private func mountedFolderLookup(_ descriptor: Int32, _ mount: UnsafeMutablePointer<UInt64>?) -> Int32 {
    var path = [CChar](repeating: 0, count: Int(PATH_MAX))
    let count = readlink("/proc/self/fd/\(descriptor)", &path, path.count)
    guard count >= 0 else { return -1 }
    let name = "mounted".utf8.map { CChar(bitPattern: $0) }
    mount?.pointee = path[..<count].split(separator: 47).contains { $0.elementsEqual(name) } ? 2 : 1
    return 0
}

/// The system's inotify calls, counting the watches a monitor holds. With a
/// gate, the monitor's add of the watch for a folder of that name waits
/// until the test opens the gate.
private final class WatchLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var live: Set<Int32> = []
    private var removals = 0
    private let gate: String?
    private let reached = DispatchSemaphore(value: 0)
    private let opened = DispatchSemaphore(value: 0)

    init(gate: String? = nil) {
        self.gate = gate
    }

    var liveCount: Int { lock.withLock { live.count } }
    var removalCount: Int { lock.withLock { removals } }

    var calls: LinuxInotifyCalls {
        LinuxInotifyCalls(
            initialize: LinuxInotifyCalls.system.initialize,
            addWatch: { [self] descriptor, path, mask in
                if let gate, WatchLedger.target(of: String(cString: path)).hasSuffix("/" + gate) {
                    reached.signal()
                    // simplified: a test that never opens the gate releases it after 30 seconds.
                    _ = opened.wait(timeout: .now() + 30)
                }
                let watch = LinuxInotifyCalls.system.addWatch(descriptor, path, mask)
                if watch >= 0 { lock.withLock { _ = live.insert(watch) } }
                return watch
            },
            removeWatch: { [self] descriptor, watch in
                let result = LinuxInotifyCalls.system.removeWatch(descriptor, watch)
                if result == 0 {
                    lock.withLock {
                        _ = live.remove(watch)
                        removals += 1
                    }
                }
                return result
            }
        )
    }

    /// Whether the monitor reached the gated watch within 30 seconds.
    func waitAtGate() -> Bool {
        reached.wait(timeout: .now() + 30) == .success
    }

    func openGate() {
        opened.signal()
    }

    /// The folder a `/proc/self/fd` path names, or the path itself.
    private static func target(of path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlink(path, &buffer, buffer.count)
        guard count > 0 else { return path }
        return String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// The system's inotify calls for the first `allowing` adds; every later add
/// is refused as at the user's watch limit.
private final class WatchLimit: @unchecked Sendable {
    private let lock = NSLock()
    private let allowing: Int
    private var adds = 0

    init(allowing: Int) {
        self.allowing = allowing
    }

    /// Every add made, refused ones included.
    var addCount: Int { lock.withLock { adds } }

    var calls: LinuxInotifyCalls {
        LinuxInotifyCalls(
            initialize: LinuxInotifyCalls.system.initialize,
            addWatch: { [self] descriptor, path, mask in
                let allowed = lock.withLock { () -> Bool in
                    adds += 1
                    return adds <= allowing
                }
                guard allowed else {
                    errno = ENOSPC
                    return -1
                }
                return LinuxInotifyCalls.system.addWatch(descriptor, path, mask)
            }
        )
    }
}

/// A pipe read in place of an inotify instance: the test writes the records
/// the monitor reads, and the watches are numbers handed out in order, which
/// removal takes back, refusing it with `removalError` when one is given.
private final class InotifyPipe: @unchecked Sendable {
    struct Failure: Error {
        let call: String
        let code: Int32
    }

    private let readEnd: Int32
    private let writeEnd: Int32
    private let removalError: Int32?
    private let lock = NSLock()
    private var added: [String] = []
    private var removed: [Int32] = []
    private let removal = DispatchSemaphore(value: 0)

    init(removalError: Int32? = nil) throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw Failure(call: "pipe", code: errno) }
        // simplified: Swift's Glibc does not declare pipe2, so the ends get
        // close-on-exec just after they are made; a child process started in
        // between would inherit them. Upgrade path: pipe2 through a C shim.
        guard fcntl(ends[0], F_SETFL, O_NONBLOCK) == 0,
              fcntl(ends[0], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(ends[1], F_SETFD, FD_CLOEXEC) == 0 else {
            let code = errno
            close(ends[0])
            close(ends[1])
            throw Failure(call: "fcntl", code: code)
        }
        readEnd = ends[0]
        writeEnd = ends[1]
        self.removalError = removalError
    }

    deinit {
        // The read end is the monitor's, closed when its read source is.
        close(writeEnd)
    }

    var calls: LinuxInotifyCalls {
        LinuxInotifyCalls(
            initialize: { [readEnd] in readEnd },
            addWatch: { [self] _, path, _ in
                lock.withLock { () -> Int32 in
                    added.append(String(cString: path))
                    return Int32(added.count)
                }
            },
            removeWatch: { [self] _, watch in
                lock.withLock { removed.append(watch) }
                removal.signal()
                guard let removalError else { return 0 }
                errno = removalError
                return -1
            }
        )
    }

    /// The watches of folders the monitor opened, in the order it added
    /// them; the root's parent is watched by its path.
    var folderWatches: [Int32] {
        lock.withLock { added.indices.filter { added[$0].hasPrefix("/proc/self/fd/") }.map { Int32($0 + 1) } }
    }

    var removedWatches: [Int32] { lock.withLock { removed } }

    /// Whether the monitor removed a watch within 30 seconds.
    func waitForRemoval() -> Bool {
        removal.wait(timeout: .now() + 30) == .success
    }

    /// Queues the records in the kernel's layout: a 16-byte header, then
    /// the name padded with zeros.
    func send(_ records: [LinuxWatchRecord]) throws {
        var bytes: [UInt8] = []
        for record in records {
            let padded = record.name.isEmpty ? 0 : (record.name.count / 16 + 1) * 16
            withUnsafeBytes(of: record.descriptor) { bytes += $0 }
            withUnsafeBytes(of: record.mask) { bytes += $0 }
            withUnsafeBytes(of: record.cookie) { bytes += $0 }
            withUnsafeBytes(of: UInt32(padded)) { bytes += $0 }
            bytes += record.name + [UInt8](repeating: 0, count: padded - record.name.count)
        }
        let written = bytes.withUnsafeBytes { write(writeEnd, $0.baseAddress, $0.count) }
        guard written == bytes.count else { throw Failure(call: "write", code: errno) }
    }
}
