@testable import DiskitFrontendCore
import DiskitProductCore
import DiskitScanner
import Foundation
import XCTest

final class FrontendSessionTests: XCTestCase, @unchecked Sendable {
    func testBridgeReplacementUsesSharedResetAndEndsOldCallbacks() async throws {
        let fixture = try FrontendFixture(files: [("small.txt", 1024), ("large.bin", 8192)])
        defer { fixture.remove() }
        for ascending in [false, true] {
            for fileType in [false, true] {
                let old = SnapshotRecorder(), next = SnapshotRecorder()
                let bridge = old.session(environment: fixture.environment())
                bridge.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
                let complete = try await old.wait { $0["state"] as? String == "complete" }
                bridge.select(try XCTUnwrap(rows(complete).first?["id"] as? UInt32), activate: false)
                bridge.setSortAscending(ascending)
                bridge.setFileTypeMode(fileType)
                // Commands are synchronous; do not depend on their queued publication.
                let replacement = bridge.replacement(callback: recordSnapshot, context: next.context)
                defer { replacement.shutdown(); withExtendedLifetime((old, next)) {} }
                let stoppedCount = old.count
                let idle = try next.last()
                XCTAssertEqual(idle["state"] as? String, "idle")
                XCTAssertEqual(idle["ascending"] as? Bool, ascending)
                XCTAssertEqual(idle["listMode"] as? String, fileType ? "fileType" : "ranked")
                XCTAssertNil(idle["selectedNode"])
                XCTAssertTrue(rows(idle).isEmpty)
                XCTAssertTrue((idle["fileTypes"] as? [Any])?.isEmpty == true)
                replacement.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
                let scanned = try await next.wait {
                    $0["state"] as? String == "complete" && (!fileType || $0["fileTypeState"] as? String == "ready")
                }
                XCTAssertEqual(names(scanned), ascending ? ["small.txt", "large.bin"] : ["large.bin", "small.txt"])
                XCTAssertEqual(scanned["listMode"] as? String, fileType ? "fileType" : "ranked")
                XCTAssertNil(scanned["selectedNode"])
                XCTAssertEqual(old.count, stoppedCount)
            }
        }
    }

    func testSortingPilotConformsToTypedSessionAndIndependentExpectations() async throws {
        let fixture = try FrontendFixture(files: [("notes.txt", 2048), ("report.txt", 4096), ("sample.bin", 8192)])
        defer { fixture.remove() }
        let recorder = SnapshotRecorder()
        let bridge = recorder.session(environment: fixture.environment())
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        var typed = ProductSession()
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let scan = try XCTUnwrap((initial["treeWorkspace"] as? [String: Any])?["scan"] as? String)
        typed.apply(.resetScan(ScanID(rawValue: try XCTUnwrap(UInt64(scan)))))
        XCTAssertEqual(names(initial), ["sample.bin", "report.txt", "notes.txt"])
        XCTAssertEqual(rows(initial).compactMap { $0["bytes"] as? Int }, [8192, 4096, 2048])
        XCTAssertEqual(initial["ascending"] as? Bool, false)
        XCTAssertEqual(initial["listMode"] as? String, "ranked")
        XCTAssertNil(initial["selectedNode"])
        assertConforms(initial, to: typed)

        let report = try XCTUnwrap(rows(initial).first { $0["name"] as? String == "report.txt" }?["id"] as? UInt32)
        var mark = recorder.count
        typed.apply(.select(NodeID(rawValue: report)))
        bridge.select(report, activate: false)
        let selected = try await recorder.wait(after: mark) { $0["selectedNode"] as? UInt32 == report }
        XCTAssertEqual(names(selected), ["sample.bin", "report.txt", "notes.txt"])
        assertConforms(selected, to: typed)

        mark = recorder.count
        typed.apply(.setRankedSort(.smallestFirst))
        bridge.setSortAscending(true)
        let ascending = try await recorder.wait(after: mark) { $0["ascending"] as? Bool == true }
        XCTAssertEqual(names(ascending), ["notes.txt", "report.txt", "sample.bin"])
        XCTAssertEqual(rows(ascending).compactMap { $0["bytes"] as? Int }, [2048, 4096, 8192])
        XCTAssertEqual(ascending["selectedNode"] as? UInt32, report)
        XCTAssertEqual(ascending["visualization"] as? NSArray, selected["visualization"] as? NSArray)
        XCTAssertEqual(ascending["focusedNode"] as? UInt32, 0)
        assertConforms(ascending, to: typed)

        mark = recorder.count
        typed.apply(.resetScan(nil))
        bridge.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let replaced = try await recorder.wait(after: mark) { $0["state"] as? String == "complete" }
        let nextScan = try XCTUnwrap((replaced["treeWorkspace"] as? [String: Any])?["scan"] as? String)
        XCTAssertNotEqual(nextScan, scan)
        typed.apply(.resetScan(ScanID(rawValue: try XCTUnwrap(UInt64(nextScan)))))
        XCTAssertEqual(names(replaced), ["notes.txt", "report.txt", "sample.bin"])
        XCTAssertEqual(replaced["ascending"] as? Bool, true)
        XCTAssertNil(replaced["selectedNode"])
        assertConforms(replaced, to: typed)
    }

    private func assertConforms(_ snapshot: [String: Any], to session: ProductSession,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(snapshot["ascending"] as? Bool, session.rankedSort.ascending, file: file, line: line)
        XCTAssertEqual(snapshot["listMode"] as? String,
            session.resultsMode == .fileType ? "fileType" : "ranked", file: file, line: line)
        XCTAssertEqual(snapshot["selectedNode"] as? UInt32, session.navigation.selection?.rawValue, file: file, line: line)
        XCTAssertEqual(snapshot["focusedNode"] as? UInt32, session.navigation.focus.rawValue, file: file, line: line)
        XCTAssertEqual((snapshot["treeWorkspace"] as? [String: Any])?["scan"] as? String,
            session.navigation.scan.map { String($0.rawValue) }, file: file, line: line)
    }

    func testPreferencesSurviveFailedAndDifferentRootScansWithFreshTypeData() async throws {
        let first = try FrontendFixture(files: [("old.bin", 8192), ("old.txt", 1024)])
        let second = try FrontendFixture(files: [("fresh.csv", 4096)])
        defer { first.remove(); second.remove() }
        let environment = FrontendEnvironment { path in
            path == second.root.path ? second.token(path: path) : first.token(path: path)
        }
        let recorder = SnapshotRecorder()
        let bridge = recorder.session(environment: environment)
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path: first.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        bridge.setSortAscending(true)
        bridge.setFileTypeMode(true)
        let types = try await recorder.wait { $0["fileTypeState"] as? String == "ready" }
        XCTAssertEqual(types["fileTypeTotalBytes"] as? Int, 9216)
        bridge.select(try XCTUnwrap(rows(initial).first?["id"] as? UInt32), activate: false)
        _ = try await recorder.wait { $0["selectedNode"] != nil }

        var mark = recorder.count
        bridge.start(path: first.root.appendingPathComponent("missing").path, followLinks: false, crossVolumes: false)
        let failed = try await recorder.wait(after: mark) { $0["state"] as? String == "failed" }
        XCTAssertEqual(failed["ascending"] as? Bool, true)
        XCTAssertEqual(failed["listMode"] as? String, "fileType")
        XCTAssertNil(failed["selectedNode"])
        XCTAssertTrue((failed["fileTypes"] as? [Any])?.isEmpty == true)

        mark = recorder.count
        bridge.start(path: second.root.path, followLinks: false, crossVolumes: false)
        let replaced = try await recorder.wait(after: mark) {
            $0["state"] as? String == "complete" && $0["fileTypeState"] as? String == "ready"
        }
        XCTAssertEqual(replaced["ascending"] as? Bool, true)
        XCTAssertEqual(replaced["listMode"] as? String, "fileType")
        XCTAssertNil(replaced["selectedNode"])
        XCTAssertEqual(replaced["fileTypeTotalBytes"] as? Int, 4096)
        XCTAssertEqual((replaced["fileTypes"] as? [[String: Any]])?.compactMap { $0["type"] as? String }, ["csv"])
        XCTAssertEqual(names(replaced), ["fresh.csv"])
        XCTAssertNotEqual((replaced["treeWorkspace"] as? [String: Any])?["scan"] as? String,
            (initial["treeWorkspace"] as? [String: Any])?["scan"] as? String)

        let freshRecorder = SnapshotRecorder()
        let fresh = freshRecorder.session(environment: environment)
        defer { fresh.shutdown(); withExtendedLifetime(freshRecorder) {} }
        fresh.start(path: second.root.path, followLinks: false, crossVolumes: false)
        let defaults = try await freshRecorder.wait { $0["state"] as? String == "complete" }
        XCTAssertEqual(defaults["ascending"] as? Bool, false)
        XCTAssertEqual(defaults["listMode"] as? String, "ranked")
        XCTAssertNil(defaults["selectedNode"])
    }

