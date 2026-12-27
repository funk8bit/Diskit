import CFrontendBridgeTestSupport
import DiskitFrontendCore
import Foundation
import XCTest
#if os(Windows)
import DiskitScanner
import DiskitWindowsAdapter
import WinSDK
#endif

/// Registered only on Linux/Windows. Calls exported C symbols using the shipping
/// header and native adapter; a macOS core pass cannot certify this boundary.
final class FrontendCIntegrationTests: XCTestCase, @unchecked Sendable {
    func testConsumingReplacementRetainsPreferencesThroughCInterface() async throws {
        let old = NativeRecorder(), next = NativeRecorder()
        let session = try XCTUnwrap(du_frontend_create_replacing(nil, nativeRecord, old.context))
        let initial = try await old.wait { $0["state"] as? String == "idle" }
        XCTAssertEqual(initial["ascending"] as? Bool, false)
        XCTAssertEqual(initial["listMode"] as? String, "ranked")
        du_frontend_sort(session, true)
        du_frontend_file_type_mode(session, true)
        let replacement = try XCTUnwrap(du_frontend_create_replacing(session, nativeRecord, next.context))
        // The original handle was consumed; only destroy the replacement.
        defer { du_frontend_destroy(replacement); withExtendedLifetime((old, next)) {} }
        let idle = try await next.wait { $0["state"] as? String == "idle" }
        XCTAssertEqual(idle["ascending"] as? Bool, true)
        XCTAssertEqual(idle["listMode"] as? String, "fileType")
        XCTAssertNil(idle["selectedNode"])
        XCTAssertTrue((idle["list"] as? [Any])?.isEmpty == true)
    }

    func testNativeScanCommandsWorkspaceAndDestroyThroughCInterface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-c-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: 8192).write(to: root.appendingPathComponent("one.bin"))
        // Contexts are unretained: the teardown owns every recorder, the reply's
        // too, until destroy returns, so a throwing wait cannot free one early.
        let snapshots = NativeRecorder(), reply = NativeRecorder()
        let session = try XCTUnwrap(du_frontend_create(nativeRecord, snapshots.context))
        defer { du_frontend_destroy(session); withExtendedLifetime((snapshots, reply)) {} }
        du_frontend_tree_workspace(session, true)
        root.path.withCString { du_frontend_start(session, $0, false, false) }
        let complete = try await snapshots.wait { $0["state"] as? String == "complete" }
        XCTAssertEqual(complete["metric"] as? String, "allocated")
        let rows = try XCTUnwrap(complete["list"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["name"] as? String }, ["one.bin"])
        let node = try XCTUnwrap(rows.first?["id"] as? UInt32)
        du_frontend_select(session, node, false)
        du_frontend_sort(session, true)
        _ = try await snapshots.wait { $0["ascending"] as? Bool == true && $0["selectedNode"] as? UInt32 == node }
        let workspace = try XCTUnwrap(complete["treeWorkspace"] as? [String: Any])
        let generation = try XCTUnwrap((workspace["generation"] as? String).flatMap(UInt64.init))
        XCTAssertFalse(du_frontend_tree_command(session, 99, node, false, generation))
        XCTAssertTrue(du_frontend_tree_query(session, 0, false, false, generation, 91, nativeRecord, reply.context))
        let page = try await reply.wait { $0["request"] as? String == "91" }
        XCTAssertEqual((page["rows"] as? [[String: Any]])?.first?["name"] as? String, "one.bin")
        du_frontend_clear_selection(session)
        _ = try await snapshots.wait { $0["selectedNode"] == nil }
        du_frontend_file_type_mode(session, true)
        _ = try await snapshots.wait { $0["listMode"] as? String == "fileType" && $0["fileTypeState"] as? String == "ready" }
        du_frontend_snapshot_presented(session)
    }

    func testNonUTF8StartPathIsRefusedNotRepairedThroughCInterface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-c-\(UUID().uuidString)")
        // The folder a U+FFFD repair of "caf\xE9" would name. It exists, so a
        // repaired start would scan it instead of failing.
        let repaired = root.appendingPathComponent("caf\u{FFFD}")
        try FileManager.default.createDirectory(at: repaired, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: 4096).write(to: repaired.appendingPathComponent("wrong.bin"))
        let snapshots = NativeRecorder()
        let session = try XCTUnwrap(du_frontend_create(nativeRecord, snapshots.context))
        defer { du_frontend_destroy(session); withExtendedLifetime(snapshots) {} }
        #if os(Windows)
        let parent = root.path.replacingOccurrences(of: "/", with: "\\") + "\\"
        #else
        let parent = root.path + "/"
        #endif
        let bytes = Array(parent.utf8) + Array("caf".utf8) + [0xE9, 0]
        bytes.map { CChar(bitPattern: $0) }.withUnsafeBufferPointer { du_frontend_start(session, $0.baseAddress, false, false) }
        let failed = try await snapshots.wait { $0["state"] as? String == "failed" }
        XCTAssertEqual(failed["error"] as? String, FrontendUnrepresentablePathError().description)
        XCTAssertTrue((failed["list"] as? [Any])?.isEmpty == true)
    }

