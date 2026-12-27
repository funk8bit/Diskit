import CDiskitLinux
import DiskitLocalization
import DiskitScanner
import Foundation
import Glibc
@testable import DiskitLinuxAdapter
import XCTest

final class DiskitLinuxAdapterTests: XCTestCase {
    private var fixtureURL: URL!

    override func setUpWithError() throws {
        fixtureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskitLinuxAdapterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let fixtureURL {
            try? FileManager.default.removeItem(at: fixtureURL)
        }
        fixtureURL = nil
    }

    func testAdapterErrorsReachPeopleAsCatalogText() {
        let io = ProductMessage(error: LinuxAdapterError.io(operation: "open inspection root", code: ENOENT))
        XCTAssertEqual(io.key, .issues_errno_detail)
        XCTAssertEqual(io.arguments, ["code": String(ENOENT), "detail": String(cString: strerror(ENOENT))])
        XCTAssertFalse(io.english.contains("inspection"), io.english)
        XCTAssertEqual(ProductMessage(error: LinuxAdapterError.rootReplaced).key, .scan_error_root_lost)
        XCTAssertEqual(ProductMessage(error: LinuxAdapterError.authorizationDenied).key, .scan_error_access_denied)
    }

    func testRootResolutionRejectsFilesSymlinksAndMissingPaths() throws {
        let adapter = LinuxMetadataAdapter()
        let file = fixtureURL.appendingPathComponent("file")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
        XCTAssertThrowsError(try adapter.resolveRoot(atPath: file.path)) { error in
            XCTAssertEqual(error as? LinuxAdapterError, .unsupportedRootKind)
        }

        let link = fixtureURL.appendingPathComponent("root-link")
        XCTAssertEqual(symlink(fixtureURL.path, link.path), 0)
        XCTAssertThrowsError(try adapter.resolveRoot(atPath: link.path)) { error in
            XCTAssertEqual(error as? LinuxAdapterError, .invalidRoot)
        }

        XCTAssertThrowsError(try adapter.resolveRoot(
            atPath: fixtureURL.appendingPathComponent("missing").path
        )) { error in
            XCTAssertEqual(error as? LinuxAdapterError, .rootUnavailable)
        }
    }

    func testRootResolutionRefusesALinkHoweverItsPathEnds() throws {
        let adapter = LinuxMetadataAdapter()
        let real = fixtureURL.appendingPathComponent("real").path
        XCTAssertEqual(mkdir(real, 0o700), 0)
        let link = fixtureURL.appendingPathComponent("root-link").path
        XCTAssertEqual(symlink(real, link), 0)
        let identity = try adapter.resolveRoot(atPath: real).metadata.identity

        for ending in ["/", "//", "/.", "/./", "//.//."] {
            XCTAssertEqual(try adapter.resolveRoot(atPath: real + ending).metadata.identity, identity, ending)
            XCTAssertThrowsError(try adapter.resolveRoot(atPath: link + ending), ending) { error in
                XCTAssertEqual(error as? LinuxAdapterError, .invalidRoot, ending)
            }
        }
        // The filesystem root keeps its separator.
        let top = try adapter.resolveRoot(atPath: "/").metadata.identity
        for spelling in ["//", "/.", "/./"] {
            XCTAssertEqual(try adapter.resolveRoot(atPath: spelling).metadata.identity, top, spelling)
        }
    }