    func testFixtureScanSortSelectionModesAndReplacementTransport() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: fixture.environment())
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        XCTAssertEqual(try recorder.last()["state"] as? String, "idle")
        session.setTreeWorkspaceEnabled(true)
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let original = try await recorder.wait { $0["state"] as? String == "complete" }
        XCTAssertEqual(original["schema"] as? Int, 1)
        XCTAssertEqual(original["metric"] as? String, "reported")
        XCTAssertEqual(original["ascending"] as? Bool, false)
        XCTAssertEqual(original["listMode"] as? String, "ranked")
        XCTAssertNil(original["performance"])
        XCTAssertEqual(names(original), ["large.bin", "folder", "nested.dat", "small.txt"])
        XCTAssertEqual(rows(original).compactMap { $0["bytes"] as? Int }, [8192, 2048, 2048, 1024])
        let small = try XCTUnwrap(rows(original).first { $0["name"] as? String == "small.txt" }?["id"] as? UInt32)
        let workspace = try XCTUnwrap(original["treeWorkspace"] as? [String: Any])
        let generation = try XCTUnwrap((workspace["generation"] as? String).flatMap(UInt64.init))
        session.select(small, activate: false)
        session.setSortAscending(true)
        let sorted = try await recorder.wait {
            $0["ascending"] as? Bool == true && $0["selectedNode"] as? UInt32 == small
        }
        XCTAssertEqual(names(sorted), ["small.txt", "folder", "nested.dat", "large.bin"])
        XCTAssertEqual(sorted["visualization"] as? NSArray, original["visualization"] as? NSArray)
        XCTAssertFalse(session.treeCommand(99, node: small, ascending: true, generation: generation))
        // A repeat pointer click keeps the selection (D2 decision).
        // It changes nothing, so it asks for no publication: the newest
        // snapshot already shows what it keeps.
        let requests = session.immediateRefreshRequests
        XCTAssertTrue(session.treeCommand(7, node: small, ascending: true, generation: generation))
        XCTAssertEqual(session.immediateRefreshRequests, requests)
        let repeated = try recorder.last()
        XCTAssertEqual(repeated["selectedNode"] as? UInt32, small)
        XCTAssertEqual(repeated["ascending"] as? Bool, true)
        session.setFileTypeMode(true)
        let types = try await recorder.wait {
            $0["listMode"] as? String == "fileType" && $0["fileTypeState"] as? String == "ready"
        }
        XCTAssertEqual(types["fileTypeTotalBytes"] as? Int, 11264)
        let mark = recorder.count
        session.start(path: fixture.root.path, followLinks: true, crossVolumes: true)
        let replaced = try await recorder.wait(after: mark) { $0["state"] as? String == "complete" }
        let newWorkspace = try XCTUnwrap(replaced["treeWorkspace"] as? [String: Any])
        XCTAssertNotEqual(newWorkspace["scan"] as? String, workspace["scan"] as? String)
        XCTAssertNil(replaced["selectedNode"])
        XCTAssertEqual(replaced["ascending"] as? Bool, true)
        XCTAssertEqual(replaced["listMode"] as? String, "fileType")
        XCTAssertEqual(names(replaced), ["small.txt", "folder", "nested.dat", "large.bin"])
        XCTAssertFalse(session.treeCommand(2, node: small, ascending: false, generation: generation))
        XCTAssertTrue(fixture.probe.policies.contains("follow/cross"))
    }

    func testNavigationTreeQueriesAndStaleGenerationRejection() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: fixture.environment())
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.setTreeWorkspaceEnabled(true)
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let folder = try XCTUnwrap(rows(initial).first { $0["name"] as? String == "folder" }?["id"] as? UInt32)
        let workspace = try XCTUnwrap(initial["treeWorkspace"] as? [String: Any])
        let generation = try XCTUnwrap((workspace["generation"] as? String).flatMap(UInt64.init))
        let reply = SnapshotRecorder()
        XCTAssertTrue(session.treeQuery(node: 0, next: false, reveal: false, generation: generation,
            request: UInt64.max, callback: recordSnapshot, context: reply.context))
        let page = try await reply.wait { $0["request"] as? String == String(UInt64.max) }
        XCTAssertEqual((page["rows"] as? [[String: Any]])?.count, 3)
        session.select(folder, activate: true)
        let focused = try await recorder.wait { $0["focusedNode"] as? UInt32 == folder }
        XCTAssertEqual(names(focused), ["nested.dat"])
        XCTAssertTrue((focused["capabilities"] as? [String: Any])?["canGoBack"] as? Bool == true)
        XCTAssertFalse(session.treeQuery(node: 0, next: false, reveal: false, generation: generation,
            request: 2, callback: recordSnapshot, context: reply.context))
        session.goBack()
        _ = try await recorder.wait { $0["focusedNode"] as? UInt32 == 0 }
        session.goForward()
        _ = try await recorder.wait { $0["focusedNode"] as? UInt32 == folder }
        session.goToParent()
        _ = try await recorder.wait { $0["focusedNode"] as? UInt32 == 0 }
    }

    func testCancellationAndShutdownSuppressFurtherSnapshots() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: fixture.environment(delay: .seconds(30)))
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        _ = try await recorder.wait { $0["state"] as? String == "scanning" }
        session.cancel()
        let cancelled = try await recorder.wait { $0["state"] as? String == "cancelled" }
        XCTAssertEqual((cancelled["capabilities"] as? [String: Any])?["canCancel"] as? Bool, false)
        XCTAssertEqual((cancelled["capabilities"] as? [String: Any])?["canRescan"] as? Bool, true)
        session.shutdown()
        let count = recorder.count
        session.setSortAscending(true)
        session.setFileTypeMode(true)
        session.setTreeWorkspaceEnabled(true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.count, count)
    }

    func testRootFailureRetainsRecoveryAndRejectsUnknownCommands() async throws {
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: FrontendEnvironment { _ in
            ScanRootToken { throw ScanStartError.authorizationFailure }
        })
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: "/owned/missing", followLinks: false, crossVolumes: false)
        let failure = try await recorder.wait { $0["state"] as? String == "failed" }
        XCTAssertEqual(failure["rootName"] as? String, "missing")
        XCTAssertEqual(failure["failedWithoutResults"] as? Bool, true)
        // The detail is a catalog key, not the Swift case name.
        let errorMessage = try XCTUnwrap(failure["errorMessage"] as? [String: Any])
        XCTAssertEqual(errorMessage["key"] as? String, "scan.failed-detail")
        XCTAssertEqual(((errorMessage["messages"] as? [String: Any])?["detail"] as? [String: Any])?["key"] as? String,
                       "scan.error.access-denied")
        XCTAssertEqual(((failure["guidanceMessage"] as? [String: Any])?["messages"] as? [String: Any])?.keys.sorted(),
                       ["detail"])
        XCTAssertEqual((failure["capabilities"] as? [String: Any])?["canRescan"] as? Bool, true)
        XCTAssertFalse(session.treeCommand(1, node: 0, ascending: false, generation: 0))
        for (name, kind) in [("file", NodeKind.regularFile), ("directory", .directory),
                             ("package", .packageDirectory), ("link", .symbolicLink), ("other", .other)] {
            XCTAssertEqual(FrontendItemCommands.kind(name), kind)
        }
        XCTAssertNil(FrontendItemCommands.kind("unknown"))
        XCTAssertNil(FrontendItemCommands.kind(nil))
    }

    /// A root's name is what Foundation gave when it looked the path up to
    /// learn whether it is a folder, now that nothing is looked up:
    /// for a folder, a file and a missing path, with and without a trailing
    /// separator, the root, relative and dotted paths, and drive and share
    /// spellings, which are paths only on Windows.
    func testRootNameIsUnchangedWithoutAFolderLookup() throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let folder = fixture.root.appendingPathComponent("folder").path
        let file = fixture.root.appendingPathComponent("small.txt").path
        let missing = fixture.root.appendingPathComponent("missing").path
        let paths = [folder, folder + "/", file, file + "/", missing, missing + "/", "/", "//", ".", "..", "relative/name",
                     "/a/b/.", "/a/b/..", "/a//b", "/a/b//", "/x y/z \u{e9}", "C:\\", "C:\\Users\\x", "\\\\server\\share\\folder"]
        for path in paths {
            let looked = URL(fileURLWithPath: path).lastPathComponent
            XCTAssertEqual(FrontendSession.displayName(for: path), looked.isEmpty ? path : looked, path)
        }
        XCTAssertEqual(FrontendSession.displayName(for: "/"), "/")
        XCTAssertEqual(FrontendSession.displayName(for: folder + "/"), "folder")
        XCTAssertEqual(FrontendSession.displayName(for: file), "small.txt")
    }

    func testFailedStartClearsEarlierResultsAndRetryReplacesThem() async throws {
        // A completed retained scan or an active one, then a root that fails
        // authorization. Before 2026-11-29 the active case's start was one the
        // service refused (scanAlreadyActive); a start now replaces an active
        // scan (testStartCancelsTheActiveScanAndReplacesIt).
        for active in [false, true] {
            let scanned = try FrontendFixture(), other = try FrontendFixture(), denied = try FrontendFixture()
            defer { scanned.remove(); other.remove(); denied.remove() }
            var environment = FrontendEnvironment { path in
                path == denied.root.path ? ScanRootToken { throw ScanStartError.authorizationFailure }
                    : path == other.root.path ? other.token(path: path)
                    : scanned.token(path: path, nestedDelay: active ? .seconds(30) : .zero)
            }
            environment.prepareGathered = { _, root in
                scanned.probe.noteOperation(root)
                return FrontendGatheredTarget { _, _, _ in }
            }
            environment.inspectionPath = { _, root, _ in scanned.probe.noteOperation(root); return root }
            let recorder = SnapshotRecorder()
            let session = recorder.session(environment: environment)
            defer { session.shutdown(); withExtendedLifetime(recorder) {} }
            session.start(path: scanned.root.path, followLinks: false, crossVolumes: false)
            if active {
                // Change notices follow new changes, and the held folder makes
                // none; an unconditional refresh projects the root's files.
                _ = try await recorder.wait { $0["state"] as? String == "scanning" }
                try await waitUntil {
                    session.clearSelection()
                    return (try? recorder.values().contains { names($0).contains("large.bin") }) == true
                }
            }
            let initial = try await recorder.wait {
                $0["state"] as? String == (active ? "scanning" : "complete") && names($0).contains("large.bin")
            }
            let id = try XCTUnwrap(rows(initial).first { $0["name"] as? String == "large.bin" }?["id"] as? UInt32)
            var mark = recorder.count
            session.start(path: denied.root.path, followLinks: false, crossVolumes: false)
            let failed = try await recorder.wait(after: mark) { $0["state"] as? String == "failed" }
            XCTAssertEqual(failed["rootName"] as? String, denied.root.lastPathComponent)
            XCTAssertEqual(failed["failedWithoutResults"] as? Bool, true)
            XCTAssertEqual((failed["capabilities"] as? [String: Any])?["canRescan"] as? Bool, true)

            // The earlier scan is no longer presented: no item resolves, and a
            // refresh shows no rows under the attempted root.
            mark = recorder.count
            session.toggleGathered(id)
            let reply = SnapshotRecorder()
            session.inspect(id, request: 11, callback: recordSnapshot, context: reply.context)
            session.clearSelection()
            _ = try await recorder.wait(after: mark) { _ in true }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(reply.count, 0)
            XCTAssertEqual(scanned.probe.operations, [])
            for value in try recorder.values().dropFirst(mark) {
                XCTAssertEqual(value["state"] as? String, "failed")
                XCTAssertEqual(value["rootName"] as? String, denied.root.lastPathComponent)
                XCTAssertTrue(rows(value).isEmpty)
                XCTAssertTrue(gatheredItems(value).isEmpty)
            }

            // The service still holds the earlier scan; a running one was
            // cancelled. A retry replaces it, and its items resolve under it.
            let retry = active ? other : scanned
            mark = recorder.count
            session.start(path: retry.root.path, followLinks: false, crossVolumes: false)
            let complete = try await recorder.wait(after: mark) {
                $0["state"] as? String == "complete" && names($0).contains("large.bin")
            }
            XCTAssertEqual(complete["rootName"] as? String, retry.root.lastPathComponent)
            let retried = try XCTUnwrap(rows(complete).first?["id"] as? UInt32)
            session.inspect(retried, request: 12, callback: recordSnapshot, context: reply.context)
            let inspected = try await reply.wait { $0["request"] as? Int == 12 }
            XCTAssertEqual(inspected["path"] as? String, retry.root.path)
            XCTAssertEqual(scanned.probe.operations, [retry.root.path])
        }
    }

    func testShutdownReleasesSessionWaitingForScanEvents() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder()
        weak var released: FrontendSession?
        do {
            // The root listing waits 30 s, so no event follows the start event.
            let session = recorder.session(environment: fixture.environment(delay: .seconds(30)))
            released = session
            session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
            _ = try await recorder.wait { $0["state"] as? String == "scanning" }
            session.shutdown()
        }
        try await waitUntil { released == nil }
        withExtendedLifetime(recorder) {}
    }

    func testSupersededStartNeverInstallsOverTheNewerRequest() async throws {
        let first = try FrontendFixture(files: [("first.bin", 4096)])
        let second = try FrontendFixture(files: [("second.bin", 2048)])
        defer { first.remove(); second.remove() }
        let gate = InspectionGate()
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: FrontendEnvironment { path in
            path == second.root.path ? second.token(path: path) : first.token(path: path, startGate: gate)
        })
        defer { session.shutdown(); gate.release(); withExtendedLifetime(recorder) {} }
        session.start(path: first.root.path, followLinks: false, crossVolumes: false)
        // The first start is inside the service's startScan when the second arrives.
        try await waitUntil { gate.entered }
        let mark = recorder.count
        session.start(path: second.root.path, followLinks: false, crossVolumes: false)
        gate.release()
        _ = try await recorder.wait(after: mark) { $0["state"] as? String == "complete" && names($0) == ["second.bin"] }
        try await Task.sleep(for: .milliseconds(200))
        let later = try recorder.values().dropFirst(mark)
        XCTAssertFalse(later.contains { $0["state"] as? String == "failed" })
        XCTAssertFalse(later.contains { names($0).contains("first.bin") })
        let last = try recorder.last()
        XCTAssertEqual(last["rootName"] as? String, second.root.lastPathComponent)
        XCTAssertEqual(names(last), ["second.bin"])
        // The second scan replaced the first in the service and owns later actions.
        let reply = SnapshotRecorder()
        session.inspect(try XCTUnwrap(rows(last).first?["id"] as? UInt32), request: 12,
                        callback: recordSnapshot, context: reply.context)
        let inspected = try await reply.wait { $0["request"] as? Int == 12 }
        XCTAssertNil(inspected["errorMessage"])
    }

    func testEarlierScanEventDuringMFTPreparationLeavesTheNewStartIntact() async throws {
        let first = try FrontendFixture(files: [("first.bin", 4096)])
        let second = try FrontendFixture(files: [("second.bin", 2048)])
        defer { first.remove(); second.remove() }
        // One signal on the first scan's change source invalidates its snapshot.
        let (changes, change) = AsyncStream<Void>.makeStream()
        let preparation = DispatchSemaphore(value: 0)
        var environment = FrontendEnvironment { path in
            first.token(path: path, invalidation: SnapshotInvalidationSource(events: changes, retaining: change))
        }
        environment.prepareMFT = { options, _ in
            // Holds the second start in its preparation until the test releases it.
            _ = preparation.wait(timeout: .now() + 10)
            return FrontendPreparedScan(root: second.token(path: options.path))
        }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: environment)
        defer { preparation.signal(); session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: first.root.path, followLinks: false, crossVolumes: false)
        _ = try await recorder.wait { $0["state"] as? String == "complete" && names($0) == ["first.bin"] }
        var mark = recorder.count
        session.start(path: second.root.path, followLinks: false, crossVolumes: false, useMFT: true)
        _ = try await recorder.wait(after: mark) { ($0["progress"] as? [String: Any])?["phase"] as? String == "mft" }
        let preparing = recorder.count
        change.yield()
        // Nothing reports the invalidation when the session ignores it.
        try await Task.sleep(for: .milliseconds(300))
        // An unconditional refresh publishes what the session presents now;
        // two of them show whether the new start's timer still runs.
        mark = recorder.count
        session.clearSelection()
        let earlier = try await recorder.wait(after: mark) { _ in true }
        try await Task.sleep(for: .milliseconds(50))
        mark = recorder.count
        session.clearSelection()
        let later = try await recorder.wait(after: mark) { _ in true }
        XCTAssertGreaterThan(try XCTUnwrap(later["elapsedMilliseconds"] as? Int),
                             try XCTUnwrap(earlier["elapsedMilliseconds"] as? Int))
        for value in try recorder.values().dropFirst(preparing) {
            XCTAssertEqual(value["state"] as? String, "scanning")
            XCTAssertEqual(value["stale"] as? Bool, false)
            XCTAssertEqual(value["rootName"] as? String, second.root.lastPathComponent)
            XCTAssertTrue(rows(value).isEmpty)
            XCTAssertEqual((value["capabilities"] as? [String: Any])?["canCancel"] as? Bool, true)
        }
        // Cancel still reaches the preparation, which never becomes a scan.
        session.cancel()
        preparation.signal()
        let cancelled = try await recorder.wait(after: preparing) { $0["state"] as? String == "cancelled" }
        XCTAssertEqual(cancelled["rootName"] as? String, second.root.lastPathComponent)
        XCTAssertTrue(rows(cancelled).isEmpty)
    }

    func testMFTStartCancelsTheActiveScanBeforeItsPreparation() async throws {
        // The earlier scan waits 30 s in its nested folder's listing, so it is
        // still active when an MFT start of another root arrives.
        let first = try FrontendFixture(), second = try FrontendFixture(files: [("second.bin", 2048)])
        defer { first.remove(); second.remove() }
        var environment = FrontendEnvironment { path in first.token(path: path, nestedDelay: .seconds(30)) }
        environment.prepareMFT = { options, _ in
            second.probe.noteOperation(first.probe.delayInterrupted ? "earlier scan ended" : "earlier scan running")
            return FrontendPreparedScan(root: second.token(path: options.path))
        }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: first.root.path, followLinks: false, crossVolumes: false)
        try await waitUntil { first.probe.delayStarted }
        let mark = recorder.count
        session.start(path: second.root.path, followLinks: false, crossVolumes: false, useMFT: true)
        let complete = try await recorder.wait(after: mark) { $0["state"] as? String == "complete" }
        XCTAssertEqual(complete["rootName"] as? String, second.root.lastPathComponent)
        XCTAssertEqual(names(complete), ["second.bin"])
        // The earlier scan ended before the preparation began, and the service
        // accepted the new start.
        XCTAssertEqual(second.probe.operations, ["earlier scan ended"])
        XCTAssertFalse(try recorder.values().dropFirst(mark).contains { $0["state"] as? String == "failed" })
    }

    func testStartCancelsTheActiveScanAndReplacesIt() async throws {
        // The earlier scan waits 30 s in its nested folder's listing, so it is
        // still active when an ordinary start of another root arrives. The
        // start replaces it, as an MFT start does;
        // before,
        // the service refused it with scanAlreadyActive.
        let first = try FrontendFixture(), second = try FrontendFixture(files: [("second.bin", 2048)])
        defer { first.remove(); second.remove() }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: FrontendEnvironment { path in
            path == second.root.path ? second.token(path: path) : first.token(path: path, nestedDelay: .seconds(30))
        })
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: first.root.path, followLinks: false, crossVolumes: false)
        try await waitUntil { first.probe.delayStarted }
        let mark = recorder.count
        session.start(path: second.root.path, followLinks: false, crossVolumes: false)
        let complete = try await recorder.wait(after: mark) { $0["state"] as? String == "complete" }
        XCTAssertEqual(complete["rootName"] as? String, second.root.lastPathComponent)
        XCTAssertEqual(names(complete), ["second.bin"])
        // The earlier scan was cancelled, and the service accepted the new start.
        XCTAssertTrue(first.probe.delayInterrupted)
        XCTAssertFalse(try recorder.values().dropFirst(mark).contains { $0["state"] as? String == "failed" })
    }

    func testCancelWhileAStartWaitsForTheRunningScanCancelsThatStart() async throws {
        // The earlier scan's listing holds through cancellation, so the new
        // start waits for that scan to end. Before 2026-11-29 a Cancel then
        // reached only the earlier scan, and the new one ran when it ended.
        let first = try FrontendFixture(), second = try FrontendFixture(files: [("second.bin", 2048)])
        defer { first.remove(); second.remove() }
        let hold = InspectionGate()
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: FrontendEnvironment { path in
            path == second.root.path ? second.token(path: path) : first.token(path: path, listingGate: hold)
        })
        defer { session.shutdown(); hold.release(); withExtendedLifetime(recorder) {} }
        session.start(path: first.root.path, followLinks: false, crossVolumes: false)
        try await waitUntil { hold.entered }
        _ = try await recorder.wait { $0["state"] as? String == "scanning" }
        let mark = recorder.count
        session.start(path: second.root.path, followLinks: false, crossVolumes: false)
        session.cancel()
        hold.release()
        try await assertCancelledBeforeItsScan(second, recorder: recorder, after: mark)
        // The new start never listed its root.
        XCTAssertEqual(second.probe.policies, [])
    }

    func testCancelWhileTheServiceStartsTheReplacingScanCancelsIt() async throws {
        // The new start is inside the service's startScan when Cancel comes,
        // after the earlier scan has ended.
        let first = try FrontendFixture(), second = try FrontendFixture(files: [("second.bin", 2048)])
        defer { first.remove(); second.remove() }
        let gate = InspectionGate()
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: FrontendEnvironment { path in
            path == second.root.path ? second.token(path: path, startGate: gate)
                : first.token(path: path, nestedDelay: .seconds(30))
        })
        defer { session.shutdown(); gate.release(); withExtendedLifetime(recorder) {} }
        session.start(path: first.root.path, followLinks: false, crossVolumes: false)
        try await waitUntil { first.probe.delayStarted }
        _ = try await recorder.wait { $0["state"] as? String == "scanning" }
        let mark = recorder.count
        session.start(path: second.root.path, followLinks: false, crossVolumes: false)
        try await waitUntil { gate.entered }
        session.cancel()
        gate.release()
        try await assertCancelledBeforeItsScan(second, recorder: recorder, after: mark)
    }

    /// The start of `fixture` ended cancelled, describing its root, and no
    /// result of its scan or another state followed.
    private func assertCancelledBeforeItsScan(_ fixture: FrontendFixture, recorder: SnapshotRecorder,
                                              after mark: Int) async throws {
        let cancelled = try await recorder.wait(after: mark) { $0["state"] as? String == "cancelled" }
        XCTAssertEqual(cancelled["rootName"] as? String, fixture.root.lastPathComponent)
        XCTAssertTrue(rows(cancelled).isEmpty)
        XCTAssertEqual((cancelled["capabilities"] as? [String: Any])?["canRescan"] as? Bool, true)
        try await Task.sleep(for: .milliseconds(300))
        let later = try recorder.values().dropFirst(mark)
        XCTAssertFalse(later.contains { ["complete", "failed"].contains($0["state"] as? String ?? "") })
        XCTAssertFalse(later.contains { names($0).contains("second.bin") })
        XCTAssertEqual(try recorder.last()["state"] as? String, "cancelled")
    }

    func testFailedInspectionOfAReplacedScanLeavesTheReplacementUntouched() async throws {
        let first = try FrontendFixture(files: [("first.bin", 4096)])
        let second = try FrontendFixture(files: [("second.bin", 2048)])
        defer { first.remove(); second.remove() }
        let gate = InspectionGate()
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: FrontendEnvironment { path in
            path == second.root.path ? second.token(path: path) : first.token(path: path, gate: gate)
        })
        defer { session.shutdown(); gate.release(); withExtendedLifetime(recorder) {} }
        session.start(path: first.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" && names($0) == ["first.bin"] }
        // The first scan's validation is held open, and fails once released.
        session.validateInspection(try XCTUnwrap(rows(initial).first?["id"] as? UInt32))
        try await waitUntil { gate.entered }
        first.probe.setDenied(true)
        var mark = recorder.count
        session.start(path: second.root.path, followLinks: false, crossVolumes: false)
        _ = try await recorder.wait(after: mark) { $0["state"] as? String == "complete" && names($0) == ["second.bin"] }
        let replaced = recorder.count
        gate.release()
        try await waitUntil { gate.finished }
        try await Task.sleep(for: .milliseconds(200))
        // A refresh shows whether the failure left its error on the replacement.
        mark = recorder.count
        session.clearSelection()
        _ = try await recorder.wait(after: mark) { _ in true }
        for value in try recorder.values().dropFirst(replaced) {
            XCTAssertNil(value["error"])
            XCTAssertEqual(value["rootName"] as? String, second.root.lastPathComponent)
            XCTAssertEqual(names(value), ["second.bin"])
        }
    }

    func testSortChangeDuringProjectionNeverMislabelsRowOrder() async throws {
        // 40 ranked rows of distinct sizes. The tiny items share one ranked row
        // and stay separate in the chart, which only lengthens each projection.
        let sizes = (0..<40).map { UInt64(1_000_000 + $0 * 1_000) } + Array(repeating: 1, count: 4_000)
        let hold = ProjectionHold()
        var environment = FrontendEnvironment { _ in throw ScanStartError.unavailableRoot }
        environment.prepareMFT = { _, _ in
            FrontendPreparedScan(root: syntheticRoot(sizes: sizes), performance: { _, _, _ in hold.performance })
        }
        environment.presentationFraction = 0
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: environment)
        defer { hold.release(); session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: "/synthetic", followLinks: false, crossVolumes: false, useMFT: true)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        XCTAssertEqual(rows(initial).count, 41)
        for ascending in [true, false, true] {
            // An unconditional refresh starts a projection, held once its query
            // has returned rows in the order that was current when it began.
            let mark = recorder.count
            hold.arm()
            session.clearSelection()
            try await waitUntil { hold.isHolding }
            // The held projection owns the session's state lock, so the command
            // waits on it and lands while the projection finishes.
            DispatchQueue.global().async { session.setSortAscending(ascending) }
            try await Task.sleep(for: .milliseconds(100))
            hold.release()
            _ = try await recorder.wait(after: mark) { $0["ascending"] as? Bool == ascending }
        }
        for value in try recorder.values() {
            let bytes = rows(value).compactMap { $0["bytes"] as? Int }
            let ascending = try XCTUnwrap(value["ascending"] as? Bool)
            XCTAssertEqual(bytes, bytes.sorted(by: ascending ? (<) : (>)), "ascending: \(ascending)")
        }
    }

    func testMemberPageKeepsTheSelectionOrHandsAMemberToItsGroup() async throws {
        // Three large rows and one Smaller Objects row of 300 members: two pages.
        let sizes = (0..<3).map { UInt64(1_000_000 + $0 * 1_000) } + Array(repeating: 1, count: 300)
        var environment = FrontendEnvironment { _ in throw ScanStartError.unavailableRoot }
        environment.prepareMFT = { _, _ in FrontendPreparedScan(root: syntheticRoot(sizes: sizes)) }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        func page(_ value: [String: Any]) -> [String: Any]? { value["aggregatePage"] as? [String: Any] }
        func ready(_ value: [String: Any], _ index: Int) -> Bool {
            page(value)?["page"] as? Int == index && page(value)?["state"] as? String == "ready"
        }
        session.start(path: "/synthetic", followLinks: false, crossVolumes: false, useMFT: true)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let group = try XCTUnwrap(rows(initial).first { $0["aggregate"] as? Bool == true }?["id"] as? UInt32)
        let large = try XCTUnwrap(rows(initial).first { $0["aggregate"] as? Bool != true }?["id"] as? UInt32)
        // Opening a page keeps a selection it does not list.
        session.select(large, activate: false)
        var mark = recorder.count; session.showAggregatePage(group, page: 0)
        let first = try await recorder.wait(after: mark) { ready($0, 0) }
        XCTAssertEqual(first["selectedNode"] as? UInt32, large)
        // Paging away from a listed member hands the selection to its group.
        session.select(try XCTUnwrap(rows(first).first?["id"] as? UInt32), activate: false)
        mark = recorder.count; session.showAggregatePage(group, page: 1)
        let second = try await recorder.wait(after: mark) { ready($0, 1) }
        XCTAssertEqual(second["selectedNode"] as? UInt32, group)
        // Closing with a listed member selected does the same.
        session.select(try XCTUnwrap(rows(second).first?["id"] as? UInt32), activate: false)
        mark = recorder.count; session.showAggregatePage(0, page: -1)
        let closed = try await recorder.wait(after: mark) { page($0) == nil }
        XCTAssertEqual(closed["selectedNode"] as? UInt32, group)
        // Closing keeps a selection the page did not list.
        session.select(large, activate: false)
        mark = recorder.count; session.showAggregatePage(group, page: 1)
        _ = try await recorder.wait(after: mark) { ready($0, 1) }
        mark = recorder.count; session.showAggregatePage(0, page: -1)
        let reclosed = try await recorder.wait(after: mark) { page($0) == nil }
        XCTAssertEqual(reclosed["selectedNode"] as? UInt32, large)
    }

    func testGatherLateValidationAndInjectedNativeOperation() async throws {
        for deny in [true, false] {
            let fixture = try FrontendFixture()
            defer { fixture.remove() }
            let recorder = SnapshotRecorder()
            var environment = fixture.environment()
            environment.prepareGathered = { target, _ in
                FrontendGatheredTarget { action, destination, _ in
                    // A native implementation retains its identity and revalidates
                    // again at its mutation boundary, as the Linux adapter does.
                    try await target.revalidate()
                    fixture.probe.noteOperation("\(action.rawValue):\(destination ?? "")")
                }
            }
            let session = recorder.session(environment: environment)
            defer { session.shutdown(); withExtendedLifetime(recorder) {} }
            session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
            let initial = try await recorder.wait { $0["state"] as? String == "complete" }
            let id = try XCTUnwrap(rows(initial).first?["id"] as? UInt32)
            session.toggleGathered(id)
            _ = try await recorder.wait { gatheredItems($0).count == 1 }
            fixture.probe.setDenied(deny)
            session.runGathered(action: "move", destination: "owned-destination")
            let final = try await recorder.wait {
                gatheredItems($0).first?["status"] as? String == (deny ? "failed" : "succeeded")
            }
            XCTAssertEqual(fixture.probe.operations, deny ? [] : ["move:owned-destination"])
            XCTAssertEqual(final["state"] as? String, deny ? "complete" : "stale")
            XCTAssertFalse(session.gatheredOperationRunning())
        }
    }

    func testShutdownDropsPendingInspectionCallback() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let gate = InspectionGate()
        let recorder = SnapshotRecorder()
        var environment = fixture.environment(gate: gate)
        environment.inspectionPath = { _, _, _ in "fixture-inspection" }
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); gate.release(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let id = try XCTUnwrap(rows(initial).first?["id"] as? UInt32)
        let reply = SnapshotRecorder()
        session.inspect(id, request: 73, callback: recordSnapshot, context: reply.context)
        try await waitUntil { gate.entered }
        session.shutdown()
        gate.release()
        try await waitUntil { gate.finished }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reply.count, 0)
    }

    func testInjectedPreparationProgressOptionsAndPerformanceEncoding() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        var environment = fixture.environment()
        environment.prepareMFT = { options, update in
            XCTAssertEqual(options.maximumReadSize, 65536)
            XCTAssertFalse(options.reusesReadBuffer)
            XCTAssertFalse(options.avoidsCommonAttributeCopy)
            XCTAssertFalse(options.usesContiguousDisplayNameDecoding)
            XCTAssertTrue(options.collectTreeStoreAttribution)
            XCTAssertFalse(options.useSingleProbeNameInterning)
            XCTAssertTrue(options.collectEdgeAttribution)
            update(.progress(parsedRecords: 7, logicalBytes: 40, totalBytes: 80, totalRecords: 14))
            update(.stage(phase: "mft-index", text: "fixture indexing"))
            return FrontendPreparedScan(root: fixture.token(path: options.path),
                treeStoreAttribution: TreeStoreInsertionAttribution(),
                performance: { _, _, _ in DiagnosticPayload().transport })
        }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false, useMFT: true,
            maximumMFTReadSize: 65536, reuseMFTReadBuffer: false, avoidCommonMFTAttributeCopy: false,
            useContiguousMFTDisplayNameDecoding: false, collectMFTTreeStoreAttribution: true,
            useSingleProbeNameInterning: false, collectMFTEdgeAttribution: true)
        let result = try await recorder.wait { $0["state"] as? String == "complete" }
        let diagnostics = try XCTUnwrap(result["performance"] as? [String: Any])
        XCTAssertEqual(diagnostics["rawReadCount"] as? Int, 7)
        XCTAssertEqual(diagnostics["exact"] as? UInt64, UInt64.max)
        XCTAssertEqual(diagnostics["projectionUpdated"] as? Bool, true)
        XCTAssertTrue(try recorder.values().contains { ($0["progress"] as? [String: Any])?["phase"] as? String == "mft-index" })
    }

    func testMFTStartHandsTheRootsRawUTF16ToItsPreparation() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        // A lone high surrogate, which the display String repairs to U+FFFD.
        let units = Array(fixture.root.path.utf16) + [0xD800]
        let path = String(decoding: units, as: UTF16.self)
        var environment = fixture.environment()
        environment.prepareMFT = { options, _ in
            XCTAssertEqual(options.path, path)
            XCTAssertEqual(options.pathUTF16, units)
            return FrontendPreparedScan(root: fixture.token(path: fixture.root.path))
        }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: path, followLinks: false, crossVolumes: false, useMFT: true, mftPathUTF16: units)
        _ = try await recorder.wait { $0["state"] as? String == "complete" }
    }

    func testMFTRequestWithoutCapabilityFailsInsteadOfScanningOrdinarily() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let environment = fixture.environment()
        XCTAssertNil(environment.prepareMFT)
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false, useMFT: true)
        let result = try await recorder.wait { $0["state"] as? String == "failed" }
        XCTAssertEqual(result["error"] as? String, FrontendMFTUnavailableError().description)
        XCTAssertTrue(rows(result).isEmpty)
        XCTAssertFalse(try recorder.values().contains { $0["state"] as? String == "complete" })
    }

    func testMFTProgressDueCheckToleratesAnOverlappingLaterTimestamp() {
        // An overlapping update can store a later emission time than this
        // update's clock reading. That is not due, and must not trap.
        XCTAssertFalse(FrontendSession.mftProgressIsDue(now: 5_000, last: 200_000_000, final: false))
        XCTAssertTrue(FrontendSession.mftProgressIsDue(now: 5_000, last: 200_000_000, final: true))
        XCTAssertTrue(FrontendSession.mftProgressIsDue(now: 5_000, last: 0, final: false))
        XCTAssertFalse(FrontendSession.mftProgressIsDue(now: 150_000_000, last: 100_000_000, final: false))
        XCTAssertTrue(FrontendSession.mftProgressIsDue(now: 200_000_000, last: 100_000_000, final: false))
    }

    func testOverlappingMFTProgressUpdatesPublishAndComplete() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        var environment = fixture.environment()
        environment.prepareMFT = { options, update in
            // Concurrent updates across several 100 ms publication intervals.
            DispatchQueue.concurrentPerform(iterations: 3_000) { index in
                Thread.sleep(forTimeInterval: 0.001)
                update(.progress(parsedRecords: UInt64(index), logicalBytes: UInt64(index),
                                 totalBytes: 6_000, totalRecords: 6_000))
            }
            return FrontendPreparedScan(root: fixture.token(path: options.path))
        }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false, useMFT: true)
        let result = try await recorder.wait { $0["state"] as? String == "complete" }
        XCTAssertFalse(rows(result).isEmpty)
        XCTAssertTrue(try recorder.values().contains { ($0["progress"] as? [String: Any])?["phase"] as? String == "mft" })
    }

    func testUnrepresentableScanRootIsRefusedNotRepaired() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder()
        let session = recorder.session(environment: fixture.environment())
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        // The repaired copy names the fixture, so a scan would succeed if the
        // session used it.
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false,
                      pathIsRepresentable: false)
        let result = try await recorder.wait { $0["state"] as? String == "failed" }
        XCTAssertEqual(result["error"] as? String, FrontendUnrepresentablePathError().description)
        XCTAssertTrue(rows(result).isEmpty)
        XCTAssertTrue(fixture.probe.policies.isEmpty)
        XCTAssertFalse(try recorder.values().contains { $0["state"] as? String == "complete" })
    }

    func testUnrepresentableGatherDestinationEndsTheRunBeforeAnyItem() async throws {
        let fixture = try FrontendFixture()
        defer { fixture.remove() }
        let recorder = SnapshotRecorder()
        var environment = fixture.environment()
        environment.prepareGathered = { _, _ in
            FrontendGatheredTarget { action, destination, _ in
                fixture.probe.noteOperation("\(action.rawValue):\(destination ?? "")")
            }
        }
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let id = try XCTUnwrap(rows(initial).first?["id"] as? UInt32)
        session.toggleGathered(id)
        _ = try await recorder.wait { gatheredItems($0).count == 1 }
        session.runGathered(action: "move", destination: "repaired-destination", destinationIsRepresentable: false)
        let final = try await recorder.wait {
            ($0["gathered"] as? [String: Any])?["error"] as? String == FrontendUnrepresentablePathError().description
        }
        XCTAssertEqual(fixture.probe.operations, [])
        XCTAssertEqual(final["state"] as? String, "complete")
        XCTAssertEqual((final["gathered"] as? [String: Any])?["running"] as? Bool, false)
        XCTAssertFalse(session.gatheredOperationRunning())
        // The collection survives, so a run with a valid destination can follow.
        session.runGathered(action: "move", destination: "owned-destination")
        _ = try await recorder.wait { gatheredItems($0).first?["status"] as? String == "succeeded" }
        XCTAssertEqual(fixture.probe.operations, ["move:owned-destination"])
    }

    /// A gathered item names the folders between the root and it, read in one
    /// walk of its ancestors; a folder gathered over it replaces it, and the
    /// run reaches the folder's prepared target alone.
    func testGatheredFolderReplacesItsNestedItemAndRunsAlone() async throws {
        let fixture = try FrontendFixture(files: [("outer/inner/deep.dat", 4096), ("loose.txt", 1024)])
        defer { fixture.remove() }
        let recorder = SnapshotRecorder()
        var environment = fixture.environment()
        environment.prepareGathered = { target, _ in
            FrontendGatheredTarget { action, _, _ in
                fixture.probe.noteOperation("\(action.rawValue):\(target.node.rawValue)")
            }
        }
        let session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait {
            $0["state"] as? String == "complete" && names($0).contains("deep.dat")
        }
        func id(_ name: String) throws -> UInt32 {
            try XCTUnwrap(rows(initial).first { $0["name"] as? String == name }?["id"] as? UInt32)
        }
        let deep = try id("deep.dat"), outer = try id("outer")
        session.toggleGathered(deep)
        let nested = try await recorder.wait { gatheredItems($0).count == 1 }
        XCTAssertEqual(gatheredItems(nested).first?["name"] as? String, "deep.dat")
        XCTAssertEqual(gatheredItems(nested).first?["relativeParentPath"] as? String, "outer/inner")
        session.toggleGathered(outer)
        let replaced = try await recorder.wait { gatheredItems($0).first?["id"] as? UInt32 == outer }
        XCTAssertEqual(gatheredItems(replaced).map { $0["id"] as? UInt32 }, [outer])
        XCTAssertEqual(gatheredItems(replaced).first?["relativeParentPath"] as? String, "")
        session.runGathered(action: "trash", destination: nil)
        _ = try await recorder.wait { gatheredItems($0).first?["status"] as? String == "succeeded" }
        XCTAssertEqual(fixture.probe.operations, ["trash:\(outer)"])
    }
}