#if os(Linux)
    func testNonUTF8MoveDestinationIsRefusedNotRepairedThroughCInterface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-c-\(UUID().uuidString)")
        let source = root.appendingPathComponent("source")
        let repaired = root.appendingPathComponent("destination/caf\u{FFFD}")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repaired, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: 4096).write(to: source.appendingPathComponent("item.bin"))
        let snapshots = NativeRecorder()
        let session = try XCTUnwrap(du_frontend_create(nativeRecord, snapshots.context))
        defer { du_frontend_destroy(session); withExtendedLifetime(snapshots) {} }
        source.path.withCString { du_frontend_start(session, $0, false, false) }
        let complete = try await snapshots.wait { $0["state"] as? String == "complete" }
        let node = try XCTUnwrap((complete["list"] as? [[String: Any]])?.first?["id"] as? UInt32)
        du_frontend_gather_toggle(session, node)
        _ = try await snapshots.wait { (($0["gathered"] as? [String: Any])?["items"] as? [Any])?.count == 1 }
        let bytes = Array(root.appendingPathComponent("destination").path.utf8) + Array("/caf".utf8) + [0xE9, 0]
        bytes.map { CChar(bitPattern: $0) }.withUnsafeBufferPointer { destination in
            "move".withCString { du_frontend_gather_run(session, $0, destination.baseAddress) }
        }
        let refused = try await snapshots.wait {
            ($0["gathered"] as? [String: Any])?["error"] as? String == FrontendUnrepresentablePathError().description
        }
        XCTAssertEqual(refused["state"] as? String, "complete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.appendingPathComponent("item.bin").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: repaired.path), [])
    }
#endif

