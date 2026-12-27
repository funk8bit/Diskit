import CDiskitWindows
import DiskitLocalization
import DiskitProductCore
@testable import DiskitScanner
import Foundation
import Synchronization
import Testing
import WinSDK
@testable import DiskitWindowsAdapter

/// Scans of an SMB share, through `WindowsNetworkSeam`: a
/// disposable local folder under the temporary folder stands in for the
/// share, so the network path, its sizes, a lost connection and Gather run
/// without a server. Only these owned fixtures are ever changed.
@Suite("Windows network roots", .serialized)
struct WindowsNetworkRootTests {
    // MARK: Primitives

    @Test func aRemoteDriveIsAShareWhateverFilesystemTheServerNames() {
        let removable: UInt32 = 2, fixed: UInt32 = 3, remote: UInt32 = 4, cdrom: UInt32 = 5
        for name in ["NTFS", "ext4", "", "FAT"] {
            #expect(WindowsVolumeCapability.scanRootKind(name: name, driveType: remote) == .network)
        }
        #expect(WindowsVolumeCapability.scanRootKind(name: "NTFS", driveType: fixed) == .ntfs)
        #expect(WindowsVolumeCapability.scanRootKind(name: "exFAT", driveType: removable) == .exFAT)
        #expect(WindowsVolumeCapability.scanRootKind(name: "CDFS", driveType: cdrom) == nil)
        // Mount crossings keep the local rule.
        #expect(WindowsVolumeCapability.fileSystemKind(name: "NTFS", driveType: remote) == nil)
    }

    @Test func connectionLossCodesAreNetworkOnly() {
        for code: Int32 in [51, 53, 54, 55, 58, 59, 64, 67, 121, 240, 1_167, 1_201, 1_203, 1_222, 1_225,
                            1_231, 1_232, 1_236, 2_250] {
            #expect(WindowsVolumeCapability.isNetworkLoss(code: code), "\(code)")
        }
        for code: Int32 in [2, 3, 5, 32, 50, 87] {
            #expect(!WindowsVolumeCapability.isNetworkLoss(code: code), "\(code)")
        }
        // A local scan maps these codes as before.
        #expect(WindowsErrorMapper.entryIssue(code: 64) == .recoverableIO(code: 64))
        #expect(WindowsErrorMapper.entryIssue(code: 121) == .recoverableIO(code: 121))
        let connection = WindowsNetworkConnection()
        #expect(connection.issue(for: 5) == nil)
        #expect(!connection.isLost)
        #expect(connection.issue(for: 64) == .connectionLost)
        #expect(connection.isLost)
    }