private struct DiagnosticPayload: Encodable, Sendable {
    let rawReadCount = 7
    let exact = UInt64.max
    var projectionUpdated = false
    var transport: FrontendPerformance {
        FrontendPerformance(self, presentationProjectionMilliseconds: projectionUpdated ? 1 : 0,
            projecting: { _ in DiagnosticPayload(projectionUpdated: true).transport })
    }
}

private func rows(_ value: [String: Any]) -> [[String: Any]] { value["list"] as? [[String: Any]] ?? [] }
private func names(_ value: [String: Any]) -> [String] { rows(value).compactMap { $0["name"] as? String } }
private func gatheredItems(_ value: [String: Any]) -> [[String: Any]] {
    (value["gathered"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
}
private func memberPage(_ value: [String: Any], ready index: Int) -> Bool {
    let page = value["aggregatePage"] as? [String: Any]
    return page?["page"] as? Int == index && page?["state"] as? String == "ready"
}

private final class SnapshotRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var data: [Data] = []
    var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    var count: Int { lock.withLock { data.count } }
    func append(_ value: Data) { lock.withLock { data.append(value) } }
    func values() throws -> [[String: Any]] {
        try lock.withLock { try data.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) } }
    }
    func last() throws -> [String: Any] { try XCTUnwrap(values().last) }
    /// Each snapshot's size as delivered, in bytes.
    func byteCounts() -> [Int] { lock.withLock { data.map(\.count) } }
    func session(environment: FrontendEnvironment) -> FrontendSession {
        FrontendSession(environment: environment, callback: recordSnapshot, context: context)
    }
    func wait(after: Int = 0, seconds: Int = 5, _ predicate: ([String: Any]) -> Bool) async throws -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(seconds)
        repeat {
            if let value = try values().dropFirst(after).last, predicate(value) { return value }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        XCTFail("Timed out waiting for bridge snapshot; last: \(try last())")
        throw WaitFailure.timeout
    }
}