#if os(Windows)
    func testWindowsInspectionPathsAndFileTypeGroupingThroughCInterface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-c-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: 4096).write(to: root.appendingPathComponent("nested/one.txt"))
        try Data(repeating: 0x61, count: 8192).write(to: root.appendingPathComponent("two.bin"))
        let rootPath = root.path.replacingOccurrences(of: "/", with: "\\")
        // As above: the teardown owns the inspection recorders until destroy returns.
        let snapshots = NativeRecorder(), inspections = [NativeRecorder(), NativeRecorder()]
        let session = try XCTUnwrap(du_frontend_create(nativeRecord, snapshots.context))
        defer { du_frontend_destroy(session); withExtendedLifetime((snapshots, inspections)) {} }
        rootPath.withCString { du_frontend_start(session, $0, false, false) }
        let complete = try await snapshots.wait { $0["state"] as? String == "complete" }
        let rows = try XCTUnwrap(complete["list"] as? [[String: Any]])
        let file = try XCTUnwrap(rows.first { $0["name"] as? String == "one.txt" }?["id"] as? UInt32)
        // The native adapter turns revalidated retained components into a shell path.
        for (inspection, (request, node, expected)) in zip(
            inspections, [(UInt64(7), file, rootPath + "\\nested\\one.txt"), (8, 0, rootPath)]) {
            du_frontend_inspect(session, node, request, nativeRecord, inspection.context)
            let result = try await inspection.wait { $0["request"] as? UInt64 == request }
            XCTAssertEqual(result["path"] as? String, expected)
        }
        func groups(_ value: [String: Any]) -> [String] {
            (value["visualization"] as? [[String: Any]] ?? [])
                .filter { $0["kind"] as? String == "fileTypeGroup" }.compactMap { $0["name"] as? String }
        }
        // File Type mode groups the Sunburst as well as the Treemap workspace
        // (D8 decision): no workspace is enabled here.
        du_frontend_file_type_mode(session, true)
        let grouped = try await snapshots.wait { $0["fileTypeGraph"] != nil && !groups($0).isEmpty }
        XCTAssertEqual(groups(grouped), ["bin", "txt"])
        "txt".withCString { du_frontend_file_type_group(session, $0, 0) }
        _ = try await snapshots.wait { ($0["fileTypeGraph"] as? [String: Any])?["selectedType"] as? String == "txt" }
        du_frontend_file_type_mode(session, false)
        let restored = try await snapshots.wait { $0["fileTypeGraph"] == nil && $0["listMode"] as? String == "ranked" }
        XCTAssertEqual(groups(restored), [])
    }

    func testWindowsGatherMovesAndDeletesThroughCInterface() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-c-\(UUID().uuidString)")
        let root = base.appendingPathComponent("scanned"), destination = base.appendingPathComponent("destination")
        let nested = root.appendingPathComponent("nested é")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data(repeating: 0x61, count: 8192).write(to: nested.appendingPathComponent("moved.txt"))
        try Data(repeating: 0x62, count: 4096).write(to: root.appendingPathComponent("deleted.txt"))
        let snapshots = NativeRecorder()
        let session = try XCTUnwrap(du_frontend_create(nativeRecord, snapshots.context))
        defer { du_frontend_destroy(session); withExtendedLifetime(snapshots) {} }
        root.path.replacingOccurrences(of: "/", with: "\\").withCString { du_frontend_start(session, $0, false, false) }
        let complete = try await snapshots.wait { $0["state"] as? String == "complete" }
        let rows = try XCTUnwrap(complete["list"] as? [[String: Any]])
        func node(_ name: String) throws -> UInt32 {
            try XCTUnwrap(rows.first { $0["name"] as? String == name }?["id"] as? UInt32)
        }
        func gathered(_ value: [String: Any]) -> [String: Any] { value["gathered"] as? [String: Any] ?? [:] }
        func items(_ value: [String: Any]) -> [[String: Any]] { gathered(value)["items"] as? [[String: Any]] ?? [] }

        du_frontend_gather_toggle(session, try node("moved.txt"))
        let added = try await snapshots.wait { items($0).count == 1 }
        // Display names, not raw UTF-16 components decoded as UTF-8.
        XCTAssertEqual(items(added).first?["relativeParentPath"] as? String, "nested é")
        "move".withCString { action in
            destination.path.replacingOccurrences(of: "/", with: "\\").withCString {
                du_frontend_gather_run(session, action, $0)
            }
        }
        _ = try await snapshots.wait { gathered($0)["running"] as? Bool == false && items($0).first?["status"] as? String == "succeeded" }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("moved.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nested.appendingPathComponent("moved.txt").path))

        // Run stays available on the stale snapshot; Delete waits for its
        // confirmation.
        du_frontend_gather_clear(session)
        du_frontend_gather_toggle(session, try node("deleted.txt"))
        _ = try await snapshots.wait { items($0).first?["name"] as? String == "deleted.txt" }
        "delete".withCString { du_frontend_gather_run(session, $0, nil) }
        let prompted = try await snapshots.wait { (gathered($0)["prompt"] as? [String: Any])?["kind"] as? String == "delete" }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("deleted.txt").path))
        let prompt = try XCTUnwrap((gathered(prompted)["prompt"] as? [String: Any])?["id"] as? UInt64)
        "delete".withCString { du_frontend_gather_decide(session, prompt, $0, false) }
        _ = try await snapshots.wait { gathered($0)["running"] as? Bool == false && items($0).first?["status"] as? String == "succeeded" }
        XCTAssertFalse(du_frontend_gather_running(session))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("deleted.txt").path))
    }

    func testWindowsPresentsTheSharedHierarchyDepthThroughCInterface() async throws {
        // Seven nested levels: deeper than the former Windows depth 4, within
        // the shared depth 12 of Linux and macOS.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-c-\(UUID().uuidString)")
        var directory = root
        for level in 1...7 { directory.appendPathComponent("l\(level)") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: 65536).write(to: directory.appendingPathComponent("deep.bin"))
        let snapshots = NativeRecorder()
        let session = try XCTUnwrap(du_frontend_create(nativeRecord, snapshots.context))
        defer { du_frontend_destroy(session); withExtendedLifetime(snapshots) {} }
        root.path.replacingOccurrences(of: "/", with: "\\").withCString { du_frontend_start(session, $0, false, false) }
        let complete = try await snapshots.wait { $0["state"] as? String == "complete" }
        let items = try XCTUnwrap(complete["visualization"] as? [[String: Any]])
        let deep = try XCTUnwrap(items.first { $0["name"] as? String == "deep.bin" })
        XCTAssertEqual(deep["depth"] as? Int, 8)
        XCTAssertTrue(items.allSatisfy { ($0["hiddenDepth"] as? Int ?? 0) == 0 })
    }

    func testMFTStartNamesTheRootOpenErrorThroughCInterface() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-c-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let parent = base.path.replacingOccurrences(of: "/", with: "\\")
        // The root's open failure reads as an ordinary scan's: a name
        // Windows refuses carries the system's text, a missing folder the plain
        // message. Both fail before the raw volume read, so no elevation is needed.
        let cases: [(String, ScanStartError)] = [
            ("bad<name", .unavailableRootDetail(WindowsSystemError(code: DWORD(ERROR_INVALID_NAME)).productMessage)),
            ("missing", .unavailableRoot),
        ]
        for (name, expected) in cases {
            let snapshots = NativeRecorder()
            let session = try XCTUnwrap(du_frontend_create(nativeRecord, snapshots.context))
            defer { du_frontend_destroy(session); withExtendedLifetime(snapshots) {} }
            (Array((parent + "\\" + name).utf16) + [0]).withUnsafeBufferPointer { du_frontend_start_mft(session, $0.baseAddress) }
            let failed = try await snapshots.wait { $0["state"] as? String == "failed" }
            XCTAssertEqual(failed["error"] as? String, String(describing: expected), name)
        }
    }

    func testMFTStartOpensARootWithAnUnpairedSurrogateThroughCInterface() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("diskit-c-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // An elevated process would go on to read the whole volume's MFT.
        let volume = Array(#"\\.\"#.utf16) + Array(base.path.utf16.prefix(2)) + [0]
        let probe = volume.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_READ), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE), nil,
                        DWORD(OPEN_EXISTING), 0, nil)
        }
        if let probe, probe != INVALID_HANDLE_VALUE {
            CloseHandle(probe)
            throw XCTSkip("This process can read the raw volume, so the MFT scan would read all of it; run unelevated.")
        }
        // A lone high surrogate, which a String repairs to U+FFFD.
        let root = Array((base.path.replacingOccurrences(of: "/", with: "\\") + "\\lone ").utf16) + [0xD800, 0]
        guard root.withUnsafeBufferPointer({ CreateDirectoryW($0.baseAddress, nil) }) else {
            return XCTFail("CreateDirectoryW failed with Windows error \(GetLastError())")
        }
        // FileManager would name the child by its repaired name, so it goes first.
        defer { _ = root.withUnsafeBufferPointer { RemoveDirectoryW($0.baseAddress) } }
        let snapshots = NativeRecorder()
        let session = try XCTUnwrap(du_frontend_create(nativeRecord, snapshots.context))
        defer { du_frontend_destroy(session); withExtendedLifetime(snapshots) {} }
        root.withUnsafeBufferPointer { du_frontend_start_mft(session, $0.baseAddress) }
        let failed = try await snapshots.wait { $0["state"] as? String == "failed" }
        // The root opened by its own name; only the raw volume read, which needs
        // elevation, failed. A repaired name fails as missing instead.
        let error = failed["error"] as? String ?? ""
        XCTAssertTrue(error.contains("open read-only NTFS volume"), error)
    }