    func testEnumerationRetainsKindsAllocationAndCanRepeat() throws {
        let dense = fixtureURL.appendingPathComponent("dense.bin")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: dense.path,
            contents: Data(repeating: 7, count: 4_097)
        ))
        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("folder", isDirectory: true),
            withIntermediateDirectories: false
        )
        let fifo = fixtureURL.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)

        let adapter = LinuxMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let first = try adapter.enumerate(root.directory)
        let second = try adapter.enumerate(root.directory)
        let entries = Dictionary(uniqueKeysWithValues: first.entries.map { ($0.displayName, $0) })

        XCTAssertEqual(Set(first.entries.map(\.displayName)), Set(second.entries.map(\.displayName)))
        XCTAssertEqual(entries["dense.bin"]?.kind, .regularFile)
        XCTAssertNotNil(entries["dense.bin"]?.reportedBytes)
        XCTAssertEqual(entries["folder"]?.kind, .directory)
        XCTAssertNotNil(entries["folder"]?.directory)
        XCTAssertEqual(entries["pipe"]?.kind, .other)
        XCTAssertTrue(first.isComplete)
        XCTAssertNotNil(root.metadata.reportedBytes)
        XCTAssertNotNil(root.metadata.discoveredEntry.storageIdentity)
    }

    /// A listing reads the clock around each entry, to split its time into
    /// enumeration and metadata, only for the profilers' attribution, the one
    /// reader of the split on Linux. Without it, its metadata time is zero.
    /// Either way it does not time itself: its enumeration time
    /// is zero, and a scan that measures its stages times it.
    func testListingSplitsItsTimeAroundEachEntryOnlyWithAttribution() throws {
        for index in 0..<8 {
            XCTAssertTrue(FileManager.default.createFile(
                atPath: fixtureURL.appendingPathComponent("file-\(index)").path,
                contents: Data([1])
            ))
        }
        for attribution in [nil, LinuxScannerAttribution()] {
            let adapter = LinuxMetadataAdapter(scannerAttribution: attribution)
            let root = try adapter.resolveRoot(atPath: fixtureURL.path)
            let listed = try adapter.enumerate(root.directory)
            XCTAssertEqual(listed.entries.count, 8)
            XCTAssertEqual(listed.stageTimings.directoryEnumeration, .zero)
            if attribution == nil {
                XCTAssertEqual(listed.stageTimings.adapterMetadata, .zero)
            } else {
                XCTAssertGreaterThan(listed.stageTimings.adapterMetadata, .zero)
            }
        }
    }

    /// A scan that measures its stages times each listing, which reports only
    /// the metadata time it split out; one that doesn't reports no listing
    /// time.
    func testScanTimesItsListingsOnlyWhenAsked() async throws {
        let child = fixtureURL.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: child.appendingPathComponent("file").path,
            contents: Data([1])
        ))
        for measures in [false, true] {
            let service = ScanService()
            let handle = try await service.startScan(ScanRequest(
                root: LinuxMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
                progress: ProgressPolicy(emitsChangeNotices: false),
                measuresStageTimings: measures
            ))
            var stages: ScanStageTimings?
            for await event in handle.events {
                if case let .finished(value) = event { stages = value.stageTimings }
                if event.isTraversalTerminal { break }
            }
            let finished = try XCTUnwrap(stages, "the scan did not finish, measures \(measures)")
            XCTAssertEqual(finished.enumeratedDirectories, 2, "measures \(measures)")
            XCTAssertEqual(finished.adapterMetadata, .zero, "measures \(measures)")
            if measures {
                XCTAssertGreaterThan(finished.directoryEnumeration, .zero)
            } else {
                XCTAssertEqual(finished.directoryEnumeration, .zero)
            }
            let summary = try await service.summary(handle.id)
            XCTAssertEqual(summary.nodeCount, 3, "measures \(measures)")
        }
    }

    func testAWideFolderKeepsItsListingOrderWhenWorkersReadItsBlocks() async throws {
        // Over four blocks of names: after its first block, the listing
        // offers each later full block for an idle worker to read the
        // metadata of. Whichever worker reads a block, the
        // folder's children are inserted in the order it lists them.
        let count = pooledEntryLimit * 4 + 7
        for index in 0 ..< count {
            let descriptor = fixtureURL.appendingPathComponent("f\(index)").path.withCString {
                open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            }
            XCTAssertGreaterThanOrEqual(descriptor, 0, "create f\(index): errno \(errno)")
            if descriptor >= 0 { close(descriptor) }
        }
        let adapter = LinuxMetadataAdapter()
        let listed = try adapter.enumerate(adapter.resolveRoot(atPath: fixtureURL.path).directory)
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: adapter.scanRootToken(atPath: fixtureURL.path),
            progress: ProgressPolicy(emitsChangeNotices: false),
            maximumConcurrentDirectories: 4
        ))
        for await event in handle.events where event.isTraversalTerminal { break }
        let root = try await service.summary(handle.id).root.id
        var children: [TreeRow] = []
        var cursor: TreePageCursor?
        repeat {
            let page = try await service.treeChildren(TreeChildrenQuery(
                scan: handle.id, root: root, parent: root, pageSize: 1_000, cursor: cursor
            ))
            children += page.items
            cursor = page.nextCursor
        } while cursor != nil

        XCTAssertEqual(listed.entries.count, count)
        XCTAssertEqual(
            children.sorted { $0.record.id < $1.record.id }.map(\.displayName),
            listed.entries.map(\.displayName),
            "children are inserted in listing order"
        )
    }

    func testAllocatedBytesPreserveSparseFilesystemReport() throws {
        let path = fixtureURL.appendingPathComponent("sparse.bin").path
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { if descriptor >= 0 { close(descriptor) } }
        XCTAssertEqual(lseek(descriptor, 1_048_576, SEEK_SET), 1_048_576)
        var byte: UInt8 = 1
        XCTAssertEqual(write(descriptor, &byte, 1), 1)

        let root = try LinuxMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        let entry = try XCTUnwrap(
            LinuxMetadataAdapter().enumerate(root.directory).entries
                .first { $0.displayName == "sparse.bin" }
        )
        let allocated = try XCTUnwrap(entry.reportedBytes)
        XCTAssertLessThan(allocated, 1_048_577)
        XCTAssertEqual(allocated % 512, 0)
    }

    func testRawNonUTF8NameBytesArePreserved() throws {
        let root = try LinuxMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        let rawName: [UInt8] = [0x66, 0x80, 0x6f]
        var terminated = rawName.map { CChar(bitPattern: $0) }
        terminated.append(0)
        let descriptor = terminated.withUnsafeBufferPointer {
            openat(root.directory.descriptor, $0.baseAddress!, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        if descriptor >= 0 { close(descriptor) }
        defer {
            _ = terminated.withUnsafeBufferPointer {
                unlinkat(root.directory.descriptor, $0.baseAddress!, 0)
            }
        }

        let entry = try XCTUnwrap(
            LinuxMetadataAdapter().enumerate(root.directory).entries
                .first { $0.comparisonName == rawName }
        )
        XCTAssertEqual(entry.comparisonName, rawName)
        XCTAssertEqual(Array(entry.displayName.utf8), [0x66, 0xef, 0xbf, 0xbd, 0x6f])
    }

    /// What the name helper reads from a synthetic directory record, and the
    /// `errno` it leaves: the header, `name` and `tail` fill the extent
    /// `d_reclen` gives, and zero bytes follow it.
    private func recordName(_ name: [UInt8], tail: [UInt8]) throws -> (name: [UInt8]?, code: Int32) {
        let offset = try XCTUnwrap(MemoryLayout<dirent>.offset(of: \dirent.d_name))
        let content = name + tail
        let record = UnsafeMutableRawBufferPointer.allocate(
            byteCount: max(offset + content.count, MemoryLayout<dirent>.size) + 8,
            alignment: MemoryLayout<dirent>.alignment
        )
        defer { record.deallocate() }
        record.initializeMemory(as: UInt8.self, repeating: 0)
        record.baseAddress!.advanced(by: offset).copyMemory(from: content, byteCount: content.count)
        let entry = record.baseAddress!.bindMemory(to: dirent.self, capacity: 1)
        entry.pointee.d_reclen = UInt16(offset + content.count)
        errno = 0
        let read = LinuxMetadataAdapter.rawNameLength(entry).map {
            LinuxMetadataAdapter.rawName(entry, length: $0)
        }
        return (read, errno)
    }

    func testDirectoryRecordNameLongerThanTheDeclaredFieldIsReadWhole() throws {
        // 765 bytes: 255 UTF-16 units of three UTF-8 bytes each, as an SMB
        // server may hold.
        for count in [256, 300, 765] {
            let name = (0..<count).map { UInt8(0x61 + $0 % 26) }
            let read = try recordName(name, tail: [0])
            XCTAssertEqual(read.name?.count, count)
            XCTAssertTrue(read.name == name, "\(count)-byte name")
        }
    }

    func testDirectoryRecordWithoutTerminatorIsRefused() throws {
        // Zero bytes follow each record, so reading past its extent, or
        // stopping at the declared field's size, would return a prefix.
        for count in [0, 3, 255, 256, 765] {
            let read = try recordName([UInt8](repeating: 0x61, count: count), tail: [])
            XCTAssertNil(read.name?.count, "\(count)-byte name")
            XCTAssertEqual(read.code, EBADMSG, "\(count)-byte name")
        }
    }

    func testDirectoryRecordNamesWithinTheDeclaredFieldAreUnchanged() throws {
        let names: [[UInt8]] = [[0x61], [0x66, 0x80, 0x6f], [UInt8](repeating: 0x61, count: 255)]
        for name in names {
            for tail in [[0], [0, 0x62, 0, 0]] as [[UInt8]] {
                let read = try recordName(name, tail: tail)
                XCTAssertTrue(read.name == name, "\(name.count)-byte name")
            }
        }

        let longest = String(repeating: "n", count: 255)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fixtureURL.appendingPathComponent(longest).path, contents: Data()
        ))
        let root = try LinuxMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        let listing = try LinuxMetadataAdapter().enumerate(root.directory)
        XCTAssertEqual(listing.entries.map(\.displayName), [longest])
        XCTAssertEqual(listing.entries.first?.kind, .regularFile)
        XCTAssertTrue(listing.issues.isEmpty)
    }

    func testHardLinksShareOneStorageIdentity() throws {
        let first = fixtureURL.appendingPathComponent("first")
        let second = fixtureURL.appendingPathComponent("second")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: first.path,
            contents: Data(repeating: 3, count: 8_193)
        ))
        XCTAssertEqual(link(first.path, second.path), 0)

        let root = try LinuxMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        let entries = try LinuxMetadataAdapter().enumerate(root.directory).entries
            .filter { $0.displayName == "first" || $0.displayName == "second" }
        XCTAssertEqual(entries.count, 2)
        XCTAssertNotNil(entries[0].storageIdentity)
        XCTAssertEqual(entries[0].storageIdentity, entries[1].storageIdentity)
    }

    func testHostUsesStatxAndMountIdentityStopsAtProc() throws {
        guard FileManager.default.fileExists(atPath: "/proc") else {
            throw XCTSkip("procfs is unavailable")
        }
        let adapter = LinuxMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: "/")
        XCTAssertTrue(try adapter.fileMetadata(descriptor: root.directory.descriptor).usedStatx)

        let stayed = try XCTUnwrap(
            adapter.enumerate(root.directory).entries.first { $0.displayName == "proc" }
        )
        guard stayed.flags.contains(.mountPoint) else {
            throw XCTSkip("kernel did not return a distinct procfs mount identity")
        }
        XCTAssertNil(stayed.directory)
        XCTAssertTrue(stayed.issues.contains(.mountBoundary))

        let crossed = try XCTUnwrap(
            adapter.enumerate(
                root.directory,
                mountPolicy: .crossMountedVolumes
            ).entries.first { $0.displayName == "proc" }
        )
        XCTAssertNotNil(crossed.directory)
        XCTAssertFalse(crossed.issues.contains(.mountBoundary))
    }

    func testFolderReopenCrossesMountsButNoLinkAndStaysBeneathTheRoot() throws {
        // A folder is reopened in one call as it was one component at a time:
        // across a mount, never through a link, never above the root.
        let adapter = LinuxMetadataAdapter()
        let top = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        let proc = open("/proc/sys", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer {
            if top >= 0 { close(top) }
            if proc >= 0 { close(proc) }
        }
        guard top >= 0, proc >= 0,
              try adapter.fileMetadata(descriptor: proc).identity.scope
                != adapter.fileMetadata(descriptor: top).identity.scope else {
            throw XCTSkip("no procfs mount distinct from the root's")
        }
        /// The call's descriptor, closed, or the code it failed with.
        func reopen(_ root: Int32, _ path: String) -> Int32 {
            let descriptor = du_linux_open_directory_beneath_crossing_mounts(root, path)
            let code = errno
            guard descriptor >= 0 else { return code }
            close(descriptor)
            return 0
        }
        XCTAssertEqual(reopen(top, "proc/sys"), 0)

        try FileManager.default.createDirectory(
            at: fixtureURL.appendingPathComponent("target/inner", isDirectory: true),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(symlink("target", fixtureURL.appendingPathComponent("link").path), 0)
        let root = open(fixtureURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(root, 0)
        defer { if root >= 0 { close(root) } }
        XCTAssertEqual(reopen(root, "target/inner"), 0)
        XCTAssertEqual(reopen(root, "link"), ELOOP)
        XCTAssertEqual(reopen(root, "link/inner"), ELOOP)
        XCTAssertEqual(reopen(root, "../" + fixtureURL.lastPathComponent), EXDEV)
    }

    func testFoldersWhosePathPassesPathMaxStillList() throws {
        // Twenty levels of 250-byte names: from the seventeenth the path
        // beneath the root passes PATH_MAX, which no single open accepts.
        let name = String(repeating: "d", count: 250)
        var levels = [open(fixtureURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)]
        defer {
            // Removed deepest first through their parents' descriptors, as
            // their paths pass PATH_MAX.
            for index in levels.indices.reversed() {
                if levels[index] >= 0 { close(levels[index]) }
                if index > 0, levels[index - 1] >= 0 {
                    unlinkat(levels[index - 1], name, AT_REMOVEDIR)
                }
            }
        }
        for _ in 0..<20 {
            guard let parent = levels.last, parent >= 0, mkdirat(parent, name, 0o700) == 0 else {
                return XCTFail("could not make level \(levels.count): errno \(errno)")
            }
            levels.append(openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        }

        let adapter = LinuxMetadataAdapter()
        var directory = try adapter.resolveRoot(atPath: fixtureURL.path).directory
        for level in 1...20 {
            let listing = try adapter.enumerate(directory)
            XCTAssertTrue(listing.isComplete, "level \(level - 1)")
            directory = try XCTUnwrap(listing.entries.first?.directory, "level \(level)")
        }
        XCTAssertEqual(try adapter.enumerate(directory).entries.count, 0)
    }

    func testVolumeStatisticsAreLimitedToMountRoots() throws {
        XCTAssertNil(LinuxMetadataAdapter.volumeStatistics(atPath: fixtureURL.path))

        let adapter = LinuxMetadataAdapter()
        let resolved = try adapter.resolveRoot(atPath: "/")
        let metadata = try adapter.fileMetadata(descriptor: resolved.directory.descriptor)
        let mountInfo = try String(
            contentsOfFile: "/proc/self/mountinfo",
            encoding: .utf8
        )
        let mountIsWholeFilesystem = LinuxMetadataAdapter.mountSource(
            metadata: metadata,
            mountInfo: mountInfo
        )?.root == "/"
        let root = LinuxMetadataAdapter.volumeStatistics(atPath: "/")
        XCTAssertEqual(root != nil, mountIsWholeFilesystem)
        if let root {
            XCTAssertEqual(root.identity.count, 16)
            XCTAssertGreaterThan(root.capacityBytes, 0)
            XCTAssertLessThanOrEqual(root.usedBytes, root.capacityBytes)
        }
    }

    func testMountInfoRejectsSubtreeAndSubvolumeCapacity() {
        func isFilesystemRoot(mountID: UInt64, mountInfo: String) -> Bool {
            LinuxMountSource.record(mountID: mountID, mountInfo: mountInfo)?.root == "/"
        }
        let mountInfo = """
        40 30 8:1 / /data rw,relatime - ext4 /dev/sda1 rw
        41 30 8:1 /bound/subtree /bind rw,relatime - ext4 /dev/sda1 rw
        42 30 0:30 /@ / rw,relatime - btrfs /dev/nvme0n1p2 rw
        """
        XCTAssertTrue(isFilesystemRoot(
            mountID: 40,
            mountInfo: mountInfo
        ))
        XCTAssertFalse(isFilesystemRoot(
            mountID: 41,
            mountInfo: mountInfo
        ))
        XCTAssertFalse(isFilesystemRoot(
            mountID: 42,
            mountInfo: mountInfo
        ))
    }

    func testMountSourceClassificationUsesIdentityAndExplicitNetworkTypes() throws {
        struct Fixture {
            let id: UInt64
            let type: String
            let source: String
            let expected: ScanMediaClass
        }
        let fixtures = [
            Fixture(id: 10, type: "ext4", source: "/dev/sda1", expected: .localUnknown),
            Fixture(id: 11, type: "tmpfs", source: "tmpfs", expected: .localUnknown),
            Fixture(id: 12, type: "fuse", source: "portal", expected: .localUnknown),
            Fixture(id: 13, type: "fuse.sshfs", source: "host:/srv", expected: .nonLocal),
            Fixture(id: 14, type: "nfs4", source: "host:/export", expected: .nonLocal),
            Fixture(id: 15, type: "cifs", source: "//host/share", expected: .nonLocal),
            Fixture(id: 16, type: "futurefs", source: "mystery", expected: .localUnknown),
            // Desktop-browsed locations: GVFS and kio-fuse views of any backend.
            Fixture(id: 17, type: "fuse.gvfsd-fuse", source: "gvfsd-fuse", expected: .nonLocal),
            Fixture(id: 18, type: "fuse.kio-fuse", source: "kio-fuse", expected: .nonLocal),
        ]
        let mountInfo = fixtures.map {
            "\($0.id) 1 0:\($0.id) / /mnt/\($0.id) rw - \($0.type) \($0.source) rw"
        }.joined(separator: "\n")

        for fixture in fixtures {
            let source = try XCTUnwrap(LinuxMountSource.record(
                mountID: fixture.id,
                mountInfo: mountInfo
            ))
            XCTAssertEqual(source.fileSystemType, fixture.type)
            XCTAssertEqual(source.source, fixture.source)
            XCTAssertEqual(source.mediaClass, fixture.expected)
        }
        XCTAssertNil(LinuxMountSource.record(mountID: 999, mountInfo: mountInfo))
    }

    func testMountInfoDecodesEscapedFields() throws {
        let mountInfo = #"20 1 8:1 /root\040dir /mnt\011tab rw - ext4 /dev/disk\134name rw"#
        let source = try XCTUnwrap(LinuxMountSource.record(mountID: 20, mountInfo: mountInfo))
        XCTAssertEqual(source.deviceMajor, 8)
        XCTAssertEqual(source.deviceMinor, 1)
        XCTAssertEqual(source.root, "/root dir")
        XCTAssertEqual(source.mountPoint, "/mnt\ttab")
        XCTAssertEqual(source.source, "/dev/disk\\name")
    }

    func testMediaClassifierAcceptsOnlyCompleteNonRotationalPartitionTopology() throws {
        let sysfs = fixtureURL.appendingPathComponent("sys", isDirectory: true)
        let sourceDevice = LinuxBlockDeviceID(major: 8, minor: 1)
        try makePartition(
            sourceDevice,
            parent: LinuxBlockDeviceID(major: 8, minor: 0),
            rotational: "0",
            name: "sda1",
            sysfs: sysfs
        )
        let mount = try XCTUnwrap(LinuxMountSource.record(
            mountID: 10,
            mountInfo: "10 1 8:1 / /mnt rw - ext4 /dev/sda1 rw"
        ))
        let identity: (String) -> LinuxBlockDeviceID? = { _ in sourceDevice }
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: mount,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: identity
            ),
            .localSolidState
        )

        try Data("1\n".utf8).write(to: sysfs.appendingPathComponent(
            "devices/block/sda/queue/rotational"
        ))
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: mount,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: identity
            ),
            .localUnknown
        )
        try Data("invalid\n".utf8).write(to: sysfs.appendingPathComponent(
            "devices/block/sda/queue/rotational"
        ))
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: mount,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: identity
            ),
            .localUnknown
        )
    }

    func testMediaClassifierRejectsMismatchUnsupportedAndStackedDevices() throws {
        let sysfs = fixtureURL.appendingPathComponent("sys", isDirectory: true)
        let sourceDevice = LinuxBlockDeviceID(major: 253, minor: 0)
        try makeWholeDevice(
            sourceDevice,
            rotational: "0",
            name: "dm-0",
            sysfs: sysfs
        )
        let slaves = sysfs.appendingPathComponent(
            "devices/block/dm-0/slaves",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: slaves.appendingPathComponent("sda"),
            withIntermediateDirectories: false
        )
        let ext4 = try XCTUnwrap(LinuxMountSource.record(
            mountID: 10,
            mountInfo: "10 1 253:0 / /mnt rw - ext4 /dev/dm-0 rw"
        ))
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: ext4,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: { _ in sourceDevice }
            ),
            .localUnknown
        )
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: ext4,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: { _ in LinuxBlockDeviceID(major: 8, minor: 1) }
            ),
            .localUnknown
        )

        let fuse = try XCTUnwrap(LinuxMountSource.record(
            mountID: 11,
            mountInfo: "11 1 0:11 / /portal rw - fuse /dev/dm-0 rw"
        ))
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: fuse,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: { _ in sourceDevice }
            ),
            .localUnknown
        )

        let exfat = try XCTUnwrap(LinuxMountSource.record(
            mountID: 12,
            mountInfo: "12 1 253:0 / /external rw - exfat /dev/dm-0 rw"
        ))
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: exfat,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: { _ in sourceDevice }
            ),
            .localUnknown
        )
    }

    func testMediaClassifierChecksEveryBtrfsDeviceAndRejectsAmbiguity() throws {
        let sysfs = fixtureURL.appendingPathComponent("sys", isDirectory: true)
        let first = LinuxBlockDeviceID(major: 259, minor: 2)
        let second = LinuxBlockDeviceID(major: 8, minor: 17)
        let firstURL = try makePartition(
            first,
            parent: LinuxBlockDeviceID(major: 259, minor: 0),
            rotational: "0",
            name: "nvme0n1p2",
            sysfs: sysfs
        )
        let secondURL = try makePartition(
            second,
            parent: LinuxBlockDeviceID(major: 8, minor: 16),
            rotational: "0",
            name: "sdb1",
            sysfs: sysfs
        )
        let devices = sysfs.appendingPathComponent(
            "fs/btrfs/fixture/devices",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: devices.appendingPathComponent("nvme0n1p2"),
            withDestinationURL: firstURL
        )
        try FileManager.default.createSymbolicLink(
            at: devices.appendingPathComponent("sdb1"),
            withDestinationURL: secondURL
        )
        let mount = try XCTUnwrap(LinuxMountSource.record(
            mountID: 12,
            mountInfo: "12 1 0:33 / /mnt rw - btrfs /dev/nvme0n1p2 rw"
        ))
        let identity: (String) -> LinuxBlockDeviceID? = { _ in first }
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: mount,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: identity
            ),
            .localSolidState
        )

        try Data("1\n".utf8).write(to: sysfs.appendingPathComponent(
            "devices/block/sdb/queue/rotational"
        ))
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: mount,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: identity
            ),
            .localUnknown
        )

        try FileManager.default.createDirectory(
            at: sysfs.appendingPathComponent("fs/btrfs/ambiguous/devices"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: sysfs.appendingPathComponent(
                "fs/btrfs/ambiguous/devices/nvme0n1p2"
            ),
            withDestinationURL: firstURL
        )
        XCTAssertEqual(
            LinuxMediaClassifier.mediaClass(
                for: mount,
                sysfsRoot: sysfs.path,
                blockDeviceIdentity: identity
            ),
            .localUnknown
        )
    }

    func testConfirmedNetworkRootDisablesLocalInvalidation() throws {
        let adapter = LinuxMetadataAdapter()
        let resolved = try adapter.resolveRoot(atPath: fixtureURL.path)
        let metadata = try adapter.fileMetadata(descriptor: resolved.directory.descriptor)
        guard metadata.mountIDAvailable else { throw XCTSkip("statx mount identity unavailable") }
        let mountID = metadata.identity.scope.low

        let remote = try adapter.resolvedScanRoot(
            atPath: fixtureURL.path,
            mountInfo: "\(mountID) 1 0:1 / /remote rw - nfs4 host:/export rw"
        )
        XCTAssertEqual(remote.mediaClass, .nonLocal)
        XCTAssertNil(remote.invalidation)
        XCTAssertEqual(remote.metric, .allocatedBytes)

        // A share browsed in GNOME Files, scanned at its GVFS FUSE path.
        let desktopShare = try adapter.resolvedScanRoot(
            atPath: fixtureURL.path,
            mountInfo: "\(mountID) 1 0:1 / /run/user/1000/gvfs rw - fuse.gvfsd-fuse gvfsd-fuse rw"
        )
        XCTAssertEqual(desktopShare.mediaClass, .nonLocal)
        XCTAssertNil(desktopShare.invalidation)
        XCTAssertEqual(desktopShare.metric, .allocatedBytes)

        let genericFUSE = try adapter.resolvedScanRoot(
            atPath: fixtureURL.path,
            mountInfo: "\(mountID) 1 0:1 / /portal rw - fuse portal rw"
        )
        XCTAssertEqual(genericFUSE.mediaClass, .localUnknown)
        XCTAssertNotNil(genericFUSE.invalidation)
        XCTAssertEqual(genericFUSE.metric, .allocatedBytes)

        let missing = try adapter.resolvedScanRoot(atPath: fixtureURL.path, mountInfo: "")
        XCTAssertEqual(missing.mediaClass, .localUnknown)
        XCTAssertNotNil(missing.invalidation)
    }

    func testForcedUnknownMediaControlPreservesNetworkClassification() throws {
        let adapter = LinuxMetadataAdapter(
            mediaClassificationStrategy: .localUnknownControl
        )
        let resolved = try adapter.resolveRoot(atPath: fixtureURL.path)
        let metadata = try adapter.fileMetadata(descriptor: resolved.directory.descriptor)
        guard metadata.mountIDAvailable else { throw XCTSkip("statx mount identity unavailable") }
        let mountID = metadata.identity.scope.low

        let local = try adapter.resolvedScanRoot(
            atPath: fixtureURL.path,
            mountInfo: "\(mountID) 1 8:1 / /local rw - ext4 /dev/sda1 rw"
        )
        XCTAssertEqual(local.mediaClass, .localUnknown)
        XCTAssertNotNil(local.invalidation)

        let remote = try adapter.resolvedScanRoot(
            atPath: fixtureURL.path,
            mountInfo: "\(mountID) 1 0:1 / /remote rw - nfs4 host:/export rw"
        )
        XCTAssertEqual(remote.mediaClass, .nonLocal)
        XCTAssertNil(remote.invalidation)
    }

    func testCurrentHostMountTypesNeverManufactureNonLocalClassification() throws {
        let mountInfo = try XCTUnwrap(LinuxMountSource.readMountInfo())
        let records = mountInfo.split(separator: "\n").compactMap { line -> LinuxMountSource? in
            guard let id = UInt64(line.split(separator: " ", maxSplits: 1)[0]) else { return nil }
            return LinuxMountSource.record(mountID: id, mountInfo: String(line))
        }
        XCTAssertFalse(records.isEmpty)
        for record in records where ["btrfs", "ext4", "tmpfs", "fuse", "fuse.portal"]
            .contains(record.fileSystemType.lowercased()) {
            XCTAssertNotEqual(record.mediaClass, .nonLocal)
        }
    }

    func testLinkPoliciesFollowOnlyBeneathRoot() throws {
        let target = fixtureURL.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        XCTAssertEqual(symlink("target", fixtureURL.appendingPathComponent("inside-link").path), 0)
        XCTAssertEqual(symlink("/", fixtureURL.appendingPathComponent("outside-link").path), 0)
        XCTAssertEqual(symlink("missing", fixtureURL.appendingPathComponent("broken-link").path), 0)

        let adapter = LinuxMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let safe = try adapter.enumerate(root.directory).entries
        XCTAssertTrue(safe.filter { $0.kind == .symbolicLink }.allSatisfy { $0.directory == nil })

        let followed = try adapter.enumerate(
            root.directory,
            linkPolicy: .followWithinRoot
        ).entries
        let entries = Dictionary(uniqueKeysWithValues: followed.map { ($0.displayName, $0) })
        XCTAssertNotNil(entries["inside-link"]?.directory)
        XCTAssertTrue(entries["inside-link"]?.flags.contains(.followedSymbolicLink) == true)
        XCTAssertTrue(entries["outside-link"]?.issues.contains(.targetOutsideRoot) == true)
        XCTAssertTrue(entries["broken-link"]?.issues.contains(.brokenSymbolicLink) == true)
    }

    func testScanRootTokenTraversesRealFilesystem() async throws {
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fixtureURL.appendingPathComponent("top.bin").path,
            contents: Data(repeating: 1, count: 4_097)
        ))
        let child = fixtureURL.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: child.appendingPathComponent("nested.bin").path,
            contents: Data(repeating: 2, count: 1_025)
        ))

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: LinuxMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event {
                finished = true
                break
            }
            if case .failed = event { XCTFail("real Linux traversal failed") }
        }
        XCTAssertTrue(finished)
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.nodeCount, 4)
        XCTAssertGreaterThan(summary.root.aggregateBytes, 0)
    }

    func testInspectionTargetsPreserveKindsAndRejectReplacement() async throws {
        let file = fixtureURL.appendingPathComponent("file")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data([1])))
        let directory = fixtureURL.appendingPathComponent("directory", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let linkPath = fixtureURL.appendingPathComponent("link").path
        XCTAssertEqual(symlink("file", linkPath), 0)

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: LinuxMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        for await event in handle.events where event.isTraversalTerminal { break }
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 2
        ))

        for name in ["file", "directory", "link"] {
            let node = try XCTUnwrap(
                hierarchy.items.first { $0.displayName == name }?.record.id
            )
            let target = try await service.inspectionTarget(scan: handle.id, node: node)
            try await target.revalidate()
        }

        let fileNode = try XCTUnwrap(
            hierarchy.items.first { $0.displayName == "file" }?.record.id
        )
        let retainedTarget = try await service.inspectionTarget(scan: handle.id, node: fileNode)
        try FileManager.default.moveItem(
            at: file,
            to: fixtureURL.appendingPathComponent("old-file")
        )
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data([2])))
        do {
            try await retainedTarget.revalidate()
            XCTFail("a replacement at the same path must not validate")
        } catch {}
        do {
            _ = try await service.inspectionTarget(scan: handle.id, node: fileNode)
            XCTFail("the query must reject a replaced target")
        } catch {
            XCTAssertEqual(error as? QueryError, .inspectionTargetUnavailable)
        }
    }

    func testInspectionPreservesRawPathBytesAndRejectsRootReplacement() async throws {
        let rawName: [UInt8] = [0x72, 0x80, 0x77]
        let resolved = try LinuxMetadataAdapter().resolveRoot(atPath: fixtureURL.path)
        var terminated = rawName.map { CChar(bitPattern: $0) }
        terminated.append(0)
        let descriptor = terminated.withUnsafeBufferPointer {
            openat(resolved.directory.descriptor, $0.baseAddress!, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        if descriptor >= 0 { close(descriptor) }

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: LinuxMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        for await event in handle.events where event.isTraversalTerminal { break }
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        ))
        let node = try XCTUnwrap(hierarchy.items.first { $0.record.id != NodeID(rawValue: 0) })
        let target = try await service.inspectionTarget(scan: handle.id, node: node.record.id)
        XCTAssertEqual(target.relativePathComponents, [rawName])
        try await target.revalidate()

        let oldRoot = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent(fixtureURL.lastPathComponent + "-old")
        try FileManager.default.moveItem(at: fixtureURL, to: oldRoot)
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: oldRoot) }
        do {
            try await target.revalidate()
            XCTFail("a replacement selected root must not validate")
        } catch {}
    }

    func testInspectionResolverDoesNotRetainTraversalRootLease() throws {
        let adapter = LinuxMetadataAdapter()
        var resolved: ResolvedLinuxRoot? = try adapter.resolveRoot(atPath: fixtureURL.path)
        weak let rootLease = resolved?.directory.rootLease
        XCTAssertNotNil(rootLease)
        let resolver = adapter.inspectionResolver(
            atPath: fixtureURL.path,
            expectedRoot: try XCTUnwrap(resolved?.directory.identity)
        )
        withExtendedLifetime(resolver) {
            resolved = nil
            XCTAssertNil(rootLease)
        }
    }

    func testScanServiceCanFollowAContainedDirectoryLink() async throws {
        let target = fixtureURL.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: target.appendingPathComponent("nested.bin").path,
            contents: Data(repeating: 2, count: 1_025)
        ))
        XCTAssertEqual(symlink("target", fixtureURL.appendingPathComponent("inside-link").path), 0)
        XCTAssertEqual(symlink(".", fixtureURL.appendingPathComponent("self-link").path), 0)

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: LinuxMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
            linkPolicy: .followWithinRoot,
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event {
                finished = true
                break
            }
            if case .failed = event { break }
        }
        XCTAssertTrue(finished)
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.nodeCount, 5)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 3
        ))
        let link = try XCTUnwrap(hierarchy.items.first { $0.displayName == "inside-link" })
        XCTAssertTrue(link.record.flags.contains(.followedSymbolicLink))
        XCTAssertTrue(hierarchy.items.contains { $0.record.flags.contains(.repeatedDirectory) })
    }

    /// `alias` at the root links to `real/target`, one level further down, so
    /// a scan reaches the link before the real folder and marks that folder
    /// repeated. Beneath the target: `direct.txt` and `sub/deep/payload`.
    private func makeAliasFirstFixture() throws {
        let target = fixtureURL.appendingPathComponent("real/target", isDirectory: true)
        let deep = target.appendingPathComponent("sub/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: target.appendingPathComponent("direct.txt").path, contents: Data([1, 2, 3])))
        XCTAssertTrue(FileManager.default.createFile(
            atPath: deep.appendingPathComponent("payload").path, contents: Data(repeating: 1, count: 8_192)))
        XCTAssertEqual(symlink("real/target", fixtureURL.appendingPathComponent("alias").path), 0)
    }

    private func completedFollowingScan() async throws -> (ScanService, ScanHandle) {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: LinuxMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
            linkPolicy: .followWithinRoot,
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        for await event in handle.events where event.isTraversalTerminal { break }
        return (service, handle)
    }

    private func scannedItems(_ service: ScanService, _ handle: ScanHandle) async throws -> [HierarchyItem] {
        try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 4
        )).items
    }

    // With Follow Links, the folders beneath a followed link are entered, and
    // Reveal, Open and Gather can resolve the items found there.
    func testScanEntersFoldersBeneathAFollowedLinkAndInspectsThem() async throws {
        try makeAliasFirstFixture()
        let (service, handle) = try await completedFollowingScan()
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.root.completeness, .complete, "no folder beneath the link may fail to list")
        let items = try await scannedItems(service, handle)
        let alias = try XCTUnwrap(items.first { $0.displayName == "alias" }?.record)
        XCTAssertTrue(alias.flags.contains(.followedSymbolicLink))
        let target = try XCTUnwrap(items.first { $0.displayName == "target" }?.record)
        XCTAssertTrue(target.flags.contains(.repeatedDirectory), "the scan must reach the link first")
        let direct = try XCTUnwrap(items.first { $0.displayName == "direct.txt" }?.record)
        XCTAssertEqual(direct.parent, alias.id)
        var parent = alias.id
        for name in ["sub", "deep", "payload"] {
            let record = try XCTUnwrap(
                items.first { $0.displayName == name }?.record, "\(name) is missing beneath the link")
            XCTAssertEqual(record.parent, parent, name)
            XCTAssertEqual(record.completeness, .complete, name)
            parent = record.id
        }
        for name in ["direct.txt", "sub", "deep", "payload"] {
            let node = try XCTUnwrap(items.first { $0.displayName == name }?.record.id)
            do {
                let inspected = try await service.inspectionTarget(scan: handle.id, node: node)
                try await inspected.revalidate()
            } catch {
                XCTFail("\(name) beneath the link must resolve: \(error)")
            }
        }
    }

    /// Scans the alias-first fixture, requires a folder beneath the link to
    /// list and a direct child and a nested item to resolve, runs `change`,
    /// then requires all of them to be refused.
    private func assertItemsBeneathAliasAreRefused(after change: () throws -> Void) async throws {
        let adapter = LinuxMetadataAdapter()
        let root = try adapter.resolveRoot(atPath: fixtureURL.path)
        let alias = try XCTUnwrap(
            adapter.enumerate(root.directory, linkPolicy: .followWithinRoot)
                .entries.first { $0.displayName == "alias" }?.directory)
        let sub = try XCTUnwrap(
            adapter.enumerate(alias, linkPolicy: .followWithinRoot)
                .entries.first { $0.displayName == "sub" }?.directory)
        XCTAssertEqual(
            try adapter.enumerate(sub, linkPolicy: .followWithinRoot).entries.map(\.displayName), ["deep"])

        let (service, handle) = try await completedFollowingScan()
        let items = try await scannedItems(service, handle)
        var resolved: [(name: String, node: NodeID, target: InspectionTarget)] = []
        for name in ["direct.txt", "payload"] {
            let node = try XCTUnwrap(items.first { $0.displayName == name }?.record.id)
            let target = try await service.inspectionTarget(scan: handle.id, node: node)
            try await target.revalidate()
            resolved.append((name, node, target))
        }

        try change()

        XCTAssertThrowsError(try adapter.enumerate(alias, linkPolicy: .followWithinRoot))
        XCTAssertThrowsError(try adapter.enumerate(sub, linkPolicy: .followWithinRoot))
        for (name, node, target) in resolved {
            do {
                try await target.revalidate()
                XCTFail("\(name): a resolved item must not revalidate through the changed link")
            } catch {}
            do {
                _ = try await service.inspectionTarget(scan: handle.id, node: node)
                XCTFail("\(name): the query must refuse an item beneath the changed link")
            } catch {
                XCTAssertEqual(error as? QueryError, .inspectionTargetUnavailable, name)
            }
        }
    }

    private func relinkAlias(to destination: String) {
        let alias = fixtureURL.appendingPathComponent("alias").path
        XCTAssertEqual(unlink(alias), 0)
        XCTAssertEqual(symlink(destination, alias), 0)
    }

    // The link now names another folder in the root that holds the same
    // names: the identity check refuses it.
    func testFollowedLinkReplacedAfterTheScanIsRefusedBeneathTheLink() async throws {
        try makeAliasFirstFixture()
        try await assertItemsBeneathAliasAreRefused {
            try FileManager.default.copyItem(
                at: fixtureURL.appendingPathComponent("real/target"),
                to: fixtureURL.appendingPathComponent("real/other"))
            relinkAlias(to: "real/other")
        }
    }

    // The scanned folder itself moves outside the root and the link follows
    // it there. Every identity still matches, so only the confinement beneath
    // the root refuses it.
    func testFollowedLinkEscapingTheRootAfterTheScanIsRefusedBeneathTheLink() async throws {
        try makeAliasFirstFixture()
        let outside = fixtureURL.deletingLastPathComponent()
            .appendingPathComponent("DiskitLinuxAdapterTests-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        try await assertItemsBeneathAliasAreRefused {
            try FileManager.default.moveItem(
                at: fixtureURL.appendingPathComponent("real/target"),
                to: outside.appendingPathComponent("target"))
            relinkAlias(to: "../\(outside.lastPathComponent)/target")
        }
    }

    func testPermissionFailureIsLocalizedByScanService() async throws {
        guard geteuid() != 0 else { throw XCTSkip("root bypasses fixture permissions") }
        let locked = fixtureURL.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { _ = chmod(locked.path, 0o700) }
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fixtureURL.appendingPathComponent("visible").path,
            contents: Data(repeating: 1, count: 1_025)
        ))

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: LinuxMetadataAdapter().scanRootToken(atPath: fixtureURL.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var terminal: ScanFinished?
        for await event in handle.events {
            if case let .finished(finished) = event {
                terminal = finished
                break
            }
            if case .failed = event { XCTFail("child permission error became fatal") }
        }
        let finished = try XCTUnwrap(terminal)
        XCTAssertTrue(finished.warnings.contains(.permissionDenied))
        XCTAssertEqual(finished.progress.issueCount, 1)
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.nodeCount, 3)
    }

    func testChildFolderMetadataFailureKeepsItsCodeInTheScanReport() async throws {
        let child = fixtureURL.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: adapter(descriptorMetadataOf: child, failsWith: EIO)
                .scanRootToken(atPath: fixtureURL.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var terminal: ScanFinished?
        for await event in handle.events {
            if case let .finished(finished) = event {
                terminal = finished
                break
            }
            if case .failed = event { XCTFail("child metadata failure became fatal") }
        }
        let finished = try XCTUnwrap(terminal)
        XCTAssertEqual(finished.warnings, [.recoverableIO(code: EIO)])
        XCTAssertEqual(
            finished.progress.issueCounts,
            [ScanIssueCount(category: .recoverableIO, count: 1)]
        )
    }

    func testChildFolderIsReportedReplacedOnlyWhenItsIdentityDiffers() throws {
        let child = fixtureURL.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        func childEntry(_ adapter: LinuxMetadataAdapter) throws -> LinuxEntry {
            let root = try adapter.resolveRoot(atPath: fixtureURL.path)
            return try XCTUnwrap(
                adapter.enumerate(root.directory).entries.first { $0.displayName == "child" }
            )
        }

        let failures: [(code: Int32, issue: LinuxEntryIssue)] = [
            (EIO, .recoverableIO(code: EIO)),
            (EACCES, .permissionDenied),
            (ENOENT, .vanished),
            (ESTALE, .recoverableIO(code: ESTALE)),
        ]
        for (code, issue) in failures {
            let entry = try childEntry(adapter(descriptorMetadataOf: child, failsWith: code))
            XCTAssertEqual(entry.issues, [issue], "code \(code)")
            XCTAssertNil(entry.directory, "code \(code)")
        }

        let other = open(fixtureURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(other, 0)
        defer { if other >= 0 { close(other) } }
        let entry = try childEntry(adapter(descriptorMetadataOf: child, answersFor: other))
        XCTAssertEqual(entry.issues, [.replaced])
        XCTAssertNil(entry.directory)
    }

    /// An adapter whose metadata call on a descriptor open on `folder` fails
    /// with `code`, or with no code answers for the descriptor `other`.
    private func adapter(
        descriptorMetadataOf folder: URL,
        failsWith code: Int32? = nil,
        answersFor other: Int32 = -1
    ) -> LinuxMetadataAdapter {
        var expected = stat()
        XCTAssertEqual(stat(folder.path, &expected), 0)
        let device = expected.st_dev, inode = expected.st_ino
        var adapter = LinuxMetadataAdapter()
        let system = adapter.descriptorMetadata
        adapter.descriptorMetadata = { descriptor, metadata in
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  status.st_dev == device, status.st_ino == inode else {
                return system(descriptor, metadata)
            }
            guard let code else { return system(other, metadata) }
            errno = code
            return -1
        }
        return adapter
    }

    @discardableResult
    private func makePartition(
        _ device: LinuxBlockDeviceID,
        parent: LinuxBlockDeviceID,
        rotational: String,
        name: String,
        sysfs: URL
    ) throws -> URL {
        let parentName = name.replacingOccurrences(
            of: #"(p?\d+)$"#,
            with: "",
            options: .regularExpression
        )
        let parentURL = sysfs.appendingPathComponent(
            "devices/block/\(parentName)",
            isDirectory: true
        )
        let deviceURL = parentURL.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: deviceURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: parentURL.appendingPathComponent("queue"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: parentURL.appendingPathComponent("slaves"),
            withIntermediateDirectories: true
        )
        try Data("\(device.sysfsName)\n".utf8).write(
            to: deviceURL.appendingPathComponent("dev")
        )
        try Data("1\n".utf8).write(to: deviceURL.appendingPathComponent("partition"))
        try Data("\(parent.sysfsName)\n".utf8).write(
            to: parentURL.appendingPathComponent("dev")
        )
        try Data("\(rotational)\n".utf8).write(
            to: parentURL.appendingPathComponent("queue/rotational")
        )
        try linkDevice(device, target: deviceURL, sysfs: sysfs)
        return deviceURL
    }

    @discardableResult
    private func makeWholeDevice(
        _ device: LinuxBlockDeviceID,
        rotational: String,
        name: String,
        sysfs: URL
    ) throws -> URL {
        let deviceURL = sysfs.appendingPathComponent(
            "devices/block/\(name)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: deviceURL.appendingPathComponent("queue"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: deviceURL.appendingPathComponent("slaves"),
            withIntermediateDirectories: true
        )
        try Data("\(device.sysfsName)\n".utf8).write(
            to: deviceURL.appendingPathComponent("dev")
        )
        try Data("\(rotational)\n".utf8).write(
            to: deviceURL.appendingPathComponent("queue/rotational")
        )
        try linkDevice(device, target: deviceURL, sysfs: sysfs)
        return deviceURL
    }

    private func linkDevice(
        _ device: LinuxBlockDeviceID,
        target: URL,
        sysfs: URL
    ) throws {
        let links = sysfs.appendingPathComponent("dev/block", isDirectory: true)
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: links.appendingPathComponent(device.sysfsName),
            withDestinationURL: target
        )
    }
}

extension ScanEvent {
    var isTraversalTerminal: Bool {
        switch self {
        case .finished, .cancelled, .failed: true
        case .started, .changed, .snapshotInvalidated: false
        }
    }
}