private func recordSnapshot(_ context: UnsafeMutableRawPointer?, _ bytes: UnsafePointer<UInt8>?, _ count: Int) {
    guard let context, let bytes else { return }
    Unmanaged<SnapshotRecorder>.fromOpaque(context).takeUnretainedValue().append(Data(bytes: bytes, count: count))
}
private enum WaitFailure: Error { case timeout }
private func waitUntil(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !predicate() {
        guard ContinuousClock.now < deadline else { throw WaitFailure.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Ordinary owned files feed the real scanner; no result snapshots are injected.
private struct FrontendFixture: Sendable {
    let root: URL
    let probe = FixtureProbe()
    init(files: [(String, Int)] = [("large.bin", 8192), ("small.txt", 1024), ("folder/nested.dat", 2048)]) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-core-\(UUID().uuidString)")
        for (name, size) in files {
            let file = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x61, count: size).write(to: file)
        }
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func environment(delay: Duration = .zero, gate: InspectionGate? = nil) -> FrontendEnvironment {
        FrontendEnvironment { token(path: $0, delay: delay, gate: gate) }
    }
    func token(path: String, delay: Duration = .zero, nestedDelay: Duration = .zero,
               gate: InspectionGate? = nil, startGate: InspectionGate? = nil,
               listingGate: InspectionGate? = nil,
               invalidation: SnapshotInvalidationSource? = nil) -> ScanRootToken {
        ScanRootToken {
            if let startGate { await startGate.wait() }
            // Foundation on Linux may infer a trailing directory slash only
            // after creation. Compare the normalized paths, not URL hints.
            guard URL(fileURLWithPath: path).standardizedFileURL.path == root.standardizedFileURL.path else {
                throw ScanStartError.unavailableRoot
            }
            return ResolvedScanRoot(record: .init(displayName: "fixture", kind: .directory, reportedBytes: 0),
                directory: directory(root, delay: delay, nestedDelay: nestedDelay, hold: listingGate), metric: .providerReportedBytes, mediaClass: .localUnknown,
                invalidation: invalidation, inspection: InspectionResolver { _, _ in
                    AdapterInspectionTarget {
                        if let gate { await gate.wait() }
                        try probe.validate()
                    }
                })
        }
    }
    /// `hold` keeps this listing waiting, through cancellation, until released.
    private func directory(_ url: URL, delay: Duration, nestedDelay: Duration = .zero,
                           hold: InspectionGate? = nil) -> TraversalDirectory {
        TraversalDirectory { links, mounts in
            probe.notePolicy("\(links == .followWithinRoot ? "follow" : "no-follow")/\(mounts == .crossMountedVolumes ? "cross" : "stay")")
            if let hold { await hold.wait() }
            if delay > .zero {
                probe.noteDelayStarted()
                do { try await Task.sleep(for: delay) } catch { probe.noteDelayInterrupted(); throw error }
            }
            let children = try FileManager.default.contentsOfDirectory(at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            return TraversalEnumeration(entries: try children.sorted { $0.lastPathComponent < $1.lastPathComponent }.enumerated().map { index, child in
                let attributes = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                let isDirectory = attributes.isDirectory == true
                return TraversalEntry(record: .init(displayName: child.lastPathComponent,
                    kind: attributes.isSymbolicLink == true ? .symbolicLink : isDirectory ? .directory : .regularFile,
                    reportedBytes: isDirectory ? 0 : UInt64(attributes.fileSize ?? 0),
                    inspectionIdentity: .init(high: 1, low: UInt64(index + 1))),
                    directory: isDirectory ? directory(child, delay: nestedDelay, nestedDelay: nestedDelay) : nil)
            })
        }
    }
}

private final class FixtureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var denied = false
    private var policyValues: [String] = []
    private var operationValues: [String] = []
    private var delayStartedValue = false
    private var delayInterruptedValue = false
    var policies: [String] { lock.withLock { policyValues } }
    /// A listing's delay has begun, or was cancelled before it ran out.
    var delayStarted: Bool { lock.withLock { delayStartedValue } }
    var delayInterrupted: Bool { lock.withLock { delayInterruptedValue } }
    func noteDelayStarted() { lock.withLock { delayStartedValue = true } }
    func noteDelayInterrupted() { lock.withLock { delayInterruptedValue = true } }
    var operations: [String] { lock.withLock { operationValues } }
    func notePolicy(_ value: String) { lock.withLock { policyValues.append(value) } }
    func noteOperation(_ value: String) { lock.withLock { operationValues.append(value) } }
    func setDenied(_ value: Bool) { lock.withLock { denied = value } }
    func validate() throws {
        if lock.withLock({ denied }) { throw ScanStartError.unavailableRoot }
    }
}

private final class InspectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var didEnter = false
    private var didFinish = false
    private var released = false
    var entered: Bool { lock.withLock { didEnter } }
    var finished: Bool { lock.withLock { didFinish } }
    func wait() async {
        await withCheckedContinuation { value in
            let resume = lock.withLock {
                didEnter = true
                if released { return true }
                continuation = value
                return false
            }
            if resume { value.resume() }
        }
        lock.withLock { didFinish = true }
    }
    func release() {
        let value = lock.withLock {
            released = true
            defer { continuation = nil }
            return continuation
        }
        value?.resume()
    }
}

/// Holds one projection at the point where its query has returned and its
/// snapshot is not yet built. The session calls `performance`'s projection
/// update there, under its state lock.
private final class ProjectionHold: @unchecked Sendable {
    private let condition = NSCondition()
    private var armed = false
    private var holding = false
    var isHolding: Bool { condition.withLock { holding } }
    func arm() { condition.withLock { armed = true } }
    func release() {
        condition.withLock {
            armed = false
            holding = false
            condition.broadcast()
        }
    }
    var performance: FrontendPerformance {
        FrontendPerformance([String: Int](), presentationProjectionMilliseconds: 0) { [self] _ in
            condition.withLock {
                guard armed else { return }
                armed = false
                holding = true
                let deadline = Date() + 10
                while holding, condition.wait(until: deadline) {}
            }
            return performance
        }
    }
}

/// Faults for the session to throw in place of its next snapshot encodings,
/// one each, in order.
private final class EncodingFaults: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [any Error] = []
    var remaining: Int { lock.withLock { queued.count } }
    func arm(_ faults: [any Error]) { lock.withLock { queued = faults } }
    func next() -> (any Error)? { lock.withLock { queued.isEmpty ? nil : queued.removeFirst() } }
}

/// A flat root held in memory; no files are created.
private func syntheticRoot(sizes: [UInt64]) -> ScanRootToken {
    ScanRootToken {
        ResolvedScanRoot(record: .init(displayName: "synthetic", kind: .directory, reportedBytes: 0),
            directory: TraversalDirectory { _, _ in
                TraversalEnumeration(entries: sizes.enumerated().map { index, bytes in
                    TraversalEntry(record: .init(displayName: "item-\(index)", kind: .regularFile,
                        reportedBytes: bytes, inspectionIdentity: .init(high: 1, low: UInt64(index + 1))))
                })
            }, metric: .providerReportedBytes, mediaClass: .localUnknown)
    }
}

