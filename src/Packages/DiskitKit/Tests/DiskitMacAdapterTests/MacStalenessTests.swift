import CoreServices
import Darwin
@testable import DiskitScanner
import Foundation
@testable import DiskitMacAdapter
import XCTest

/// The size-relevant rule through the real FSEvents watch.
final class MacStalenessTests: XCTestCase {
    private var fixtureURL: URL!

    override func setUpWithError() throws {
        fixtureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskitMacStalenessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let fixtureURL {
            for name in ["sealed", "locked", "outside-sealed"] {
                _ = chmod(fixtureURL.appendingPathComponent(name).path, 0o700)
            }
            _ = chmod(fixtureURL.path + "-sealed", 0o700)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: fixtureURL.path + "-sealed"))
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
        try await Task.sleep(for: .milliseconds(600))
        let beforePresentation = try await service.summary(handle.id).state
        XCTAssertEqual(beforePresentation, .completed)

        await service.snapshotDidBecomeVisible(handle.id)
        try await Task.sleep(for: .milliseconds(600))
        let atPresentation = try await service.summary(handle.id).state
        XCTAssertEqual(atPresentation, .completed)

        try Data(count: 2_097_152).write(to: file)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("mutable.bin")))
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
            _ = setxattr(small.path, "com.example.diskit", [UInt8(round)], 1, 0, 0)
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
        // Foundation's own atomic write.
        try Data(count: 30).write(to: file, options: .atomic)
        try FileManager.default.moveItem(at: file, to: fixtureURL.appendingPathComponent("report-old.txt"))
        try await Task.sleep(for: .seconds(1))
        let state = try await service.summary(handle.id).state
        XCTAssertEqual(state, .completed)
        try Data(count: 1_048_576).write(to: fixtureURL.appendingPathComponent("visible.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("visible.bin")))
    }

    func testNewFoldersAreFollowed() async throws {
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        let deep = fixtureURL.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data(count: 1_048_576).write(to: deep.appendingPathComponent("big.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("a", "b", "c", "big.bin")))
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
        // The recursive watch reports the folder's later changes at its new path.
        try Data(count: 1_048_576).write(to: renamed.appendingPathComponent("raw/new.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .sizeChanged(path: display("photos-2026", "raw", "new.bin")))
    }

    func testAFolderMovedIntoPlaceIsCounted() async throws {
        let small = sibling("small")
        let large = sibling("large")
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

    func testAFolderSwapStaysCurrent() async throws {
        // A cache rebuilt beside the shown folder and renamed into place.
        let store = fixtureURL.appendingPathComponent("safebrowsing", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: false)
        for index in 0 ..< 8 { try Data(count: 1_000).write(to: store.appendingPathComponent("list\(index).vlpset")) }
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
            return XCTFail("expected a shared-storage fallback")
        }
    }

    func testANewCloneFallsBackToStale() async throws {
        let owner = fixtureURL.appendingPathComponent("owner.bin")
        try Data(repeating: 7, count: 16_777_216).write(to: owner)
        try anchor()
        let (service, handle) = try await completedScan()
        try XCTSkipUnless(try changeRoot().cloneMappingSupported, "the fixture volume cannot report clones")
        await service.snapshotDidBecomeVisible(handle.id)
        XCTAssertEqual(copyfile(owner.path, fixtureURL.appendingPathComponent("clone.bin").path, nil,
                                copyfile_flags_t(COPYFILE_CLONE_FORCE)), 0)
        guard case .uncertainChange(_, .sharedStorage) = await waitForInvalidation(handle) else {
            return XCTFail("expected a shared-storage fallback")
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
        // Below the visible threshold at its real path; FSEvents reports only
        // that path, and the monitor adds the followed one, which cannot be
        // measured.
        try Data(count: 20).write(to: target.appendingPathComponent("nested.bin"))
        let cause = await waitForInvalidation(handle)
        XCTAssertTrue(
            cause == .uncertainChange(path: display("inside-link"), .incompleteEntry)
                || cause == .uncertainChange(path: display("inside-link", "nested.bin"), .incompleteEntry),
            "cause: \(String(describing: cause))"
        )
    }

    func testAChangeBeneathAnUnreadableFolderIsIncomplete() async throws {
        try XCTSkipIf(geteuid() == 0, "root can read an unreadable folder")
        let locked = fixtureURL.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try Data(count: 10).write(to: locked.appendingPathComponent("inner.bin"))
        XCTAssertEqual(chmod(locked.path, 0), 0)
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        XCTAssertEqual(chmod(locked.path, 0o700), 0)
        try Data(count: 20).write(to: locked.appendingPathComponent("inner.bin"))
        let cause = await waitForInvalidation(handle)
        guard case .uncertainChange(_, .incompleteEntry) = cause else {
            return XCTFail("cause: \(String(describing: cause))")
        }
    }

    func testAFolderThatBecomesUnreadableFallsBackToStale() async throws {
        try XCTSkipIf(geteuid() == 0, "root can read an unreadable folder")
        let sealed = fixtureURL.appendingPathComponent("sealed", isDirectory: true)
        try FileManager.default.createDirectory(at: sealed, withIntermediateDirectories: false)
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        // FSEvents does not report the write once the folder is sealed; only
        // the folder's own change arrives, and it can no longer be followed.
        try Data(count: 10).write(to: sealed.appendingPathComponent("inner.bin"))
        XCTAssertEqual(chmod(sealed.path, 0), 0)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .uncertainChange(path: display("sealed"), .restatFailed))
    }

    func testAnUnreadableFolderMovedIntoPlaceFallsBackToStale() async throws {
        try XCTSkipIf(geteuid() == 0, "root can read an unreadable folder")
        let outside = URL(fileURLWithPath: fixtureURL.path + "-sealed", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data(count: 10).write(to: outside.appendingPathComponent("inner.bin"))
        // Moving a folder to another parent needs write access to it.
        XCTAssertEqual(chmod(outside.path, 0o300), 0)
        try anchor()
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        XCTAssertEqual(rename(outside.path, fixtureURL.appendingPathComponent("sealed").path), 0)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .uncertainChange(path: display("sealed"), .unwatchedDirectory))
    }

    // MARK: - Moved-in listing faults

    func testAMovedInListingThatFailsAtOnceFallsBackToStale() async throws {
        let cause = try await causeAfterMovingIn(["nested/big.bin": 1_048_576], listing: MacListingCalls(
            readdir: { _ in
                errno = EIO
                return nil
            }
        ))
        XCTAssertEqual(cause, .uncertainChange(path: display("arrived"), .unwatchedDirectory))
    }

    func testAMovedInListingThatFailsPartWayFallsBackToStale() async throws {
        // The read fails once one entry has been listed. Were none listed, it
        // would never fail and the small files would leave the result current.
        var listed = false
        let cause = try await causeAfterMovingIn(["a": 10, "b": 10, "c": 10], listing: MacListingCalls(
            readdir: { stream in
                if listed {
                    errno = EIO
                    return nil
                }
                let entry = Darwin.readdir(stream)
                if let entry, entry.pointee.d_name.0 != 46 { listed = true }
                return entry
            }
        ))
        XCTAssertEqual(cause, .uncertainChange(path: display("arrived"), .unwatchedDirectory))
    }

    func testAMovedInFolderWhoseStatusFailsFallsBackToStale() async throws {
        let cause = try await causeAfterMovingIn(["nested/big.bin": 1_048_576], listing: MacListingCalls(
            fstat: { _, _ in
                errno = EIO
                return -1
            }
        ))
        XCTAssertEqual(cause, .uncertainChange(path: display("arrived"), .unwatchedDirectory))
    }

    func testAMovedInListingThatCannotReopenTheRootFallsBackToStale() async throws {
        let cause = try await causeAfterMovingIn(["nested/big.bin": 1_048_576], listing: MacListingCalls(
            openRoot: { _ in
                errno = EMFILE
                return nil
            }
        ))
        XCTAssertEqual(cause, .uncertainChange(path: display("arrived"), .unwatchedDirectory))
    }

    func testMovedInEntriesOfUnreportedKindAreListed() async throws {
        let cause = try await causeAfterMovingIn(["nested/big.bin": 1_048_576], listing: MacListingCalls(
            readdir: { stream in
                let entry = Darwin.readdir(stream)
                entry?.pointee.d_type = UInt8(DT_UNKNOWN)
                return entry
            }
        ))
        XCTAssertEqual(cause, .sizeChanged(path: display("arrived", "nested", "big.bin")))
    }

    func testRenamingTheRootInvalidates() async throws {
        let renamed = sibling("renamed")
        defer { try? FileManager.default.removeItem(at: renamed) }
        try Data([1]).write(to: fixtureURL.appendingPathComponent("file"))
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: fixtureURL, to: renamed)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .rootChanged(path: display()))
    }

    func testRemovingTheRootInvalidates() async throws {
        let (service, handle) = try await completedScan()
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.removeItem(at: fixtureURL)
        let cause = await waitForInvalidation(handle)
        XCTAssertEqual(cause, .rootChanged(path: display()))
    }

    func testAWatchThatCannotStartReportsWatchFailure() async throws {
        let monitor = FSEventsInvalidationMonitor(root: try changeRoot(), start: { _ in false })
        monitor.beginMonitoring()
        var iterator = monitor.notices.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, [.unlocated(.watchFailed)])
    }

    // MARK: - Re-stat

    func testRestatMeasuresAsTheScan() async throws {
        let file = fixtureURL.appendingPathComponent("measured.bin")
        try Data(repeating: 3, count: 70_000).write(to: file)
        let folder = fixtureURL.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(count: 10).write(to: folder.appendingPathComponent("inner.bin"))
        XCTAssertEqual(symlink("folder", fixtureURL.appendingPathComponent("link").path), 0)
        let (service, handle) = try await completedScan()
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        func scanned(_ name: String) -> UInt64? {
            hierarchy.items.first { $0.displayName == name }?.record.reportedBytes
        }
        let root = try changeRoot()
        let adapter = MacMetadataAdapter()
        func restat(_ components: String...) -> SnapshotRestat {
            MacMetadataAdapter.restat(
                SnapshotChangePath(components: components.map { Array($0.utf8) }, displayPath: ""),
                root: root,
                adapter: adapter
            )
        }
        XCTAssertEqual(restat("measured.bin"), .present(
            kind: .regularFile, bytes: try XCTUnwrap(scanned("measured.bin")), sharedStorage: false))
        XCTAssertEqual(restat("folder"), .present(
            kind: .directory, bytes: try XCTUnwrap(scanned("folder")), sharedStorage: false))
        guard case .present(.directory, _, false) = restat() else {
            return XCTFail("root: \(restat())")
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
        let moved = sibling("moved")
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.moveItem(at: fixtureURL, to: moved)
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: false)
        XCTAssertEqual(restat(), .notFound)
        XCTAssertEqual(restat("measured.bin"), .notFound)
    }

    // MARK: - Records and notices

    func testRecordsBecomeLocatedNotices() {
        let prefixes = [Array("/var/x/root".utf8), Array("/private/var/x/root".utf8)]
        func notices(_ path: String, _ flags: Int) -> (notices: [SnapshotChangeNotice], movedFolder: [[UInt8]]?) {
            MacChangeNotices.notices(
                for: MacFSEvent(path: Array(path.utf8), flags: UInt32(flags)),
                prefixes: prefixes,
                displayRoot: "/var/x/root"
            )
        }
        func path(_ components: String...) -> SnapshotChangePath {
            MacChangeNotices.path(components.map { Array($0.utf8) }, displayRoot: "/var/x/root")
        }
        let file = kFSEventStreamEventFlagItemIsFile
        let directory = kFSEventStreamEventFlagItemIsDir

        // Real paths map to the displayed root.
        XCTAssertEqual(notices("/private/var/x/root/a/b.txt", kFSEventStreamEventFlagItemModified | file).notices,
                       [.located(path("a", "b.txt"), .changed)])
        XCTAssertEqual(notices("/var/x/root", kFSEventStreamEventFlagItemInodeMetaMod | directory).notices,
                       [.located(path(), .changed)])
        // Coalesced flags each become a kind; the folder changes too.
        XCTAssertEqual(
            notices("/var/x/root/a.txt", kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed
                | kFSEventStreamEventFlagItemModified | file).notices,
            [.located(path("a.txt"), .created), .located(path("a.txt"), .renamedUnpaired),
             .located(path("a.txt"), .changed), .located(path(), .changed)])
        XCTAssertEqual(notices("/var/x/root/d/x", kFSEventStreamEventFlagItemRemoved | file).notices,
                       [.located(path("d", "x"), .removed), .located(path("d"), .changed)])
        // A renamed folder's present contents are listed.
        let renamed = notices("/private/var/x/root/e", kFSEventStreamEventFlagItemRenamed | directory)
        XCTAssertEqual(renamed.notices, [.located(path("e"), .renamedUnpaired), .located(path(), .changed)])
        XCTAssertEqual(renamed.movedFolder, [Array("e".utf8)])
        XCTAssertNil(notices("/var/x/root/e", kFSEventStreamEventFlagItemRenamed | file).movedFolder)

        // Losses and the root.
        for flag in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped,
                     kFSEventStreamEventFlagKernelDropped] {
            XCTAssertEqual(notices("/var/x/root/a", flag).notices, [.unlocated(.overflow)])
        }
        XCTAssertEqual(notices("/var/x/root", kFSEventStreamEventFlagRootChanged).notices,
                       [.located(path(), .renamedUnpaired)])
        XCTAssertEqual(notices("/var/x/root", kFSEventStreamEventFlagHistoryDone).notices, [])
        XCTAssertEqual(notices("/elsewhere/a", kFSEventStreamEventFlagItemModified | file).notices,
                       [.unlocated(.unspecified)])
        XCTAssertEqual(notices("/var/x/rootless/a", kFSEventStreamEventFlagItemModified | file).notices,
                       [.unlocated(.unspecified)])
        XCTAssertEqual(notices("/var/x/root/a", 0).notices, [.unlocated(.unspecified)])

        XCTAssertEqual(MacChangeNotices.components(of: Array("/a/b".utf8), prefixes: [[47]]),
                       [Array("a".utf8), Array("b".utf8)])
        XCTAssertEqual(MacChangeNotices.components(of: [47], prefixes: [[47]]), [])
    }

    // MARK: - Helpers

    /// The stale cause after a folder holding `files` (relative path and
    /// byte count) moves into the presented root, listed through `listing`.
    private func causeAfterMovingIn(
        _ files: KeyValuePairs<String, Int>,
        listing: MacListingCalls
    ) async throws -> SnapshotStaleCause? {
        let outside = sibling("arriving")
        defer { try? FileManager.default.removeItem(at: outside) }
        for (path, bytes) in files {
            let file = outside.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: bytes).write(to: file)
        }
        try anchor()
        let (service, handle) = try await completedScan(listing: listing)
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: outside, to: fixtureURL.appendingPathComponent("arrived"))
        return await waitForInvalidation(handle)
    }

    /// With `listing`, the adapter's root is watched by a monitor that lists
    /// moved-in folders through it.
    private func completedScan(
        linkPolicy: LinkPolicy = .doNotFollow,
        listing: MacListingCalls? = nil
    ) async throws -> (ScanService, ScanHandle) {
        let service = ScanService()
        var root = MacMetadataAdapter().scanRootToken(atPath: fixtureURL.path)
        if let listing {
            let adapterRoot = root
            let monitor = FSEventsInvalidationMonitor(root: try changeRoot(), listing: listing)
            root = ScanRootToken {
                let resolved = try await adapterRoot.consume()
                return ResolvedScanRoot(
                    record: resolved.record, directory: resolved.directory, metric: resolved.metric,
                    mediaClass: resolved.mediaClass, invalidation: monitor.source(),
                    traversalIdentity: resolved.traversalIdentity
                )
            }
        }
        let handle = try await service.startScan(ScanRequest(
            root: root,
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

    private func changeRoot() throws -> MacChangeRoot {
        let resolved = try MacMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        return MacChangeRoot(
            path: fixtureURL.path,
            identity: resolved.directory.identity,
            cloneMappingSupported: resolved.metadata.cloneMappingSupported
        )
    }

    /// An 8 MiB file, so incidental allocation changes stay below the visible
    /// threshold and only the change under test can stale the snapshot.
    private func anchor(bytes: Int = 8_388_608) throws {
        try Data(repeating: 1, count: bytes).write(to: fixtureURL.appendingPathComponent("anchor.bin"))
    }

    private func sibling(_ suffix: String) -> URL {
        fixtureURL.deletingLastPathComponent()
            .appendingPathComponent(fixtureURL.lastPathComponent + "-" + suffix, isDirectory: true)
    }

    /// The display path the watch reports beneath the fixture root.
    private func display(_ components: String...) -> String {
        MacChangeNotices.path(
            components.map { Array($0.utf8) },
            displayRoot: MacChangeNotices.displayRoot(fixtureURL.path)
        ).displayPath
    }
}