#endif

    func testCLayoutAndNullHandleGuards() throws {
        XCTAssertFalse(du_frontend_tree_command(nil, 2, 0, false, 0))
        XCTAssertFalse(du_frontend_tree_query(nil, 0, false, false, 0, 0, nil, nil))
        XCTAssertNil(du_product_layout_create(nil, 0, 0, 800, 600))
        var root = DUProductItem()
        root.id = 0; root.kind = 1; root.bytes = 8192
        var leaf = DUProductItem()
        leaf.id = 1; leaf.parent = 0; leaf.depth = 1; leaf.bytes = 8192
        let layout = try XCTUnwrap([root, leaf].withUnsafeBufferPointer {
            du_product_layout_create($0.baseAddress, $0.count, 1, 800, 600)
        })
        defer { du_product_layout_destroy(layout) }
        XCTAssertGreaterThan(du_product_layout_count(layout), 0)
        var regions = [DUProductRegion](repeating: DUProductRegion(), count: du_product_layout_count(layout))
        let count = regions.withUnsafeMutableBufferPointer { du_product_layout_copy(layout, $0.baseAddress, $0.count) }
        XCTAssertEqual(count, regions.count)
        XCTAssertTrue(regions.contains { $0.id == 1 && $0.width > 0 && $0.height > 0 })
    }

    func testCSunburstProjectsDeepChainsToTheSharedRingLimit() throws {
        // A twelve-level chain of large items: the shared Sunburst draws at most
        // SunburstDepthPolicy.maximumDepth rings and marks the cut ring.
        var items: [DUProductItem] = []
        for depth in 0..<12 {
            var item = DUProductItem()
            item.id = UInt32(depth); item.parent = UInt32(max(0, depth - 1)); item.depth = Int32(depth)
            item.kind = depth == 11 ? 0 : 1; item.bytes = 1 << 20
            items.append(item)
        }
        let layout = try XCTUnwrap(items.withUnsafeBufferPointer {
            du_product_layout_create($0.baseAddress, $0.count, 0, 800, 600)
        })
        defer { du_product_layout_destroy(layout) }
        var regions = [DUProductRegion](repeating: DUProductRegion(), count: du_product_layout_count(layout))
        _ = regions.withUnsafeMutableBufferPointer { du_product_layout_copy(layout, $0.baseAddress, $0.count) }
        XCTAssertTrue(regions.allSatisfy { $0.radial != 0 })
        let deepest = try XCTUnwrap(regions.map { items[Int($0.item_index)].depth }.max())
        XCTAssertEqual(deepest, 8)
        let cut = try XCTUnwrap(regions.first { items[Int($0.item_index)].depth == deepest })
        XCTAssertEqual(cut.hidden_depth, 11 - deepest)
        var center = DUProductCircle()
        XCTAssertEqual(du_product_layout_sunburst_center(layout, &center), 1)
        XCTAssertEqual(center.x, 400, accuracy: 0.001)
        XCTAssertEqual(du_product_layout_hit(layout, center.x, center.y), 0)
    }
}

private final class NativeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    func append(_ value: Data) { lock.withLock { data = value } }
    func wait(_ predicate: ([String: Any]) -> Bool) async throws -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            if let data = lock.withLock({ data }),
               let value = try JSONSerialization.jsonObject(with: data) as? [String: Any], predicate(value) { return value }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        XCTFail("Timed out waiting for native C bridge callback")
        throw NativeWaitFailure.timeout
    }
}
private enum NativeWaitFailure: Error { case timeout }
private func nativeRecord(_ context: UnsafeMutableRawPointer?, _ bytes: UnsafePointer<UInt8>?, _ count: Int) {
    guard let context, let bytes else { return }
    Unmanaged<NativeRecorder>.fromOpaque(context).takeUnretainedValue().append(Data(bytes: bytes, count: count))
}