extension FrontendSessionTests {
    private func workspaceFixture() throws -> FrontendFixture {
        try FrontendFixture(files:[("left/note.txt",6144),("left/deep/report.pdf",2048),("right/note.txt",4096),("sample.bin",4096)])
    }
    private func workspaceIDs(_ snapshot: [String:Any]) throws -> [String:UInt32] {
        var result: [String:UInt32] = ["root":0]
        for (symbol,name,bytes) in [("left","left",8192),("leftNote","note.txt",6144),("deep","deep",2048),("deepReport","report.pdf",2048),("right","right",4096),("rightNote","note.txt",4096),("sample","sample.bin",4096)] {
            result[symbol] = try XCTUnwrap(rows(snapshot).first { $0["name"] as? String == name && $0["bytes"] as? Int == bytes }?["id"] as? UInt32)
        }
        XCTAssertEqual(Set(result.values).count,8)
        return result
    }
    private func treeGeneration(_ snapshot: [String:Any]) throws -> UInt64 {
        try XCTUnwrap(((snapshot["treeWorkspace"] as? [String:Any])?["generation"] as? String).flatMap(UInt64.init))
    }
    func testWorkspaceClicksConformToSharedSessionAndRevealDuplicateNames() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        let recorder = SnapshotRecorder(), reply = SnapshotRecorder()
        let bridge = recorder.session(environment:fixture.environment())
        defer { bridge.shutdown(); withExtendedLifetime((recorder,reply)) {} }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let ids = try workspaceIDs(initial), generation = try treeGeneration(initial)
        var typed = ProductSession()
        typed.apply(.resetScan(ScanID(rawValue:UInt64((initial["treeWorkspace"] as! [String:Any])["scan"] as! String)!)))
        for symbol in ["deepReport","rightNote","root"] {
            let id = ids[symbol]!
            let mark = recorder.count
            typed.apply(.click(NodeID(rawValue:id)))
            XCTAssertTrue(bridge.treeCommand(7,node:id,ascending:false,generation:generation))
            let selected = try await recorder.wait(after:mark) { $0["selectedNode"] as? UInt32 == id }
            assertConforms(selected,to:typed)
            XCTAssertEqual((selected["treeWorkspace"] as? [String:Any])?["selected"] as? UInt32,id)
            XCTAssertEqual(selected["visualization"] as? NSArray,initial["visualization"] as? NSArray)
            if symbol == "rightNote" {
                XCTAssertTrue(bridge.treeQuery(node:id,next:false,reveal:true,generation:generation,request:401,callback:recordSnapshot,context:reply.context))
                let revealed = try await reply.wait { $0["request"] as? String == "401" }
                let workspace = try XCTUnwrap(revealed["workspace"] as? [String:Any])
                XCTAssertTrue((workspace["expanded"] as? [UInt32])?.contains(ids["right"]!) == true)
                XCTAssertEqual(workspace["selected"] as? UInt32,ids["rightNote"])
                XCTAssertNotEqual(workspace["selected"] as? UInt32,ids["leftNote"])
            }
            // A repeat click keeps the selection (D2 decision). It
            // changes nothing, so it asks for no publication: the newest
            // snapshot is the one that shows the selection.
            let requests = bridge.immediateRefreshRequests
            typed.apply(.click(NodeID(rawValue:id)))
            XCTAssertTrue(bridge.treeCommand(7,node:id,ascending:false,generation:generation))
            XCTAssertEqual(bridge.immediateRefreshRequests,requests)
            let repeated = try await recorder.wait { $0["selectedNode"] as? UInt32 == id }
            assertConforms(repeated,to:typed)
            XCTAssertEqual((repeated["treeWorkspace"] as? [String:Any])?["selected"] as? UInt32,id)
        }
        XCTAssertFalse(bridge.treeCommand(7,node:ids["sample"]!,ascending:false,generation:generation &+ 100))
    }
    // A selected Smaller Objects or file-type group is no scan
    // node, so the tree has no row to reveal; the reveal reports no failure
    // (WinUI showed "The item is no longer part of the scan." with Retry).
    func testRevealOfASelectionThatIsNoScanNodeReportsNoFailure() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        let recorder = SnapshotRecorder(), reply = SnapshotRecorder()
        let bridge = recorder.session(environment:fixture.environment())
        defer { bridge.shutdown(); withExtendedLifetime((recorder,reply)) {} }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let generation = try treeGeneration(initial)
        let group: UInt32 = 1_000_000
        let mark = recorder.count
        XCTAssertTrue(bridge.treeCommand(2,node:group,ascending:false,generation:generation))
        _ = try await recorder.wait(after:mark) { ($0["treeWorkspace"] as? [String:Any])?["selected"] as? UInt32 == group }
        XCTAssertTrue(bridge.treeQuery(node:0,next:false,reveal:true,generation:generation,request:402,callback:recordSnapshot,context:reply.context))
        let revealed = try await reply.wait { $0["request"] as? String == "402" }
        XCTAssertNil(revealed["error"])
        XCTAssertNil(revealed["errorMessage"])
        XCTAssertEqual((revealed["rows"] as? [Any])?.count ?? 0,0)
        XCTAssertEqual((revealed["workspace"] as? [String:Any])?["selected"] as? UInt32,group)
    }
    // A selection outside the view's root has no tree row
    // either; its reveal (invalidQuery) reports no failure, where WinUI
    // showed the internal-error message.
    func testRevealOfASelectionOutsideTheViewReportsNoFailure() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        let recorder = SnapshotRecorder(), reply = SnapshotRecorder()
        let bridge = recorder.session(environment:fixture.environment())
        defer { bridge.shutdown(); withExtendedLifetime((recorder,reply)) {} }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let ids = try workspaceIDs(initial)
        var mark = recorder.count
        bridge.navigate(ids["right"]!)
        let inside = try await recorder.wait(after:mark) {
            ($0["treeWorkspace"] as? [String:Any])?["root"] as? UInt32 == ids["right"]
        }
        let generation = try treeGeneration(inside)
        mark = recorder.count
        XCTAssertTrue(bridge.treeCommand(2,node:ids["leftNote"]!,ascending:false,generation:generation))
        _ = try await recorder.wait(after:mark) { ($0["treeWorkspace"] as? [String:Any])?["selected"] as? UInt32 == ids["leftNote"] }
        XCTAssertTrue(bridge.treeQuery(node:0,next:false,reveal:true,generation:generation,request:403,callback:recordSnapshot,context:reply.context))
        let revealed = try await reply.wait { $0["request"] as? String == "403" }
        XCTAssertNil(revealed["error"])
        XCTAssertNil(revealed["errorMessage"])
        XCTAssertEqual((revealed["rows"] as? [Any])?.count ?? 0,0)
        XCTAssertEqual((revealed["workspace"] as? [String:Any])?["selected"] as? UInt32,ids["leftNote"])
    }
    // A page or reveal at a revision the scan has moved past is no failure.
    // While the scan runs (here cancelling), it reads the scan's newest state:
    // its reply carries rows and no error. Once the scan has ended
    // past it (the result changed), its reply carries no error, rows or
    // parent, so no client shows a notice or Try Again, and the scan's next
    // result loads the tree. Here Cancel moves the scan past the
    // shown result while its root listing is held, and the ended scan's
    // terminal is held after the scanner retains it. Other failures still
    // carry their error.
    func testTreeQueriesAtAResultTheScanHasMovedPastReportNoFailure() async throws {
        let fixture = try FrontendFixture(); defer { fixture.remove() }
        let hold = InspectionGate(), retained = InspectionGate()
        let service = ScanService(suspensionProbe: { if $0 == .retained { await retained.wait() } })
        let recorder = SnapshotRecorder(), reply = SnapshotRecorder()
        let bridge = FrontendSession(environment: FrontendEnvironment { fixture.token(path: $0, listingGate: hold) },
            callback: recordSnapshot, context: recorder.context, service: service)
        defer { bridge.shutdown(); hold.release(); retained.release(); withExtendedLifetime((recorder, reply)) {} }
        func workspace(_ value: [String: Any]) -> [String: Any] { value["treeWorkspace"] as? [String: Any] ?? [:] }
        func query(_ request: UInt64, node: UInt32 = 0, reveal: Bool = false, generation: UInt64) async throws -> [String: Any] {
            XCTAssertTrue(bridge.treeQuery(node: node, next: false, reveal: reveal, generation: generation,
                request: request, callback: recordSnapshot, context: reply.context))
            return try await reply.wait { $0["request"] as? String == String(request) }
        }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        try await waitUntil { hold.entered }
        let scanning = try await recorder.wait { workspace($0)["revision"] != nil }
        var mark = recorder.count
        XCTAssertTrue(bridge.treeCommand(2, node: 0, ascending: false, generation: try treeGeneration(scanning)))
        let shown = try await recorder.wait(after: mark) { workspace($0)["selected"] as? UInt32 == 0 }
        let generation = try treeGeneration(shown)
        let scan = try XCTUnwrap((workspace(shown)["scan"] as? String).flatMap(UInt64.init).map { ScanID(rawValue: $0) })
        let root = NodeID(rawValue: 0)
        // The held listing keeps the scan's result where the tree shows it.
        let current = try await query(601, generation: generation)
        XCTAssertNotNil(current["parent"])
        XCTAssertNil(current["error"])
        let revision = try await service.treeAncestors(scan: scan, root: root, node: root).revision
        XCTAssertEqual(workspace(shown)["revision"] as? String, String(revision.rawValue))
        bridge.cancel()
        let deadline = ContinuousClock.now + .seconds(5)
        while try await service.treeAncestors(scan: scan, root: root, node: root).revision == revision {
            guard ContinuousClock.now < deadline else { throw WaitFailure.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
        // The running (cancelling) scan serves its newest state.
        let page = try await query(602, generation: generation)
        XCTAssertNil(page["error"])
        XCTAssertNil(page["errorMessage"])
        XCTAssertNotNil(page["parent"])
        let path = try await query(603, reveal: true, generation: generation)
        XCTAssertNil(path["error"])
        XCTAssertNil(path["errorMessage"])
        XCTAssertEqual((path["rows"] as? [Any])?.count, 1)
        // The ended scan, retained before its terminal is delivered.
        hold.release()
        try await waitUntil { retained.entered }
        if case .cancelled = try await service.summary(scan).state {} else { XCTFail("The scan has not ended") }
        for (request, reveal) in [(UInt64(606), false), (607, true)] {
            let moved = try await query(request, reveal: reveal, generation: generation)
            XCTAssertNil(moved["error"], "reveal \(reveal)")
            XCTAssertNil(moved["errorMessage"], "reveal \(reveal)")
            XCTAssertNil(moved["parent"], "reveal \(reveal)")
            XCTAssertEqual((moved["rows"] as? [Any])?.count ?? 0, 0, "reveal \(reveal)")
        }
        // Nor is the selected item's actions or details query there, which
        // reports no failure, so asks for no publication.
        let requests = bridge.immediateRefreshRequests
        XCTAssertTrue(bridge.treeItemActions(node: 0, generation: generation, request: 608,
            callback: recordSnapshot, context: reply.context))
        let actions = try await reply.wait { $0["request"] as? String == "608" }
        XCTAssertNil(actions["item"])
        XCTAssertTrue(bridge.treeItemDetails(node: 0, generation: generation, request: 609,
            callback: recordSnapshot, context: reply.context))
        let details = try await reply.wait { $0["request"] as? String == "609" }
        XCTAssertNil(details["path"])
        XCTAssertEqual(bridge.immediateRefreshRequests, requests)
        // The scan's next result, here the cancelled one, loads the tree.
        mark = recorder.count
        retained.release()
        let next = try await recorder.wait(after: mark) {
            $0["state"] as? String == "cancelled" && (try? self.treeGeneration($0)) != generation
        }
        let nextGeneration = try treeGeneration(next)
        let loaded = try await query(604, generation: nextGeneration)
        XCTAssertNotNil(loaded["parent"])
        XCTAssertNil(loaded["error"])
        // A page of a folder the scan does not hold still reports its failure.
        let missing: UInt32 = 4_000_000
        XCTAssertTrue(bridge.treeCommand(1, node: missing, ascending: false, generation: nextGeneration))
        let failed = try await query(605, node: missing, generation: nextGeneration)
        XCTAssertEqual(failed["error"] as? String, "unknownNode")
        let message = try XCTUnwrap(failed["errorMessage"] as? [String: Any])
        XCTAssertEqual(message["key"] as? String, "tree.failed-detail")
        XCTAssertEqual(((message["messages"] as? [String: Any])?["detail"] as? [String: Any])?["key"] as? String,
            "query.error.item-unavailable")
    }
    // A command that changes nothing (the selection held, an
    // unchanged expansion, sort or emphasis, no tree selection to clear) is
    // accepted as before and asks for no publication; the same command with
    // a change asks for one. A publication that changes nothing leaves the
    // tree's version as it was.
    func testTreeCommandsThatChangeNothingAskForNoPublication() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment:fixture.environment())
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        func types(_ value: [String:Any]) -> [String:Any] { value["treemapTypes"] as? [String:Any] ?? [:] }
        func tree(_ value: [String:Any]) -> [String:Any] { value["treeWorkspace"] as? [String:Any] ?? [:] }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let ready = try await recorder.wait { $0["state"] as? String == "complete" && types($0)["phase"] as? String == "ready" }
        let ids = try workspaceIDs(ready), generation = try treeGeneration(ready)
        let typeGeneration = try XCTUnwrap((types(ready)["generation"] as? String).flatMap(UInt64.init))
        let requests = { (body: () -> Bool) -> Int? in
            let before = bridge.immediateRefreshRequests
            guard body() else { return nil } // refused
            return bridge.immediateRefreshRequests - before
        }
        func command(_ code: Int32, _ node: UInt32 = 0, ascending: Bool = false) -> Bool {
            bridge.treeCommand(code,node:node,ascending:ascending,generation:generation)
        }
        let left = ids["left"]!, sample = ids["sample"]!
        XCTAssertEqual(requests { command(1, left) }, 1, "expand")
        XCTAssertEqual(requests { command(1, left) }, 0, "expand the expanded")
        XCTAssertEqual(requests { command(1, 0) }, 0, "expand the expanded root")
        XCTAssertEqual(requests { command(0, left) }, 1, "collapse")
        XCTAssertEqual(requests { command(0, left) }, 0, "collapse the collapsed")
        XCTAssertEqual(requests { command(7, sample) }, 1, "click")
        XCTAssertEqual(requests { command(7, sample) }, 0, "repeat click")
        XCTAssertEqual(requests { command(2, sample) }, 0, "tree select of the selection")
        XCTAssertEqual(requests { bridge.select(sample,activate:false); return true }, 0, "select of the selection")
        XCTAssertEqual(requests { command(3) }, 1, "clear")
        XCTAssertEqual(requests { command(3) }, 0, "clear with none")
        XCTAssertEqual(requests { bridge.select(sample,activate:false); return true }, 1, "select")
        XCTAssertEqual(requests { bridge.emphasizeFileType("txt",generation:typeGeneration) }, 1, "emphasize")
        XCTAssertEqual(requests { bridge.emphasizeFileType("txt",generation:typeGeneration) }, 0, "repeated key")
        XCTAssertEqual(requests { bridge.emphasizeFileType(nil,generation:typeGeneration) }, 1, "clear emphasis")
        XCTAssertEqual(requests { bridge.emphasizeFileType(nil,generation:typeGeneration) }, 0, "clear no emphasis")
        // Size, largest first, is the tree's sort until a header changes it.
        XCTAssertEqual(requests { command(5, ascending: false) }, 0, "the same sort")
        XCTAssertEqual(requests { command(4, ascending: true) }, 1, "sort")
        let sorted = try await recorder.wait { tree($0)["sort"] as? String == "name" && tree($0)["ascending"] as? Bool == true }
        // A publication that changes nothing in the tree keeps its version.
        let version = try XCTUnwrap(tree(sorted)["version"] as? String)
        let mark = recorder.count
        bridge.setSortAscending(true)
        let ranked = try await recorder.wait(after:mark) { $0["ascending"] as? Bool == true }
        XCTAssertEqual(tree(ranked)["version"] as? String, version)
        XCTAssertEqual(ranked["selectedNode"] as? UInt32, sample)
    }
    // The type page already shown, with no type group selected to
    // clear, asks for no publication; a new page, or the page shown while a
    // type group is selected (which it clears), asks for one.
    func testTypePagesThatChangeNothingAskForNoPublication() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        var environment = fixture.environment()
        environment.supportsFileTypeGrouping = true
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment:environment)
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        _ = try await recorder.wait { $0["state"] as? String == "complete" }
        bridge.setFileTypeMode(true)
        let grouped = try await recorder.wait { $0["fileTypeGraph"] != nil && $0["fileTypeState"] as? String == "ready" }
        let bin = try XCTUnwrap((grouped["visualization"] as? [[String:Any]])?.first {
            $0["kind"] as? String == "fileTypeGroup" && $0["name"] as? String == "bin" }?["id"] as? UInt32)
        let requests = { (body: () -> Void) -> Int in
            let before = bridge.immediateRefreshRequests
            body()
            return bridge.immediateRefreshRequests - before
        }
        XCTAssertEqual(requests { bridge.showFileTypeGroup("",page:0) }, 0, "the overview shown")
        XCTAssertEqual(requests { bridge.select(bin,activate:false) }, 1, "select a type group")
        XCTAssertEqual(requests { bridge.showFileTypeGroup("",page:0) }, 1, "the overview shown, with a type group selected")
        XCTAssertEqual(requests { bridge.showFileTypeGroup("txt",page:0) }, 1, "a group's page")
        XCTAssertEqual(requests { bridge.showFileTypeGroup("txt",page:0) }, 0, "the page shown")
        XCTAssertEqual(requests { bridge.showFileTypeGroup("txt",page:5) }, 0, "a page past the last, which is the one shown")
        let page = try await recorder.wait { ($0["fileTypeGraph"] as? [String:Any])?["selectedType"] as? String == "txt" }
        XCTAssertNil(page["selectedNode"])
        XCTAssertEqual((page["fileTypeGraph"] as? [String:Any])?["page"] as? Int,0)
    }
    // A Gather command that changes nothing (the mode already set,
    // a clear with nothing gathered, a removal of an item not gathered) asks
    // for no publication; the same command with a change asks for one. Each
    // unchanged check runs before any later `await`.
    // So does a run refused with nothing gathered and a cancel with
    // no run going.
    func testGatherCommandsThatChangeNothingAskForNoPublication() async throws {
        let fixture = try FrontendFixture(files: [("one.txt", 4096), ("two.txt", 1024)])
        defer { fixture.remove() }
        var environment = fixture.environment()
        environment.prepareGathered = { _, _ in FrontendGatheredTarget { _, _, _ in } }
        let recorder = SnapshotRecorder(), session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" && names($0).contains("two.txt") }
        func id(_ name: String) throws -> UInt32 {
            try XCTUnwrap(rows(initial).first { $0["name"] as? String == name }?["id"] as? UInt32)
        }
        let one = try id("one.txt"), two = try id("two.txt")
        let requests = { (body: () -> Void) -> Int in
            let before = session.immediateRefreshRequests
            body()
            return session.immediateRefreshRequests - before
        }
        session.toggleGathered(one)
        _ = try await recorder.wait { gatheredItems($0).count == 1 }
        XCTAssertEqual(requests { session.removeGathered(two) }, 0, "remove an item not gathered")
        XCTAssertEqual(requests { session.removeGathered(one) }, 1, "remove")
        XCTAssertEqual(requests { session.removeGathered(one) }, 0, "remove with nothing gathered")
        XCTAssertEqual(requests { session.clearGathered() }, 0, "clear with nothing gathered")
        XCTAssertEqual(requests { session.runGathered(action: "delete", destination: nil) }, 0,
                       "run with nothing gathered")
        XCTAssertEqual(requests { session.cancelGatheredOperation() }, 0, "cancel with no run")
        XCTAssertEqual(requests { session.gatherMode(true) }, 1, "mode on")
        XCTAssertEqual(requests { session.gatherMode(true) }, 0, "the mode on")
        XCTAssertEqual(requests { session.gatherMode(false) }, 1, "mode off")
        XCTAssertEqual(requests { session.gatherMode(false) }, 0, "the mode off")
        // A snapshot from before the removal, still the newest while its
        // publication is on its way, shows one.txt gathered too: wait for one
        // after the toggle.
        let mark = recorder.count
        session.toggleGathered(one)
        _ = try await recorder.wait(after: mark) { gatheredItems($0).count == 1 }
        XCTAssertEqual(requests { session.clearGathered() }, 1, "clear")
    }
    // A clear or removal refused while a run goes asks for no
    // publication. Nor does a second run, refused; the run's
    // cancel still asks for one.
    func testGatherCommandsRefusedDuringARunAskForNoPublication() async throws {
        let fixture = try FrontendFixture(files: [("one.txt", 4096)])
        defer { fixture.remove() }
        var environment = fixture.environment()
        // The run holds at its first item's confirmation, deleting nothing.
        environment.prepareGathered = { _, _ in
            FrontendGatheredTarget { _, _, decide in _ = try await decide(.delete, "one.txt", false, false) }
        }
        let recorder = SnapshotRecorder(), session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" && names($0).contains("one.txt") }
        let one = try XCTUnwrap(rows(initial).first { $0["name"] as? String == "one.txt" }?["id"] as? UInt32)
        session.toggleGathered(one)
        _ = try await recorder.wait { gatheredItems($0).count == 1 }
        session.runGathered(action: "delete", destination: nil)
        _ = try await recorder.wait { ($0["gathered"] as? [String: Any])?["prompt"] != nil }
        let requests = { (body: () -> Void) -> Int in
            let before = session.immediateRefreshRequests
            body()
            return session.immediateRefreshRequests - before
        }
        XCTAssertEqual(requests { session.clearGathered() }, 0, "clear during a run")
        XCTAssertEqual(requests { session.removeGathered(one) }, 0, "remove during a run")
        XCTAssertEqual(requests { session.runGathered(action: "delete", destination: nil) }, 0, "run during a run")
        XCTAssertTrue(session.gatheredOperationRunning())
        // The run's own end may publish as well.
        XCTAssertGreaterThanOrEqual(requests { session.cancelGatheredOperation() }, 1, "cancel the run")
    }
    // The member page already shown, a page past the last that is
    // the one shown, or a close with none open asks for no publication; a new
    // page or a close asks for one.
    func testMemberPagesThatChangeNothingAskForNoPublication() async throws {
        let session = try await memberPageSession()
        let group = session.group, bridge = session.bridge
        let requests = { (body: () -> Void) -> Int in
            let before = bridge.immediateRefreshRequests
            body()
            return bridge.immediateRefreshRequests - before
        }
        XCTAssertEqual(requests { bridge.showAggregatePage(group, page: 9) }, 1, "a page past the last")
        _ = try await session.recorder.wait { memberPage($0, ready: 1) }
        XCTAssertEqual(requests { bridge.showAggregatePage(group, page: 9) }, 0, "a page past the last, which is the one shown")
        XCTAssertEqual(requests { bridge.showAggregatePage(group, page: 1) }, 0, "the page shown")
        XCTAssertEqual(requests { bridge.showAggregatePage(0, page: -1) }, 1, "close")
        XCTAssertEqual(requests { bridge.showAggregatePage(0, page: -1) }, 0, "close with none open")
    }
    // The member page already shown keeps its members, its state
    // and the member selected on it; the next publication shows them.
    func testTheMemberPageShownKeepsItsMembersAndSelection() async throws {
        let session = try await memberPageSession()
        let group = session.group, bridge = session.bridge, recorder = session.recorder
        let first = try await recorder.wait { memberPage($0, ready: 0) }
        let member = try XCTUnwrap(rows(first).first?["id"] as? UInt32)
        bridge.select(member, activate: false)
        _ = try await recorder.wait { $0["selectedNode"] as? UInt32 == member }
        bridge.showAggregatePage(group, page: 0)
        let mark = recorder.count
        bridge.gatherMode(true)
        let kept = try await recorder.wait(after: mark) { ($0["gathered"] as? [String: Any])?["mode"] as? Bool == true }
        XCTAssertTrue(memberPage(kept, ready: 0), "the page shown was emptied or asked for again")
        XCTAssertEqual(kept["selectedNode"] as? UInt32, member)
        XCTAssertEqual(rows(kept).first?["id"] as? UInt32, member)
    }
    // A Gather toggle that the session refuses, with the selection
    // already held, changes nothing and asks for no publication. Each toggle
    // waits for the one before it, so the last one's publication comes after
    // the refused ones have ended.
    func testARefusedGatherToggleWithTheSelectionHeldAsksForNoPublication() async throws {
        let fixture = try FrontendFixture(files: [("folder/child.txt", 4096), ("other.txt", 1024)])
        defer { fixture.remove() }
        var environment = fixture.environment()
        environment.prepareGathered = { _, _ in FrontendGatheredTarget { _, _, _ in } }
        let recorder = SnapshotRecorder(), session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" && names($0).contains("child.txt") }
        func id(_ name: String) throws -> UInt32 {
            try XCTUnwrap(rows(initial).first { $0["name"] as? String == name }?["id"] as? UInt32)
        }
        let folder = try id("folder"), child = try id("child.txt"), other = try id("other.txt")
        session.toggleGathered(folder)
        _ = try await recorder.wait { gatheredItems($0).count == 1 }
        session.select(child, activate: false)
        _ = try await recorder.wait { $0["selectedNode"] as? UInt32 == child }
        let before = session.immediateRefreshRequests
        // The gathered folder covers its child.
        session.toggleGathered(child)
        session.toggleGathered(child, selectingTarget: false)
        session.toggleGathered(other, selectingTarget: false)
        let last = try await recorder.wait { gatheredItems($0).count == 2 }
        XCTAssertEqual(session.immediateRefreshRequests - before, 1, "a refused toggle asked for a publication")
        XCTAssertEqual(last["selectedNode"] as? UInt32, child)
    }
    // A Gather click on an item that can't be gathered (a link)
    // publishes the selection it sets, as an eligible item's does; with that
    // selection held, a second changes nothing and asks for no publication.
    func testAnIneligibleGatherClickPublishesTheSelectionItSets() async throws {
        let fixture = try FrontendFixture(files: [("one.txt", 4096)])
        defer { fixture.remove() }
        do {
            try FileManager.default.createSymbolicLink(atPath: fixture.root.appendingPathComponent("link").path,
                                                       withDestinationPath: "one.txt")
        } catch {
            #if os(Windows)
            // Win32 1314 without Developer Mode or the symbolic-link privilege.
            throw XCTSkip("symbolic-link creation is unavailable to this user: \(error)")
            #else
            throw error
            #endif
        }
        var environment = fixture.environment()
        environment.prepareGathered = { _, _ in FrontendGatheredTarget { _, _, _ in } }
        let recorder = SnapshotRecorder(), session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" && names($0).contains("link") }
        func id(_ name: String) throws -> UInt32 {
            try XCTUnwrap(rows(initial).first { $0["name"] as? String == name }?["id"] as? UInt32)
        }
        let one = try id("one.txt"), link = try id("link")
        XCTAssertEqual(rows(initial).first { $0["id"] as? UInt32 == link }?["kind"] as? String, "link")
        session.select(one, activate: false)
        _ = try await recorder.wait { $0["selectedNode"] as? UInt32 == one }
        let mark = recorder.count
        session.toggleGathered(link)
        let selected = try await recorder.wait(after: mark) { $0["selectedNode"] as? UInt32 == link }
        XCTAssertTrue(gatheredItems(selected).isEmpty)
        let before = session.immediateRefreshRequests
        session.toggleGathered(link)
        session.toggleGathered(one, selectingTarget: false)
        _ = try await recorder.wait { gatheredItems($0).count == 1 }
        XCTAssertEqual(session.immediateRefreshRequests - before, 1, "the selection held was published again")
    }
    // Validating the node already validated, with the same path and
    // no error to clear, asks for no publication; another node asks for one.
    func testARepeatedValidationAsksForNoPublication() async throws {
        let fixture = try FrontendFixture(files: [("one.txt", 4096), ("two.txt", 1024)])
        defer { fixture.remove() }
        var environment = fixture.environment()
        environment.inspectionPath = { _, root, node in "\(root)#\(node.rawValue)" }
        let recorder = SnapshotRecorder(), session = recorder.session(environment: environment)
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" && names($0).contains("two.txt") }
        func id(_ name: String) throws -> NodeID {
            NodeID(rawValue: try XCTUnwrap(rows(initial).first { $0["name"] as? String == name }?["id"] as? UInt32))
        }
        let one = try id("one.txt"), two = try id("two.txt")
        func requests(_ id: NodeID) async -> Int {
            let before = session.immediateRefreshRequests
            await session.validateInspectionAsync(id)
            return session.immediateRefreshRequests - before
        }
        let first = await requests(one), repeated = await requests(one), another = await requests(two)
        XCTAssertEqual(repeated, 0, "the node and path validated")
        XCTAssertEqual(first, 1, "a first validation")
        XCTAssertEqual(another, 1, "another node")
        let validated = try await recorder.wait { $0["validatedInspectionNode"] as? UInt32 == two.rawValue }
        XCTAssertEqual(validated["validatedInspectionPath"] as? String, "\(fixture.root.path)#\(two.rawValue)")
    }
    // A publication makes the type graph once for all its readers
    // (the chart, the list and the type regions), and only when what the graph
    // reads changed: a selection, the treemap workspace's publications and an
    // emphasis make none; a type page or a group's activation makes one.
    func testPublicationsMakeTheTypeGraphOnlyWhenWhatItReadsChanges() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        var environment = fixture.environment()
        environment.supportsFileTypeGrouping = true
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment: environment)
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        bridge.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let sample = try XCTUnwrap(workspaceIDs(initial)["sample"])
        bridge.setFileTypeMode(true)
        _ = try await recorder.wait { $0["fileTypeGraph"] != nil && $0["fileTypeState"] as? String == "ready" }
        func graphType(_ value: [String: Any]) -> String? {
            (value["fileTypeGraph"] as? [String: Any])?["selectedType"] as? String
        }
        // Each command's publication is waited for before the next command.
        func made(_ body: () -> Void, until predicate: ([String: Any]) -> Bool) async throws -> Int {
            let before = FileTypeGraphPage.made, mark = recorder.count
            body()
            _ = try await recorder.wait(after: mark, predicate)
            return FileTypeGraphPage.made - before
        }
        let selection = try await made({ bridge.select(sample, activate: false) }) { $0["selectedNode"] as? UInt32 == sample }
        XCTAssertEqual(selection, 0, "a selection's publication")
        let page = try await made({ bridge.showFileTypeGroup("txt", page: 0) }) { graphType($0) == "txt" }
        XCTAssertEqual(page, 1, "a type page")
        let overview = try await made({ bridge.showFileTypeGroup("", page: 0) }) { graphType($0) == "" }
        XCTAssertEqual(overview, 1, "the overview")
        let bin = try XCTUnwrap((try recorder.last()["visualization"] as? [[String: Any]])?.first {
            $0["kind"] as? String == "fileTypeGroup" && $0["name"] as? String == "bin" }?["id"] as? UInt32)
        let group = try await made({ bridge.select(bin, activate: false) }) { $0["selectedNode"] as? UInt32 == bin }
        XCTAssertEqual(group, 0, "a type group's selection")
        let activation = try await made({ bridge.select(bin, activate: true) }) { graphType($0) == "bin" }
        XCTAssertEqual(activation, 1, "a type group's activation, its page included")
        let workspace = try await made({ bridge.setTreeWorkspaceEnabled(true) }) {
            ($0["treemapTypes"] as? [String: Any])?["phase"] as? String == "ready"
        }
        XCTAssertEqual(workspace, 0, "the treemap workspace's publication")
        let generation = try XCTUnwrap(((try recorder.last()["treemapTypes"] as? [String: Any])?["generation"] as? String)
            .flatMap(UInt64.init))
        // The regions come with an emphasized type.
        let emphasis = try await made({ XCTAssertTrue(bridge.emphasizeFileType("bin", generation: generation)) }) {
            ($0["treemapTypes"] as? [String: Any])?["emphasizedType"] as? String == "bin"
                && (($0["treemapTypes"] as? [String: Any])?["regions"] as? [Any])?.isEmpty == false
        }
        XCTAssertEqual(emphasis, 0, "an emphasis, its grouped regions included")
    }
    /// A scan with three large rows and one Smaller Objects row of 300
    /// members, two pages, whose first page is open.
    private func memberPageSession() async throws -> (bridge: FrontendSession, recorder: SnapshotRecorder, group: UInt32) {
        let sizes = (0..<3).map { UInt64(1_000_000 + $0 * 1_000) } + Array(repeating: 1, count: 300)
        var environment = FrontendEnvironment { _ in throw ScanStartError.unavailableRoot }
        environment.prepareMFT = { _, _ in FrontendPreparedScan(root: syntheticRoot(sizes: sizes)) }
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment: environment)
        addTeardownBlock { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        bridge.start(path: "/synthetic", followLinks: false, crossVolumes: false, useMFT: true)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let group = try XCTUnwrap(rows(initial).first { $0["aggregate"] as? Bool == true }?["id"] as? UInt32)
        bridge.showAggregatePage(group, page: 0)
        _ = try await recorder.wait { memberPage($0, ready: 0) }
        return (bridge, recorder, group)
    }

    func testBackParentConformanceRetainsHistoryAndClearsSelection() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment:fixture.environment())
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let ids = try workspaceIDs(initial)
        var typed = ProductSession()
        typed.apply(.resetScan(ScanID(rawValue:UInt64((initial["treeWorkspace"] as! [String:Any])["scan"] as! String)!)))
        for symbol in ["left","deep"] {
            typed.apply(.navigate(NodeID(rawValue:ids[symbol]!)))
            bridge.select(ids[symbol]!,activate:true)
            let focused = try await recorder.wait { $0["focusedNode"] as? UInt32 == ids[symbol] }
            assertConforms(focused,to:typed)
        }
        bridge.select(ids["deepReport"]!,activate:false)
        _ = try await recorder.wait { $0["selectedNode"] as? UInt32 == ids["deepReport"] }
        typed.apply(.select(NodeID(rawValue:ids["deepReport"]!))); typed.apply(.back); bridge.goBack()
        let back = try await recorder.wait { $0["focusedNode"] as? UInt32 == ids["left"] }
        assertConforms(back,to:typed)
        XCTAssertEqual(rows(back).compactMap { $0["id"] as? UInt32 },[ids["leftNote"]!,ids["deep"]!,ids["deepReport"]!])
        XCTAssertEqual(rows(back).compactMap { $0["bytes"] as? Int },[6144,2048,2048])
        XCTAssertEqual((back["capabilities"] as? [String:Any])?["canGoForward"] as? Bool,true)
        typed.apply(.navigate(NodeID(rawValue:ids["deep"]!))); bridge.select(ids["deep"]!,activate:true)
        let deep = try await recorder.wait { $0["focusedNode"] as? UInt32 == ids["deep"] }
        XCTAssertEqual(names(deep),["report.pdf"])
        typed.navigation.updateBreadcrumbs([NodeID(rawValue:0),NodeID(rawValue:ids["left"]!),NodeID(rawValue:ids["deep"]!)],context:typed.navigation.context)
        typed.apply(.parent); bridge.goToParent()
        let parent = try await recorder.wait { $0["focusedNode"] as? UInt32 == ids["left"] }
        assertConforms(parent,to:typed)
        typed.apply(.back); bridge.goBack()
        let history = try await recorder.wait { $0["focusedNode"] as? UInt32 == ids["deep"] }
        assertConforms(history,to:typed)
        XCTAssertEqual(names(history),["report.pdf"]); XCTAssertNil(history["selectedNode"])
    }
    func testWorkspaceEmphasisAndModeRoundTripPreserveIndependentState() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment:fixture.environment())
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let initial = try await recorder.wait { ($0["treemapTypes"] as? [String:Any])?["phase"] as? String == "ready" }
        let ids = try workspaceIDs(initial), generation = try treeGeneration(initial)
        XCTAssertTrue(bridge.treeCommand(1,node:ids["left"]!,ascending:false,generation:generation))
        bridge.select(ids["sample"]!,activate:false)
        let selected = try await recorder.wait { $0["selectedNode"] as? UInt32 == ids["sample"] }
        let types = try XCTUnwrap(selected["treemapTypes"] as? [String:Any])
        let typeRows = try XCTUnwrap(types["rows"] as? [[String:Any]])
        XCTAssertEqual(typeRows.compactMap { $0["type"] as? String },["txt","bin","pdf"])
        XCTAssertEqual(typeRows.compactMap { $0["bytes"] as? String },["10240","4096","2048"])
        XCTAssertEqual(typeRows.compactMap { $0["count"] as? String },["2","1","1"])
        XCTAssertEqual(typeRows.compactMap { $0["fraction"] as? Double },[0.625,0.25,0.125])
        let typeGeneration = try XCTUnwrap((types["generation"] as? String).flatMap(UInt64.init))
        XCTAssertTrue(bridge.emphasizeFileType("txt",generation:typeGeneration))
        let applied = try await recorder.wait { ($0["treemapTypes"] as? [String:Any])?["emphasizedType"] as? String == "txt" }
        let regions = try XCTUnwrap((applied["treemapTypes"] as? [String:Any])?["regions"] as? [[String:Any]])
        for (symbol,value) in ["root":"partial","left":"partial","leftNote":"match","deep":"none","deepReport":"none","right":"match","rightNote":"match","sample":"none"] {
            XCTAssertEqual(regions.first { $0["id"] as? UInt32 == ids[symbol] }?["match"] as? String,value)
        }
        XCTAssertEqual(applied["selectedNode"] as? UInt32,ids["sample"])
        XCTAssertEqual(applied["visualization"] as? NSArray,selected["visualization"] as? NSArray)
        XCTAssertEqual((applied["treeWorkspace"] as? NSDictionary)?["expanded"] as? NSArray,(selected["treeWorkspace"] as? NSDictionary)?["expanded"] as? NSArray)
        XCTAssertEqual(applied["listMode"] as? String,"ranked")
        var mark = recorder.count
        XCTAssertTrue(bridge.emphasizeFileType(nil,generation:typeGeneration))
        let cleared = try await recorder.wait(after:mark) { ($0["treemapTypes"] as? [String:Any])?["emphasizedType"] == nil }
        // With no type emphasized every region would be inactive; no client reads them.
        XCTAssertNotNil(cleared["treemapTypes"] as? [String:Any])
        XCTAssertNil((cleared["treemapTypes"] as? [String:Any])?["regions"])
        for enabled in [true,false,true] {
            mark = recorder.count; bridge.setFileTypeMode(enabled)
            let switched = try await recorder.wait(after:mark) { $0["listMode"] as? String == (enabled ? "fileType" : "ranked") && (!enabled || $0["fileTypeState"] as? String == "ready") }
            XCTAssertEqual(switched["focusedNode"] as? UInt32,0)
            XCTAssertEqual(switched["selectedNode"] as? UInt32,ids["sample"])
            XCTAssertEqual(names(switched),["left","note.txt","note.txt","right","sample.bin","deep","report.pdf"])
            XCTAssertEqual(switched["fileTypeTotalBytes"] as? Int,16384)
            // No client reads type mappings, so no snapshot carries them.
            XCTAssertNil(switched["fileTypeMappings"])
            if enabled {
                let summary = try XCTUnwrap(switched["fileTypes"] as? [[String:Any]])
                XCTAssertEqual(summary.compactMap { $0["bytes"] as? Int },[10240,4096,2048])
            }
        }
        mark = recorder.count; bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let replaced = try await recorder.wait(after:mark) { $0["state"] as? String == "complete" && $0["fileTypeState"] as? String == "ready" }
        XCTAssertEqual(replaced["listMode"] as? String,"fileType"); XCTAssertNil(replaced["selectedNode"])
        XCTAssertEqual(replaced["fileTypeTotalBytes"] as? Int,16384)
        XCTAssertNotEqual((replaced["treeWorkspace"] as? [String:Any])?["scan"] as? String,(initial["treeWorkspace"] as? [String:Any])?["scan"] as? String)
        XCTAssertFalse(bridge.emphasizeFileType("txt",generation:typeGeneration))
    }
    func testHierarchyAggregateTypeRegionCarriesTheChartItemID() async throws {
        // Both small files fall under the hierarchy threshold beside the large one.
        let fixture = try FrontendFixture(files: [("large.bin", 2_000_000), ("tiny.txt", 4096), ("tiny.bin", 2048)])
        defer { fixture.remove() }
        var environment = fixture.environment()
        environment.supportsFileTypeGrouping = true
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment: environment)
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        func chart(_ value: [String: Any]) -> [[String: Any]] { value["visualization"] as? [[String: Any]] ?? [] }
        func regions(_ value: [String: Any]) -> [[String: Any]] {
            (value["treemapTypes"] as? [String: Any])?["regions"] as? [[String: Any]] ?? []
        }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let ready = try await recorder.wait { ($0["treemapTypes"] as? [String: Any])?["phase"] as? String == "ready" }
        let generation = try XCTUnwrap(((ready["treemapTypes"] as? [String: Any])?["generation"] as? String).flatMap(UInt64.init))
        XCTAssertTrue(bridge.emphasizeFileType("txt", generation: generation))
        let applied = try await recorder.wait { ($0["treemapTypes"] as? [String: Any])?["emphasizedType"] as? String == "txt" }
        let aggregate = try XCTUnwrap(chart(applied).first { $0["aggregate"] as? Bool == true })
        XCTAssertEqual(aggregate["aggregateMembers"] as? Int, 2)
        let large = try XCTUnwrap(rows(applied).first { $0["name"] as? String == "large.bin" }?["id"] as? UInt32)
        // Each chart item has its own region: the root, the large file and the aggregate.
        XCTAssertEqual(regions(applied).compactMap { $0["id"] as? UInt32 }, chart(applied).compactMap { $0["id"] as? UInt32 })
        XCTAssertEqual(regions(applied).first { $0["id"] as? UInt32 == large }?["match"] as? String, "none")
        let region = try XCTUnwrap(regions(applied).first { $0["id"] as? UInt32 == aggregate["id"] as? UInt32 })
        XCTAssertEqual(region["match"] as? String, "partial")
        XCTAssertEqual(region["matchingBytes"] as? String, "4096")
        XCTAssertEqual(region["fileBytes"] as? String, "6144")
        // No client reads the file counts.
        XCTAssertNil(region["matchingFiles"]); XCTAssertNil(region["fileCount"])
        // The grouped graph shows the aggregate's members as files under their own IDs.
        let mark = recorder.count
        bridge.setFileTypeMode(true)
        let grouped = try await recorder.wait(after: mark) { $0["fileTypeGraph"] != nil && !regions($0).isEmpty }
        XCTAssertEqual(chart(grouped).filter { $0["kind"] as? String == "file" }.count, 3)
        XCTAssertEqual(regions(grouped).compactMap { $0["id"] as? UInt32 }, chart(grouped).compactMap { $0["id"] as? UInt32 })
    }
    func testFileTypeModeGroupsWithoutTheTreemapWorkspace() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        var environment = fixture.environment()
        environment.supportsFileTypeGrouping = true
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment:environment)
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let ids = try workspaceIDs(initial)
        func chart(_ value: [String:Any]) -> [[String:Any]] { value["visualization"] as? [[String:Any]] ?? [] }
        func groups(_ value: [String:Any]) -> [String] {
            chart(value).filter { $0["kind"] as? String == "fileTypeGroup" }.compactMap { $0["name"] as? String }
        }
        // Every chart groups by file type, the Sunburst included (D8
        // decision): File Type mode alone groups, without the workspace.
        var mark = recorder.count; bridge.setFileTypeMode(true)
        let grouped = try await recorder.wait(after:mark) { $0["fileTypeGraph"] != nil && !groups($0).isEmpty }
        XCTAssertEqual(grouped["listMode"] as? String,"fileType")
        XCTAssertEqual((grouped["fileTypes"] as? [[String:Any]])?.compactMap { $0["bytes"] as? Int },[10240,4096,2048])
        XCTAssertEqual(groups(grouped),["txt","bin","pdf"])
        XCTAssertEqual(chart(grouped).filter { $0["kind"] as? String == "fileTypeGroup" }.compactMap { $0["bytes"] as? Int },[10240,4096,2048])
        XCTAssertEqual(Set(chart(grouped).filter { $0["kind"] as? String == "file" }.compactMap { $0["id"] as? UInt32 }),
            Set(["leftNote","rightNote","sample","deepReport"].map { ids[$0]! }))
        // A selected synthetic container does not survive a type page change.
        let bin = try XCTUnwrap(chart(grouped).first { $0["kind"] as? String == "fileTypeGroup" && $0["name"] as? String == "bin" }?["id"] as? UInt32)
        mark = recorder.count; bridge.select(bin,activate:false)
        _ = try await recorder.wait(after:mark) { $0["selectedNode"] as? UInt32 == bin }
        mark = recorder.count; bridge.showFileTypeGroup("txt",page:0)
        let members = try await recorder.wait(after:mark) { ($0["fileTypeGraph"] as? [String:Any])?["selectedType"] as? String == "txt" }
        XCTAssertNil(members["selectedNode"])
        XCTAssertEqual(chart(members).filter { $0["kind"] as? String == "file" }.compactMap { $0["id"] as? UInt32 },[ids["leftNote"]!,ids["rightNote"]!])
        XCTAssertEqual((members["fileTypeGraph"] as? [String:Any])?["pages"] as? Int,1)
        // A retained filesystem selection is independent of the type page.
        mark = recorder.count; bridge.select(ids["sample"]!,activate:false)
        _ = try await recorder.wait(after:mark) { $0["selectedNode"] as? UInt32 == ids["sample"] }
        mark = recorder.count; bridge.showFileTypeGroup("",page:0)
        let all = try await recorder.wait(after:mark) { ($0["fileTypeGraph"] as? [String:Any])?["selectedType"] as? String == "" }
        XCTAssertEqual(all["selectedNode"] as? UInt32,ids["sample"])
        mark = recorder.count; bridge.showFileTypeGroup("txt",page:0)
        let retained = try await recorder.wait(after:mark) { ($0["fileTypeGraph"] as? [String:Any])?["selectedType"] as? String == "txt" }
        XCTAssertEqual(retained["selectedNode"] as? UInt32,ids["sample"])
        // Ranked mode returns the hierarchy chart.
        mark = recorder.count; bridge.setFileTypeMode(false)
        let restored = try await recorder.wait(after:mark) { $0["fileTypeGraph"] == nil && $0["listMode"] as? String == "ranked" }
        XCTAssertEqual(groups(restored),[])
        XCTAssertEqual(chart(restored).first?["id"] as? UInt32,0)
    }
    func testTypeGroupedChartFilesCarryTheirFolderPath() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        var environment = fixture.environment()
        environment.supportsFileTypeGrouping = true
        let recorder = SnapshotRecorder(), bridge = recorder.session(environment:environment)
        defer { bridge.shutdown(); withExtendedLifetime(recorder) {} }
        bridge.start(path:fixture.root.path,followLinks:false,crossVolumes:false)
        let initial = try await recorder.wait { $0["state"] as? String == "complete" }
        let ids = try workspaceIDs(initial)
        func chart(_ value: [String:Any]) -> [[String:Any]] { value["visualization"] as? [[String:Any]] ?? [] }
        func paths(_ value: [String:Any]) -> [UInt32:String] {
            Dictionary(uniqueKeysWithValues: chart(value).filter { $0["kind"] as? String == "file" }.compactMap { entry in
                (entry["id"] as? UInt32).map { ($0, entry["relativeParentPath"] as? String ?? "<none>") }
            })
        }
        // A type-grouped file's chart parent is its type group, so the entry
        // carries its own folder for the hover path (D14), in the overview and
        // on a type page; groups and the root carry none.
        var mark = recorder.count; bridge.setFileTypeMode(true)
        let grouped = try await recorder.wait(after:mark) { $0["fileTypeGraph"] != nil && !paths($0).isEmpty }
        XCTAssertEqual(paths(grouped), [ids["leftNote"]!:"left", ids["deepReport"]!:"left/deep",
            ids["rightNote"]!:"right", ids["sample"]!:""])
        XCTAssertTrue(chart(grouped).filter { $0["kind"] as? String != "file" }.allSatisfy { $0["relativeParentPath"] == nil })
        mark = recorder.count; bridge.showFileTypeGroup("txt",page:0)
        let members = try await recorder.wait(after:mark) { ($0["fileTypeGraph"] as? [String:Any])?["selectedType"] as? String == "txt" }
        XCTAssertEqual(paths(members), [ids["leftNote"]!:"left", ids["rightNote"]!:"right"])
        // The hierarchy chart keeps real parents and carries no folder path.
        mark = recorder.count; bridge.setFileTypeMode(false)
        let restored = try await recorder.wait(after:mark) { $0["fileTypeGraph"] == nil && $0["listMode"] as? String == "ranked" }
        XCTAssertTrue(chart(restored).allSatisfy { $0["relativeParentPath"] == nil })
    }
}