    @Test func aShareIsItsOwnCanonicalVolume() throws {
        let share = try WindowsCanonicalPath(utf16: Array(#"\\?\UNC\Server\Data"#.utf16))
        #expect(share.volume == Array(#"unc\server\data"#.utf16))
        #expect(share.isVolumeRoot)
        let child = try WindowsCanonicalPath(utf16: Array(#"\\?\unc\SERVER\data\Photos\2024"#.utf16))
        #expect(child.volume == share.volume)
        #expect(child.components == [Array("Photos".utf16), Array("2024".utf16)])
        #expect(share.contains(child))
        let otherShare = try WindowsCanonicalPath(utf16: Array(#"\\?\UNC\server\backup\Photos"#.utf16))
        #expect(!share.contains(otherShare))
        let local = try WindowsCanonicalPath(utf16: Array(#"\\?\Volume{ABC}\UNC\server\data"#.utf16))
        #expect(!share.contains(local))
        for malformed in [#"\\?\UNC\server"#, #"\\?\UNC\server\"#, #"\\?\UNC\\data"#] {
            #expect(throws: WindowsAdapterInvariant.invalidNameComponent) {
                try WindowsCanonicalPath(utf16: Array(malformed.utf16))
            }
        }
    }

    // MARK: Scans

    @Test func aShareRootFollowsTheNonLocalContract() async throws {
        let root = try fixture(); defer { remove(root) }
        let share = try await WindowsMetadataAdapter(networkSeam: WindowsNetworkSeam())
            .scanRootToken(atPath: root.path).consume()
        #expect(share.metric == .providerReportedBytes)
        #expect(share.mediaClass == .nonLocal)
        // Measured on a share, above the non-local class's 2.
        #expect(share.defaultConcurrentDirectories == 8)
        #expect(share.reconciliation == nil)
        #expect(share.invalidation == nil)
        #expect(share.record.flags.contains(.nonLocal))
        #expect(share.record.reportedBytes == 0)
        #expect(share.traversalIdentity != nil)
        // The same folder as a local root is unchanged.
        let local = try await WindowsMetadataAdapter().scanRootToken(atPath: root.path).consume()
        #expect(local.metric == .allocatedBytes)
        #expect(local.mediaClass != .nonLocal)
        // Solid state takes the Windows default; else the class's.
        #expect(local.defaultConcurrentDirectories == (local.mediaClass == .localSolidState ? 12 : nil))
        #expect(local.invalidation != nil)
        #expect(!local.record.flags.contains(.nonLocal))
    }

    @Test func aShareScanReportsLogicalSizesLabelledNonLocal() async throws {
        let root = try fixture(); defer { remove(root) }
        let nested = try folder(root, "nested")
        try Data(repeating: 0x5a, count: 8_193).write(to: nested.appendingPathComponent("payload.bin"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("small.txt"))
        let scan = try await NetworkScan(root)
        #expect(scan.metric == .providerReportedBytes)
        #expect(scan.warnings.isEmpty)
        let items = try await scan.items()
        let payload = try #require(items["payload.bin"]), small = try #require(items["small.txt"])
        let folderItem = try #require(items["nested"])
        // What the files hold, not the clusters they occupy.
        #expect(payload.reportedBytes == 8_193)
        #expect(small.reportedBytes == 3)
        #expect(folderItem.reportedBytes == 0)
        #expect(folderItem.aggregateBytes == 8_193)
        #expect(items.values.allSatisfy { $0.flags.contains(.nonLocal) })
        #expect(try await scan.service.summary(scan.handle.id).root.aggregateBytes == 8_196)
    }

    /// A folder on a share is taken from its listing with no open of its
    /// own, and keeps the identity an open reports.
    @Test func aShareFolderIsTakenFromItsListingWithoutAnOpen() async throws {
        let root = try fixture(); defer { remove(root) }
        let nested = try folder(root, "nested")
        try write(nested.appendingPathComponent("inside.txt"))
        try write(root.appendingPathComponent("top.txt"))
        let opened = Shared<[String]>([])
        // A fault at the folder's open would be an issue; none is met.
        let seam = WindowsNetworkSeam(
            fault: { name, step in step == .open && name?.displayName == "nested" ? 50 : nil },
            willOpen: { name in opened.value.withLock { $0.append(name.displayName) } }
        )
        let scan = try await NetworkScan(root, seam: seam)
        #expect(scan.warnings.isEmpty)
        #expect(opened.current.sorted() == ["inside.txt", "top.txt"])
        let items = try await scan.items()
        #expect(items["nested"]?.reportedBytes == 0)
        #expect(items["nested"]?.aggregateBytes == 8)
        // Inspection opens the folder and requires the listed identity.
        #expect(try await scan.prepared("nested").fileSystem == .network)
    }

    @Test func aLinkOnAShareIsReportedNotFollowed() async throws {
        let root = try fixture(); defer { remove(root) }
        let target = try folder(root, "target")
        try Data(repeating: 1, count: 100).write(to: target.appendingPathComponent("inside.bin"))
        try WindowsTestJunction.set(on: try folder(root, "alias"), target: target)
        let scan = try await NetworkScan(root, linkPolicy: .followWithinRoot)
        let items = try await scan.items()
        #expect(items["alias"]?.kind == .symbolicLink)
        #expect(scan.warnings.contains(.externalSymbolicLink))
        #expect(try await scan.service.summary(scan.handle.id).root.aggregateBytes == 100)
    }

    @Test func anItemTheServerCannotDescribeIsAnIssueNotAFailure() async throws {
        let root = try fixture(); defer { remove(root) }
        for index in 0 ..< 4 { try write(root.appendingPathComponent("f\(index)")) }
        let opened = Shared<[String]>([])
        let seam = WindowsNetworkSeam(
            fault: { name, step in step == .open && name?.displayName == "f1" ? 50 : nil },
            willOpen: { name in opened.value.withLock { $0.append(name.displayName) } }
        )
        let scan = try await NetworkScan(root, seam: seam)
        #expect(scan.warnings.contains(.unsupportedMetadata))
        #expect(opened.current == ["f0", "f1", "f2", "f3"])
    }

    /// The unread items report the lost connection, not a change.
    @Test func aShareLostMidScanStopsReadingAndReportsTheLostConnection() async throws {
        let root = try fixture(); defer { remove(root) }
        for index in 0 ..< 10 { try write(root.appendingPathComponent("f\(index)")) }
        let rest = try folder(root, "z-rest")
        try write(rest.appendingPathComponent("never-read"))
        let opened = Shared<[String]>([])
        // ERROR_NETNAME_DELETED at the fourth entry; the listing is in name
        // order, which NTFS keeps, and under 64 entries is read in order.
        let seam = WindowsNetworkSeam(
            fault: { name, step in step == .open && name?.displayName == "f3" ? 64 : nil },
            willOpen: { name in opened.value.withLock { $0.append(name.displayName) } }
        )
        let scan = try await NetworkScan(root, seam: seam)
        #expect(scan.warnings.contains(.connectionLost))
        #expect(!scan.warnings.contains(.vanishedOrReplaced))
        // f3, whose open met the loss, then f4 to f9 and z-rest, left unread.
        #expect(scan.issueCounts == [ScanIssueCount(category: .connectionLost, count: 8)])
        #expect(opened.current == ["f0", "f1", "f2", "f3"])
        let items = try await scan.items()
        #expect(items["z-rest"] != nil)
        #expect(items["never-read"] == nil)
    }

    /// The root's listing fails as any other root issue does, and names
    /// the lost connection in its issues.
    @Test func aShareLostAtTheRootFailsTheScanAndReportsTheLostConnection() async throws {
        let root = try fixture(); defer { remove(root) }
        try write(root.appendingPathComponent("item"))
        let seam = WindowsNetworkSeam(fault: { name, step in step == .enumerate && name == nil ? 64 : nil })
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter(networkSeam: seam).scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var failure: ScanFailed?
        for await event in handle.events {
            if case let .failed(value) = event { failure = value; break }
            if case .finished = event { break }
        }
        #expect(failure?.error == .unrecoverableRootIO)
        #expect(failure?.warnings == [.connectionLost])
        #expect(failure?.progress.issueCounts == [ScanIssueCount(category: .connectionLost, count: 1)])
    }

    // MARK: Gather

    @Test func gatherActsUnderAShareAsUnderALocalRoot() async throws {
        let root = try fixture(); defer { remove(root) }
        let destination = try fixture(); defer { remove(destination) }
        try write(root.appendingPathComponent("moved.txt"), "moved")
        try write(root.appendingPathComponent("deleted.txt"))
        let scan = try await NetworkScan(root)
        let moved = try await scan.prepared("moved.txt")
        #expect(moved.fileSystem == .network)
        try await WindowsGatheredActions.perform(
            action: .move, target: moved, destination: destination.path.replacingOccurrences(of: "/", with: "\\"),
            revalidate: {}, decide: { _, _, _, _ in .skip })
        #expect(try String(contentsOf: destination.appendingPathComponent("moved.txt"), encoding: .utf8) == "moved")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("moved.txt").path))
        let deleted = try await scan.prepared("deleted.txt")
        try await WindowsGatheredActions.perform(
            action: .delete, target: deleted, destination: nil, revalidate: {}, decide: { _, _, _, _ in .delete })
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("deleted.txt").path))
    }

    @Test func aShareWithoutARecycleBinRefusesAndKeepsTheItem() async throws {
        let root = try fixture(); defer { remove(root) }
        let item = root.appendingPathComponent("kept.txt")
        try write(item)
        let scan = try await NetworkScan(root)
        let target = try await scan.prepared("kept.txt")
        let legacyIdentity = Shared<Bool?>(nil)
        do {
            try await WindowsGatheredActions.perform(
                action: .trash, target: target, destination: nil, revalidate: {},
                decide: { _, _, _, _ in .cancel },
                recycle: { _, target, _ in
                    // The Shell is asked to check the identity a share reports.
                    legacyIdentity.value.withLock { $0 = target.fileSystem != .ntfs }
                    return (Int32(DU_RECYCLE_REFUSED), 0)
                })
            Issue.record("a refused Recycle must fail")
        } catch let error as GatheredActionError {
            #expect(error.localizedMessage?.key == .operation_recycle_unavailable)
        }
        #expect(legacyIdentity.current == true)
        #expect(try String(contentsOf: item, encoding: .utf8) == "original")
    }

    // MARK: Fixtures

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-network-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func folder(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func write(_ url: URL, _ text: String = "original") throws {
        try Data(text.utf8).write(to: url)
    }
}

/// A value the seam's closures record and the test reads.
private final class Shared<Value: Sendable>: Sendable {
    let value: Mutex<Value>
    init(_ initial: Value) { value = Mutex(initial) }
    var current: Value { value.withLock { $0 } }
}

/// A finished scan of a fixture read as a share.
private struct NetworkScan {
    let root: URL
    let seam: WindowsNetworkSeam
    let service = ScanService()
    let handle: ScanHandle
    let metric: ScanMetric?
    let warnings: [EntryIssue]
    let issueCounts: [ScanIssueCount]

    init(_ root: URL, seam: WindowsNetworkSeam = WindowsNetworkSeam(), linkPolicy: LinkPolicy = .doNotFollow) async throws {
        self.root = root
        self.seam = seam
        handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter(networkSeam: seam).scanRootToken(atPath: root.path),
            linkPolicy: linkPolicy,
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var metric: ScanMetric?
        var finished: ScanFinished?
        for await event in handle.events {
            if case let .started(value) = event { metric = value.metric }
            if case let .finished(value) = event { finished = value; break }
            if case .failed = event { break }
        }
        self.metric = metric
        let value = try #require(finished, "the scan did not finish")
        warnings = value.warnings
        issueCounts = value.progress.issueCounts
    }

    /// Every item below the root, by name.
    func items() async throws -> [String: NodeRecord] {
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 6
        ))
        return Dictionary(hierarchy.items.map { ($0.displayName, $0.record) }, uniquingKeysWith: { first, _ in first })
    }

    func prepared(_ name: String) async throws -> WindowsGatheredTarget {
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 6
        ))
        let node = try #require(hierarchy.items.first { $0.displayName == name }?.record.id)
        let inspection = try await service.inspectionTarget(scan: handle.id, node: node)
        return try WindowsGatheredActions.prepare(
            inspection, root: root.path, adapter: WindowsMetadataAdapter(networkSeam: seam))
    }
}