/// The wide tree in memory: a folder of 3,000 equal files beside two large
/// files, 3,004 nodes with the root. Gathered items resolve to no-op targets.
private func projectionReuseRoot() -> ScanRootToken {
    ScanRootToken {
        let payload = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: (0..<3_000).map { index in
                TraversalEntry(record: .init(displayName: "member-\(index)", kind: .regularFile,
                    reportedBytes: 4_096, inspectionIdentity: .init(high: 2, low: UInt64(index + 1))))
            })
        }
        return ResolvedScanRoot(record: .init(displayName: "gather", kind: .directory, reportedBytes: 0),
            directory: TraversalDirectory { _, _ in
                TraversalEnumeration(entries: [
                    TraversalEntry(record: .init(displayName: "payload", kind: .directory, reportedBytes: 0,
                        inspectionIdentity: .init(high: 1, low: 1)), directory: payload),
                    TraversalEntry(record: .init(displayName: "tail.txt", kind: .regularFile,
                        reportedBytes: 6 << 20, inspectionIdentity: .init(high: 1, low: 2))),
                    TraversalEntry(record: .init(displayName: "crafted", kind: .regularFile,
                        reportedBytes: 8 << 20, inspectionIdentity: .init(high: 1, low: 3))),
                ])
            }, metric: .providerReportedBytes, mediaClass: .localUnknown,
            inspection: InspectionResolver { _, _ in AdapterInspectionTarget {} })
    }
}

/// Each member of a snapshot as canonical JSON, but the scan's duration,
/// which each session measures for its own scan, and, in a contract-fixture
/// build, the scan generation, which carries each session's own UUID.
private func members(_ snapshot: [String: Any]) throws -> [String: Data] {
    var snapshot = snapshot
    snapshot["elapsedMilliseconds"] = nil
    snapshot["contractScanGeneration"] = nil
    return try snapshot.mapValues {
        try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed])
    }
}

extension FrontendSessionTests {
    /// On the 3,004-node wide tree, each publication of the
    /// recorded sequence (the map mounts, the types become ready, a
    /// selection, a Gather, a workspace change), then of type grouping, a type
    /// page, a sort and a focus change, equals member for member that of a
    /// session that projects every publication anew, and makes anew only the
    /// parts its change reaches.
    func testPublicationsReuseTheProjectionPartsTheirChangesLeaveUnchanged() async throws {
        var environment = FrontendEnvironment { _ in throw ScanStartError.unavailableRoot }
        environment.prepareMFT = { _, _ in FrontendPreparedScan(root: projectionReuseRoot()) }
        environment.prepareGathered = { _, _ in FrontendGatheredTarget { _, _, _ in } }
        // The Linux clients' presentation, which charts every node here.
        environment.supportsFileTypeGrouping = true
        environment.presentationDepth = PresentationPolicy.hierarchyDepth
        environment.presentationFraction = PresentationPolicy.smallObjectFraction
        let recorders = [SnapshotRecorder(), SnapshotRecorder()]
        let sessions = recorders.map { $0.session(environment: environment) }
        sessions[1].reusesProjections = false
        defer { sessions.forEach { $0.shutdown() }; withExtendedLifetime(recorders) {} }
        func compare(_ reusing: [String: Any], _ fresh: [String: Any], _ label: String) throws {
            let (left, right) = (try members(reusing), try members(fresh))
            let differing = Set(left.keys).union(right.keys).filter { left[$0] != right[$0] }.sorted()
            XCTAssertEqual(differing, [], "\(label): " + differing.map { key in
                [left[key], right[key]].map { String(decoding: ($0 ?? Data()).prefix(300), as: UTF8.self) }
                    .joined(separator: " (reusing) / ") + " (fresh)" }.joined(separator: "; "))
        }
        // Runs `command` in both sessions, waits for `done` in both, and
        // compares their publications since, pair by pair. `parts` are the
        // presentations and type values the reusing session made anew.
        func step(_ name: String, publications: Int, parts: (presentations: Int, typeValues: Int),
                  _ command: (FrontendSession, [String: Any]) throws -> Void,
                  until done: ([String: Any]) -> Bool) async throws -> [String: Any] {
            let marks = recorders.map(\.count)
            let before = sessions.map(\.projections)
            for (session, recorder) in zip(sessions, recorders) { try command(session, try recorder.last()) }
            for (recorder, mark) in zip(recorders, marks) { _ = try await recorder.wait(after: mark, seconds: 60, done) }
            let published = try zip(recorders, marks).map { try $0.values().dropFirst($1) }
            XCTAssertEqual(published.map(\.count), [publications, publications], name)
            for (index, pair) in zip(published[0], published[1]).enumerated() {
                try compare(pair.0, pair.1, "\(name), publication \(index + 1)")
            }
            let after = sessions.map(\.projections)
            XCTAssertEqual(after[0].presentations - before[0].presentations, parts.presentations, "\(name): presentations made")
            XCTAssertEqual(after[0].typeValues - before[0].typeValues, parts.typeValues, "\(name): type values made")
            XCTAssertEqual(after[1].presentations - before[1].presentations, publications, "\(name): fresh session")
            return try recorders[0].last()
        }
        func types(_ value: [String: Any]) -> [String: Any]? { value["treemapTypes"] as? [String: Any] }
        func workspace(_ value: [String: Any]) -> [String: Any]? { value["treeWorkspace"] as? [String: Any] }

        for session in sessions { session.start(path: "/gather", followLinks: false, crossVolumes: false, useMFT: true) }
        var complete: [[String: Any]] = []
        for recorder in recorders {
            complete.append(try await recorder.wait(seconds: 60) {
                $0["state"] as? String == "complete" && ($0["visualization"] as? [Any])?.count == 3_004 })
        }
        try compare(complete[0], complete[1], "complete")
        func id(_ name: String) throws -> UInt32 {
            try XCTUnwrap(rows(complete[0]).first { $0["name"] as? String == name }?["id"] as? UInt32, name)
        }
        let (payload, tail, crafted) = (try id("payload"), try id("tail.txt"), try id("crafted"))

        // The recorded sequence: the page and what follows from it are reused
        // throughout; the type values are made again when the types change.
        let ready = try await step("the map mounts, then its types are ready", publications: 2, parts: (0, 2),
            { session, _ in session.setTreeWorkspaceEnabled(true) },
            until: { types($0)?["phase"] as? String == "ready" })
        // No type is emphasized: no regions.
        XCTAssertNotNil(types(ready)); XCTAssertNil(types(ready)?["regions"])
        _ = try await step("a selection", publications: 1, parts: (0, 0),
            { session, _ in session.select(tail, activate: false) },
            until: { $0["selectedNode"] as? UInt32 == tail })
        _ = try await step("a Gather", publications: 1, parts: (0, 0),
            { session, _ in session.toggleGathered(payload, selectingTarget: false) },
            until: { gatheredItems($0).count == 1 })
        _ = try await step("a workspace change", publications: 1, parts: (0, 0),
            { session, last in
                XCTAssertTrue(session.treeCommand(1, node: payload, ascending: false, generation: try self.treeGeneration(last))) },
            until: { (workspace($0)?["expanded"] as? [Any])?.contains { $0 as? UInt32 == payload } == true })

        // Type grouping reuses its chart and members until the types change.
        let grouped = try await step("type grouping", publications: 1, parts: (0, 1),
            { session, _ in session.setFileTypeMode(true) },
            until: { $0["fileTypeGraph"] != nil })
        let type = try XCTUnwrap((grouped["fileTypes"] as? [[String: Any]])?.first?["type"] as? String)
        _ = try await step("a type page", publications: 1, parts: (0, 1),
            { session, _ in session.showFileTypeGroup(type, page: 0) },
            until: { ($0["fileTypeGraph"] as? [String: Any])?["selectedType"] as? String == type })
        _ = try await step("a selection beside the type page", publications: 1, parts: (0, 0),
            { session, _ in session.select(crafted, activate: false) },
            until: { $0["selectedNode"] as? UInt32 == crafted })
        _ = try await step("the hierarchy again", publications: 1, parts: (0, 1),
            { session, _ in session.setFileTypeMode(false) },
            until: { $0["fileTypeGraph"] == nil && $0["listMode"] as? String == "ranked" })

        // A query argument or the focus changes the page: all is made again.
        _ = try await step("a sort", publications: 1, parts: (1, 1),
            { session, _ in session.setSortAscending(true) },
            until: { $0["ascending"] as? Bool == true })
        _ = try await step("a focus change, then its types", publications: 2, parts: (1, 2),
            { session, _ in session.navigate(payload) },
            until: { types($0)?["root"] as? UInt32 == payload && types($0)?["phase"] as? String == "ready" })
    }

    /// On the 3,004-node wide tree, each publication of the
    /// recorded sequence (the map mounts, its types become ready, a selection,
    /// a Gather, a workspace change), then of an emphasized type, its clearing,
    /// type grouping, the hierarchy again and the Sunburst, carries the Treemap
    /// types' regions only while a type is emphasized in a ready summary (every
    /// client's read) and never their file counts (no client's), and otherwise
    /// equals, member for member, that of a session that sends them in every
    /// state, as before. Neither carries type mappings, which no client reads.
    /// Prints the bytes each publication kind saves.
    func testSnapshotsCarryTheTypeDataOnlyWhereAClientReadsIt() async throws {
        var environment = FrontendEnvironment { _ in throw ScanStartError.unavailableRoot }
        environment.prepareMFT = { _, _ in FrontendPreparedScan(root: projectionReuseRoot()) }
        environment.prepareGathered = { _, _ in FrontendGatheredTarget { _, _, _ in } }
        // The Linux clients' presentation, which charts every node here.
        environment.supportsFileTypeGrouping = true
        environment.presentationDepth = PresentationPolicy.hierarchyDepth
        environment.presentationFraction = PresentationPolicy.smallObjectFraction
        let recorders = [SnapshotRecorder(), SnapshotRecorder()]
        let sessions = recorders.map { $0.session(environment: environment) }
        sessions[1].omitsUnreadTypeData = false
        defer { sessions.forEach { $0.shutdown() }; withExtendedLifetime(recorders) {} }
        func types(_ value: [String: Any]) -> [String: Any]? { value["treemapTypes"] as? [String: Any] }
        var states = (regions: 0, neither: 0)
        // One publication of the omitting session against the full one's:
        // what the rules leave out is absent, the rest equal.
        func check(_ sent: [String: Any], _ full: [String: Any], _ label: String) throws {
            var expected = full
            XCTAssertNil(sent["fileTypeMappings"], "\(label): mappings sent")
            XCTAssertNil(full["fileTypeMappings"], "\(label): the full session's mappings")
            var regionsRead = false
            if var summary = types(full) {
                let regions = try XCTUnwrap(summary["regions"] as? [[String: Any]], "\(label): the full session's regions")
                regionsRead = summary["phase"] as? String == "ready" && summary["emphasizedType"] != nil
                XCTAssertEqual(types(sent)?["regions"] != nil, regionsRead, "\(label): regions sent")
                XCTAssertTrue(regions.allSatisfy { $0["matchingFiles"] != nil && $0["fileCount"] != nil }, label)
                summary["regions"] = regionsRead
                    ? regions.map { $0.filter { $0.key != "matchingFiles" && $0.key != "fileCount" } } : nil
                expected["treemapTypes"] = summary
            }
            // GTK fills its File Types list from every snapshot.
            XCTAssertNotNil(sent["fileTypes"] as? [Any], "\(label): the type rows")
            if regionsRead { states.regions += 1 } else { states.neither += 1 }
            let (left, right) = (try members(sent), try members(expected))
            let differing = Set(left.keys).union(right.keys).filter { left[$0] != right[$0] }.sorted()
            XCTAssertEqual(differing, [], "\(label): " + differing.map { key in
                [left[key], right[key]].map { String(decoding: ($0 ?? Data()).prefix(300), as: UTF8.self) }
                    .joined(separator: " (sent) / ") + " (expected)" }.joined(separator: "; "))
        }
        // Each publication's bytes in both sessions, and whether it carries the
        // Treemap types, whose regions the omitting session trims.
        var savings: [(kind: String, full: Int, sent: Int, types: Bool)] = []
        // Runs `command` in both sessions, waits for `done` in both, and
        // checks their publications since, pair by pair, named by `kinds`.
        func step(_ kinds: [String], _ command: (FrontendSession, [String: Any]) throws -> Void,
                  until done: ([String: Any]) -> Bool) async throws -> [String: Any] {
            let marks = recorders.map(\.count)
            for (session, recorder) in zip(sessions, recorders) { try command(session, try recorder.last()) }
            for (recorder, mark) in zip(recorders, marks) { _ = try await recorder.wait(after: mark, seconds: 60, done) }
            let published = try zip(recorders, marks).map { try $0.values().dropFirst($1) }
            let sizes = zip(recorders, marks).map { Array($0.byteCounts().dropFirst($1)) }
            XCTAssertEqual(published.map(\.count), [kinds.count, kinds.count], kinds.joined(separator: ", "))
            for (index, kind) in kinds.enumerated() where index < min(published[0].count, published[1].count) {
                let full = published[1][published[1].startIndex + index]
                try check(published[0][published[0].startIndex + index], full, kind)
                savings.append((kind, sizes[1][index], sizes[0][index], types(full) != nil))
            }
            return try recorders[0].last()
        }

        for session in sessions { session.start(path: "/gather", followLinks: false, crossVolumes: false, useMFT: true) }
        var complete: [[String: Any]] = []
        for recorder in recorders {
            complete.append(try await recorder.wait(seconds: 60) {
                $0["state"] as? String == "complete" && ($0["visualization"] as? [Any])?.count == 3_004 })
        }
        try check(complete[0], complete[1], "the scan complete")
        savings.append(("the scan complete", recorders[1].byteCounts().last ?? 0, recorders[0].byteCounts().last ?? 0,
                        types(complete[1]) != nil))
        func id(_ name: String) throws -> UInt32 {
            try XCTUnwrap(rows(complete[0]).first { $0["name"] as? String == name }?["id"] as? UInt32, name)
        }
        let (payload, tail) = (try id("payload"), try id("tail.txt"))
        let ready = try await step(["the map mounts (A)", "its types are ready (B)"],
            { session, _ in session.setTreeWorkspaceEnabled(true) },
            until: { types($0)?["phase"] as? String == "ready" })
        _ = try await step(["a selection"], { session, _ in session.select(tail, activate: false) },
            until: { $0["selectedNode"] as? UInt32 == tail })
        _ = try await step(["a Gather"], { session, _ in session.toggleGathered(payload, selectingTarget: false) },
            until: { gatheredItems($0).count == 1 })
        _ = try await step(["a workspace change"], { session, last in
                XCTAssertTrue(session.treeCommand(1, node: payload, ascending: false, generation: try self.treeGeneration(last))) },
            until: { (($0["treeWorkspace"] as? [String: Any])?["expanded"] as? [Any])?.contains { $0 as? UInt32 == payload } == true })
        let generation = try XCTUnwrap((types(ready)?["generation"] as? String).flatMap(UInt64.init))
        _ = try await step(["a type emphasized"],
            { session, _ in XCTAssertTrue(session.emphasizeFileType("txt", generation: generation)) },
            until: { types($0)?["emphasizedType"] as? String == "txt" })
        _ = try await step(["the emphasis cleared"],
            { session, _ in XCTAssertTrue(session.emphasizeFileType(nil, generation: generation)) },
            until: { types($0) != nil && types($0)?["emphasizedType"] == nil })
        _ = try await step(["type grouping"], { session, _ in session.setFileTypeMode(true) },
            until: { $0["fileTypeGraph"] != nil })
        _ = try await step(["the hierarchy again"], { session, _ in session.setFileTypeMode(false) },
            until: { $0["fileTypeGraph"] == nil && $0["listMode"] as? String == "ranked" })
        _ = try await step(["the Sunburst"], { session, _ in session.setTreeWorkspaceEnabled(false) },
            until: { $0["treeWorkspace"] == nil && types($0) == nil })
        // Each rule's states were reached.
        XCTAssertEqual(states.regions, 1)
        for saving in savings {
            if saving.types { XCTAssertGreaterThan(saving.full, saving.sent, saving.kind) }
            print("Treemap types bytes: \(saving.kind): \(saving.full) as before, \(saving.sent) sent, "
                + "\(saving.full - saving.sent) saved (" + String(format: "%.1f", 100 * Double(saving.full - saving.sent) / Double(saving.full)) + "%)")
        }
    }

    /// Two runs of one sequence on the wide tree, side by side,
    /// publish the same gathered coverage lists, in node order: those of a
    /// Gather, the shown nodes it covers; in its folder, with the synthetic
    /// item below it; and after its run, which operated on them too.
    func testTwoRunsOfOneSequencePublishTheSameCoverageListsInNodeOrder() async throws {
        var environment = FrontendEnvironment { _ in throw ScanStartError.unavailableRoot }
        environment.prepareMFT = { _, _ in FrontendPreparedScan(root: projectionReuseRoot()) }
        environment.prepareGathered = { _, _ in FrontendGatheredTarget { _, _, _ in } }
        // The Linux clients' presentation: the chart shows every node here;
        // in the folder, the list shows its files as one synthetic item.
        environment.presentationDepth = PresentationPolicy.hierarchyDepth
        environment.presentationFraction = PresentationPolicy.smallObjectFraction
        let recorders = [SnapshotRecorder(), SnapshotRecorder()]
        let sessions = recorders.map { $0.session(environment: environment) }
        defer { sessions.forEach { $0.shutdown() }; withExtendedLifetime(recorders) {} }
        // Runs `command` in both sessions, waits for `done` in both, and keeps
        // each one's covered and operated lists, named after `name`.
        var lists: [(name: String, runs: [[UInt32]])] = []
        func step(_ name: String, _ command: (FrontendSession) -> Void,
                  until done: ([String: Any]) -> Bool) async throws {
            let marks = recorders.map(\.count)
            sessions.forEach(command)
            var published: [[[UInt32]]] = []
            for (recorder, mark) in zip(recorders, marks) {
                let snapshot = try await recorder.wait(after: mark, seconds: 60, done)
                let gathered = try XCTUnwrap(snapshot["gathered"] as? [String: Any], name)
                published.append(try ["covered", "operated"].map { key in
                    try (gathered[key] as? [Any] ?? []).map { try XCTUnwrap($0 as? UInt32, name) }
                })
            }
            lists.append(("covered \(name)", published.map { $0[0] }))
            lists.append(("operated \(name)", published.map { $0[1] }))
        }

        for session in sessions { session.start(path: "/gather", followLinks: false, crossVolumes: false, useMFT: true) }
        var complete: [[String: Any]] = []
        for recorder in recorders {
            complete.append(try await recorder.wait(seconds: 60) {
                $0["state"] as? String == "complete" && ($0["visualization"] as? [Any])?.count == 3_004 })
        }
        let payload = try XCTUnwrap(rows(complete[0]).first { $0["name"] as? String == "payload" }?["id"] as? UInt32)
        try await step("after the Gather", { $0.toggleGathered(payload, selectingTarget: false) },
            until: { gatheredItems($0).count == 1 })
        try await step("in the folder", { $0.navigate(payload) },
            until: { $0["focusedNode"] as? UInt32 == payload && rows($0).contains { $0["aggregate"] as? Bool == true } })
        try await step("after the run", { $0.runGathered(action: "trash", destination: nil) },
            until: { gatheredItems($0).first?["status"] as? String == "succeeded"
                && ($0["gathered"] as? [String: Any])?["running"] as? Bool == false })

        // The folder and its 3,000 files; in the folder, the list's synthetic
        // item too, whose display ID follows every node's.
        XCTAssertEqual(lists.map(\.runs[0].count), [3_001, 0, 3_002, 0, 3_002, 3_002])
        XCTAssertEqual(lists.map { list in list.runs[0].count(where: { $0 >= 3_004 }) }, [0, 0, 1, 0, 1, 1])
        for (name, runs) in lists {
            XCTAssertTrue(runs[0] == runs[1], "\(name): the two runs differ")
            for (index, values) in runs.enumerated() {
                XCTAssertTrue(values == values.sorted(), "\(name), run \(index + 1): not in node order")
            }
        }
    }

    /// A coverage query that fails is reported, as a failed
    /// presentation query is, not published as nothing covered. The Gather's
    /// coverage query is held while the service replaces the session's scan,
    /// so the query finds no scan.
    func testAFailedCoverageQueryIsReportedNotPublishedAsNothingCovered() async throws {
        let fixture = try FrontendFixture(); defer { fixture.remove() }
        let hold = InspectionGate()
        let service = ScanService(suspensionProbe: { if $0 == .gatheredCoverage { await hold.wait() } })
        var environment = fixture.environment()
        // The preparation notes the scan it prepares the item in.
        environment.prepareGathered = { target, _ in
            fixture.probe.noteOperation(String(target.scan.rawValue))
            return FrontendGatheredTarget { _, _, _ in }
        }
        let recorder = SnapshotRecorder()
        let session = FrontendSession(environment: environment, callback: recordSnapshot,
            context: recorder.context, service: service)
        defer { session.shutdown(); hold.release(); withExtendedLifetime(recorder) {} }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let complete = try await recorder.wait { $0["state"] as? String == "complete" && names($0).contains("folder") }
        let folder = try XCTUnwrap(rows(complete).first { $0["name"] as? String == "folder" }?["id"] as? UInt32)
        let mark = recorder.count
        session.toggleGathered(folder)
        try await waitUntil { hold.entered }
        let scan = try XCTUnwrap(fixture.probe.operations.first.flatMap(UInt64.init).map(ScanID.init(rawValue:)))
        let replacement = try await service.startScan(ScanRequest(root: fixture.token(path: fixture.root.path)),
            replacing: scan)
        hold.release()
        // The first publication with the item, the one its coverage query made.
        _ = try await recorder.wait(after: mark) { gatheredItems($0).count == 1 }
        let published = try XCTUnwrap(recorder.values().dropFirst(mark).first { gatheredItems($0).count == 1 })
        XCTAssertEqual(published["error"] as? String, "unknownScan")
        let message = try XCTUnwrap(published["errorMessage"] as? [String: Any])
        XCTAssertEqual(message["key"] as? String, "scan.failed-detail")
        XCTAssertEqual(((message["messages"] as? [String: Any])?["detail"] as? [String: Any])?["key"] as? String,
            "query.error.scan-unavailable")
        await service.cancelScanAndWait(replacement.id)
    }

    /// A tree item's actions or details query that fails is
    /// reported as the session's error, as a failed activation is, and still
    /// answered, with no actions or path. The service replaces the session's
    /// scan without telling it, so the query finds no scan. A selection that
    /// is no scan node has no actions or path either, and that is no failure.
    func testAFailedTreeItemQueryIsReportedAndStillAnswered() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        func types(_ value: [String: Any]) -> [String: Any] { value["treemapTypes"] as? [String: Any] ?? [:] }
        for details in [false, true] {
            let name = details ? "details" : "actions"
            let service = ScanService()
            let recorder = SnapshotRecorder(), reply = SnapshotRecorder()
            let bridge = FrontendSession(environment: fixture.environment(), callback: recordSnapshot,
                context: recorder.context, service: service)
            defer { bridge.shutdown(); withExtendedLifetime((recorder, reply)) {} }
            func select(_ node: UInt32, generation: UInt64) async throws {
                let mark = recorder.count
                XCTAssertTrue(bridge.treeCommand(2, node: node, ascending: false, generation: generation), name)
                _ = try await recorder.wait(after: mark) {
                    ($0["treeWorkspace"] as? [String: Any])?["selected"] as? UInt32 == node
                }
            }
            func ask(_ node: UInt32, generation: UInt64, request: UInt64) async throws -> [String: Any] {
                XCTAssertTrue(details
                    ? bridge.treeItemDetails(node: node, generation: generation, request: request,
                        callback: recordSnapshot, context: reply.context)
                    : bridge.treeItemActions(node: node, generation: generation, request: request,
                        callback: recordSnapshot, context: reply.context), name)
                return try await reply.wait { $0["request"] as? String == String(request) }
            }
            bridge.setTreeWorkspaceEnabled(true)
            bridge.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
            let ready = try await recorder.wait {
                $0["state"] as? String == "complete" && types($0)["phase"] as? String == "ready"
            }
            let note = try XCTUnwrap(workspaceIDs(ready)["leftNote"]), generation = try treeGeneration(ready)
            let group: UInt32 = 1_000_000
            try await select(group, generation: generation)
            var requests = bridge.immediateRefreshRequests
            let none = try await ask(group, generation: generation, request: 701)
            XCTAssertNil(none["item"], name)
            XCTAssertNil(none["path"], name)
            XCTAssertEqual(bridge.immediateRefreshRequests, requests, "\(name): a group reports no failure")
            try await select(note, generation: generation)
            let scan = try XCTUnwrap(((ready["treeWorkspace"] as? [String: Any])?["scan"] as? String)
                .flatMap(UInt64.init).map(ScanID.init(rawValue:)))
            let replacement = try await service.startScan(ScanRequest(root: fixture.token(path: fixture.root.path)),
                replacing: scan)
            let mark = recorder.count
            requests = bridge.immediateRefreshRequests
            let failed = try await ask(note, generation: generation, request: 702)
            XCTAssertNil(failed["item"], name)
            XCTAssertNil(failed["path"], name)
            if !details { XCTAssertEqual(failed["flags"] as? Int, 0) }
            XCTAssertEqual(bridge.immediateRefreshRequests, requests + 1, "\(name): the failure asks for a publication")
            let published = try await recorder.wait(after: mark) { $0["error"] != nil }
            XCTAssertEqual(published["error"] as? String, "unknownScan", name)
            let message = try XCTUnwrap(published["errorMessage"] as? [String: Any], name)
            XCTAssertEqual(message["key"] as? String, "scan.failed-detail", name)
            XCTAssertEqual(((message["messages"] as? [String: Any])?["detail"] as? [String: Any])?["key"] as? String,
                "query.error.scan-unavailable", name)
            await service.cancelScanAndWait(replacement.id)
        }
    }

    /// A reply that fails to encode, a programming error, is
    /// reported as the session's error, which the next publication shows
    /// with the results, and answered in its failed form (an error, or no
    /// actions or path) rather than dropped. The session throws the test's
    /// fault in place of each reply's encoding.
    func testAReplyThatFailsToEncodeIsReportedAndAnsweredInItsFailedForm() async throws {
        let fixture = try workspaceFixture(); defer { fixture.remove() }
        let fault = EncodingError.invalidValue(0, .init(codingPath: [], debugDescription: "test fault"))
        let recorder = SnapshotRecorder(), reply = SnapshotRecorder()
        let bridge = FrontendSession(environment: fixture.environment(), callback: recordSnapshot,
            context: recorder.context, replyEncodingFault: fault)
        defer { bridge.shutdown(); withExtendedLifetime((recorder, reply)) {} }
        func types(_ value: [String: Any]) -> [String: Any] { value["treemapTypes"] as? [String: Any] ?? [:] }
        func detail(_ message: Any?) -> [String: Any]? {
            ((message as? [String: Any])?["messages"] as? [String: Any])?["detail"] as? [String: Any]
        }
        // Each reply comes, in its failed form, after asking for the
        // publication that reports its failure.
        func answer(_ name: String, request: UInt64, _ ask: (UInt64) -> Bool) async throws -> [String: Any] {
            let requests = bridge.immediateRefreshRequests
            XCTAssertTrue(ask(request), name)
            let value = try await reply.wait {
                (($0["request"] as? String).flatMap(UInt64.init) ?? $0["request"] as? UInt64) == request
            }
            XCTAssertEqual(bridge.immediateRefreshRequests, requests + 1, name)
            return value
        }
        bridge.setTreeWorkspaceEnabled(true)
        bridge.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        let ready = try await recorder.wait {
            $0["state"] as? String == "complete" && types($0)["phase"] as? String == "ready"
        }
        let note = try XCTUnwrap(workspaceIDs(ready)["leftNote"]), generation = try treeGeneration(ready)
        let mark = recorder.count
        XCTAssertTrue(bridge.treeCommand(2, node: note, ascending: false, generation: generation))
        _ = try await recorder.wait(after: mark) { ($0["treeWorkspace"] as? [String: Any])?["selected"] as? UInt32 == note }
        for (reveal, request) in [(false, UInt64(801)), (true, 802)] {
            let name = reveal ? "reveal" : "children"
            let failed = try await answer(name, request: request) {
                bridge.treeQuery(node: 0, next: false, reveal: reveal, generation: generation, request: $0,
                    callback: recordSnapshot, context: reply.context)
            }
            XCTAssertEqual((failed["rows"] as? [Any])?.count, 0, name)
            XCTAssertEqual(failed["error"] as? String, String(describing: fault), name)
            XCTAssertEqual((failed["errorMessage"] as? [String: Any])?["key"] as? String,
                reveal ? "tree.reveal-failed" : "tree.failed-detail", name)
            XCTAssertEqual(detail(failed["errorMessage"])?["key"] as? String, "error.internal", name)
        }
        let actions = try await answer("actions", request: 803) {
            bridge.treeItemActions(node: note, generation: generation, request: $0,
                callback: recordSnapshot, context: reply.context)
        }
        XCTAssertEqual(actions["flags"] as? Int, 0)
        XCTAssertNil(actions["item"])
        let details = try await answer("details", request: 804) {
            bridge.treeItemDetails(node: note, generation: generation, request: $0,
                callback: recordSnapshot, context: reply.context)
        }
        XCTAssertNil(details["path"])
        XCTAssertNil(details["item"])
        let inspection = try await answer("inspection", request: 805) {
            bridge.inspect(note, request: $0, callback: recordSnapshot, context: reply.context)
            return true
        }
        XCTAssertNil(inspection["path"])
        XCTAssertEqual((inspection["errorMessage"] as? [String: Any])?["key"] as? String, "operation.inspect-item")
        XCTAssertEqual(detail(inspection["errorMessage"])?["key"] as? String, "error.internal")
        // The session's error, published with the results.
        let published = try await recorder.wait(after: mark) { $0["error"] != nil }
        XCTAssertEqual(published["error"] as? String, String(describing: fault))
        XCTAssertEqual((published["errorMessage"] as? [String: Any])?["key"] as? String, "scan.failed-detail")
        XCTAssertEqual(detail(published["errorMessage"])?["key"] as? String, "error.internal")
        XCTAssertFalse(rows(published).isEmpty)
    }

    /// A snapshot that fails to encode, a programming error, is
    /// reported as the session's error and published in the error form a
    /// failed query takes (the error, no results) instead of not at all; the
    /// next publication carries the error with the results. If the error form
    /// fails to encode too, its failure stays the session's error for the
    /// next publication, and nothing retries. The session asks the test,
    /// before each snapshot's encoding, for a fault to throw in its place.
    func testASnapshotThatFailsToEncodeIsReportedAndPublishedAsAnError() async throws {
        let fixture = try FrontendFixture(); defer { fixture.remove() }
        let faults = EncodingFaults(), recorder = SnapshotRecorder()
        let session = FrontendSession(environment: fixture.environment(), callback: recordSnapshot,
            context: recorder.context, snapshotEncodingFault: { faults.next() })
        defer { session.shutdown(); withExtendedLifetime(recorder) {} }
        func fault(_ name: String) -> EncodingError {
            .invalidValue(0, .init(codingPath: [], debugDescription: "\(name) fault"))
        }
        func detail(_ value: [String: Any]) -> String? {
            let message = value["errorMessage"] as? [String: Any]
            return ((message?["messages"] as? [String: Any])?["detail"] as? [String: Any])?["key"] as? String
        }
        func isErrorForm(_ value: [String: Any]) -> Bool { value["revision"] as? Int == 0 && rows(value).isEmpty }
        func published(after mark: Int) throws -> [[String: Any]] { Array(try recorder.values().dropFirst(mark)) }
        session.start(path: fixture.root.path, followLinks: false, crossVolumes: false)
        _ = try await recorder.wait { $0["state"] as? String == "complete" && names($0).contains("folder") }

        // A results snapshot that fails is published in its error form.
        let first = fault("first")
        var mark = recorder.count
        faults.arm([first])
        session.clearSelection()
        try await waitUntil { (try? published(after: mark).contains(where: isErrorForm)) == true }
        let form = try XCTUnwrap(published(after: mark).first(where: isErrorForm))
        XCTAssertEqual(form["error"] as? String, String(describing: first))
        XCTAssertEqual((form["errorMessage"] as? [String: Any])?["key"] as? String, "scan.failed-detail")
        XCTAssertEqual(detail(form), "error.internal")
        XCTAssertEqual(form["state"] as? String, "complete")
        // The next publication carries the error with the results.
        mark = recorder.count
        session.clearSelection()
        let next = try await recorder.wait(after: mark) { !rows($0).isEmpty }
        XCTAssertEqual(next["error"] as? String, String(describing: first))
        XCTAssertEqual(detail(next), "error.internal")

        // An error form that fails too publishes nothing and is not retried;
        // its failure is the error the next publication carries.
        let second = fault("second"), third = fault("third")
        mark = recorder.count
        faults.arm([second, third])
        session.clearSelection()
        try await waitUntil { faults.remaining == 0 }
        session.clearSelection()
        let later = try await recorder.wait(after: mark) { $0["error"] as? String == String(describing: third) }
        XCTAssertFalse(rows(later).isEmpty)
        XCTAssertFalse(try published(after: mark).contains(where: isErrorForm), "the failed error form is not retried")
        XCTAssertFalse(try published(after: mark).contains { $0["error"] as? String == String(describing: second) })
    }
}
