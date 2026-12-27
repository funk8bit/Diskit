@testable import DiskitScanner
import Foundation
import WinSDK
import XCTest
@testable import DiskitWindowsAdapter

final class WindowsLinkCapabilityTests: XCTestCase {
    func testPermissionDeniedEntryRemainsVisibleWhenTemporaryACLCanBeRestored() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-permission-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let denied = root.appendingPathComponent("denied", isDirectory: true)
        try FileManager.default.createDirectory(at: denied, withIntermediateDirectories: false)
        try Data([1, 2, 3]).write(to: denied.appendingPathComponent("hidden.bin"))

        let fixture: RestorableDeniedDirectory
        do {
            fixture = try RestorableDeniedDirectory(denied)
        } catch {
            throw XCTSkip("a restorable ordinary-user temporary ACL fixture is unavailable: \(error)")
        }
        defer { try? fixture.restore() }

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter().scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished: ScanFinished?
        for await event in handle.events {
            if case let .finished(value) = event { finished = value; break }
            if case let .failed(failure) = event {
                XCTFail("permission fixture traversal failed: \(failure.error)")
                break
            }
        }
        let terminal = try XCTUnwrap(finished)
        XCTAssertTrue(terminal.warnings.contains(.permissionDenied))
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 3
        ))
        let deniedItem = try XCTUnwrap(hierarchy.items.first { $0.displayName == "denied" })
        // The by-name query measures the folder its open is refused;
        // its listing is still refused.
        XCTAssertNotNil(deniedItem.record.reportedBytes)
        XCTAssertNotEqual(deniedItem.record.completeness, .complete)
        XCTAssertFalse(hierarchy.items.contains { $0.displayName == "hidden.bin" })
        let summary = try await service.summary(handle.id)
        XCTAssertNotEqual(summary.root.completeness, .complete)

        try fixture.restore()
    }

    private static let policyCombinations: [(LinkPolicy, MountPolicy)] = [
        (.doNotFollow, .stayInRootScope),
        (.doNotFollow, .crossMountedVolumes),
        (.followWithinRoot, .stayInRootScope),
        (.followWithinRoot, .crossMountedVolumes),
    ]

    /// Scans the parent of a mounted folder the host already has, one level,
    /// under both mount policies. Nothing about the host's mounts changes.
    func testTrueMountedFolderWhenAlreadyAvailableToOrdinaryUser() async throws {
        guard let mountedFolder = try existingMountedFolder() else {
            throw XCTSkip("no volume is mounted in a folder on this host; mounting one needs a host change")
        }
        let separator = try XCTUnwrap(mountedFolder.lastIndex(of: "\\"))
        var rootPath = String(mountedFolder[..<separator])
        if rootPath.hasSuffix(":") { rootPath += "\\" }
        let name = String(mountedFolder[mountedFolder.index(after: separator)...])
        let destination = try mountedVolumeIdentity(mountedFolder)

        let staying = try await rootEntry(
            name, in: rootPath, adapter: WindowsMetadataAdapter(),
            linkPolicy: .doNotFollow, mountPolicy: .stayInRootScope
        )
        XCTAssertEqual(staying.entry.record.kind, .directory, mountedFolder)
        XCTAssertTrue(staying.entry.record.flags.contains(.mountBoundary))
        XCTAssertEqual(staying.entry.issues, [.mountBoundary])
        XCTAssertNil(staying.entry.directory, "the stay-on-volume policy crossed \(mountedFolder)")

        let crossing = try await rootEntry(
            name, in: rootPath, adapter: WindowsMetadataAdapter(),
            linkPolicy: .doNotFollow, mountPolicy: .crossMountedVolumes
        )
        XCTAssertEqual(crossing.entry.record.kind, .directory, mountedFolder)
        XCTAssertFalse(crossing.entry.record.flags.contains(.mountBoundary))
        guard let identity = destination.identity else {
            // A filesystem or drive a scan can't start on is refused here too.
            XCTAssertEqual(crossing.entry.issues, [.unsupportedMetadata], destination.description)
            XCTAssertNil(crossing.entry.directory)
            return
        }
        XCTAssertEqual(crossing.entry.issues, [], destination.description)
        XCTAssertEqual(crossing.entry.traversalIdentity, .hardLink(identity.storageKey), destination.description)
        XCTAssertNotEqual(crossing.root.traversalIdentity, crossing.entry.traversalIdentity)
        let crossed = try XCTUnwrap(crossing.entry.directory, "the cross policy did not cross \(mountedFolder)")
        _ = try await crossed.enumerate(linkPolicy: .doNotFollow, mountPolicy: .crossMountedVolumes)
    }

    /// A crossed mount on a FAT-family volume is read with
    /// FAT-family identity, allocation and listing queries. A junction to a
    /// folder outside the root stands in for the mount; the seam reports it
    /// as a volume root and names the volume's filesystem.
    func testCrossedMountUsesTheDestinationVolumesFileSystem() async throws {
        let (root, volume) = try makeMountFixture()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: volume)
        }

        func crossedTree(fileSystemName: String) async throws -> WindowsScannerAttributionSnapshot {
            let attribution = WindowsScannerAttribution()
            let adapter = WindowsMetadataAdapter(
                reparseFollowSeam: WindowsReparseFollowSeam(mountedVolume: { name in
                    name.displayName == "mount" ? (fileSystemName: fileSystemName, driveType: UINT(DRIVE_FIXED)) : nil
                }),
                scannerAttribution: attribution
            )
            let mount = try await rootEntry(
                "mount", in: root.path, adapter: adapter,
                linkPolicy: .doNotFollow, mountPolicy: .crossMountedVolumes
            ).entry
            XCTAssertEqual(mount.record.kind, .directory, fileSystemName)
            XCTAssertEqual(mount.issues, [], fileSystemName)
            let crossed = try await XCTUnwrap(mount.directory, fileSystemName)
                .enumerate(linkPolicy: .doNotFollow, mountPolicy: .crossMountedVolumes)
            XCTAssertEqual(Set(crossed.entries.map(\.record.displayName)), ["a.bin", "b.bin", "nested"], fileSystemName)
            XCTAssertTrue(crossed.entries.allSatisfy { $0.issues.isEmpty }, fileSystemName)
            let nested = try XCTUnwrap(crossed.entries.first { $0.record.displayName == "nested" }?.directory)
            let leaves = try await nested.enumerate(linkPolicy: .doNotFollow, mountPolicy: .crossMountedVolumes)
            XCTAssertEqual(leaves.entries.map(\.record.displayName), ["c.bin"], fileSystemName)
            XCTAssertEqual(leaves.issues, [], fileSystemName)
            return attribution.snapshot()
        }

        let ntfs = try await crossedTree(fileSystemName: "NTFS")
        XCTAssertEqual(ntfs.legacyIdentityQueryCount, 0)
        XCTAssertEqual(ntfs.legacyDirectoryQueryCount, 0)

        let fat = try await crossedTree(fileSystemName: "FAT32")
        // NTFS files take the by-name query in place of the identity query,
        // and the nested folder none, its listing record serving;
        // its reopen takes one query for its ID and allocation in
        // place of the identity query. FAT-family entries are each
        // opened.
        XCTAssertEqual(ntfs.byNameQuerySuccessCount, 3)
        XCTAssertEqual(ntfs.folderMeasureQuerySuccessCount, 1)
        XCTAssertEqual(fat.byNameQueryCallCount, 0)
        XCTAssertEqual(fat.statQueryCallCount, 0)
        XCTAssertEqual(fat.folderMeasureQueryCallCount, 0)
        XCTAssertEqual(
            fat.identityQueryCallCount,
            ntfs.identityQueryCallCount + ntfs.byNameQuerySuccessCount + ntfs.statQueryCallCount
                + ntfs.folderMeasureQueryCallCount + 1
        )
        XCTAssertEqual(fat.directoryQueryCallCount, ntfs.directoryQueryCallCount)
        // Only the root and the junction's own entry are on the parent's
        // NTFS volume, and only the root's listing (one batch and the end).
        XCTAssertGreaterThan(fat.legacyIdentityQueryCount, 0)
        XCTAssertEqual(fat.legacyIdentityQueryCount, fat.identityQueryCallCount - 2)
        XCTAssertGreaterThan(fat.legacyDirectoryQueryCount, 0)
        XCTAssertEqual(fat.legacyDirectoryQueryCount, fat.directoryQueryCallCount - 2)
        // Only the junction's own entry takes a stream query: an NTFS folder
        // counts its index alone, and FAT-family allocation is the
        // standard size.
        XCTAssertEqual(ntfs.streamQueryCallCount, 1)
        XCTAssertEqual(fat.streamQueryCallCount, 1)
    }

    /// A mount onto a volume a scan can't start on is reported,
    /// neither crossed nor silently dropped.
    func testCrossedMountOnAnUnsupportedVolumeIsReported() async throws {
        let (root, volume) = try makeMountFixture()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: volume)
        }
        let unsupported: [(String, UINT)] = [("ReFS", UINT(DRIVE_FIXED)), ("NTFS", UINT(DRIVE_REMOTE))]
        for (fileSystemName, driveType) in unsupported {
            let adapter = WindowsMetadataAdapter(reparseFollowSeam: WindowsReparseFollowSeam(mountedVolume: { name in
                name.displayName == "mount" ? (fileSystemName: fileSystemName, driveType: driveType) : nil
            }))
            for (linkPolicy, mountPolicy) in Self.policyCombinations {
                let context = "\(fileSystemName) drive \(driveType), \(linkPolicy), \(mountPolicy)"
                let mount = try await rootEntry(
                    "mount", in: root.path, adapter: adapter,
                    linkPolicy: linkPolicy, mountPolicy: mountPolicy
                ).entry
                XCTAssertEqual(mount.record.kind, .directory, context)
                XCTAssertNil(mount.directory, context)
                XCTAssertEqual(
                    mount.issues,
                    mountPolicy == .stayInRootScope ? [.mountBoundary] : [.unsupportedMetadata],
                    context
                )
            }
        }
    }

    /// A mount-point entry whose reparse data, follow open,
    /// path or inspection fails reports an issue under every policy pair,
    /// with the failure's own cause.
    func testMountPointThatCannotBeClassifiedOrFollowedReportsAnIssue() async throws {
        let (root, volume) = try makeMountFixture()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: volume)
        }
        let denied = Int32(ERROR_ACCESS_DENIED)
        let steps: [WindowsReparseFollowSeam.Step] = [.readReparse, .open, .resolvePath, .inspect]
        for step in steps {
            let adapter = WindowsMetadataAdapter(reparseFollowSeam: WindowsReparseFollowSeam(
                fault: { name, current in name.displayName == "mount" && current == step ? denied : nil },
                mountedVolume: { name in
                    name.displayName == "mount" ? (fileSystemName: "NTFS", driveType: UINT(DRIVE_FIXED)) : nil
                }
            ))
            for (linkPolicy, mountPolicy) in Self.policyCombinations {
                let context = "\(step), \(linkPolicy), \(mountPolicy)"
                let mount = try await rootEntry(
                    "mount", in: root.path, adapter: adapter,
                    linkPolicy: linkPolicy, mountPolicy: mountPolicy
                ).entry
                let expected: [EntryIssue] = switch step {
                case .readReparse: [.unsupportedMetadata]
                case .open, .resolvePath: [.permissionDenied]
                // The boundary needs no inspection; a crossing does.
                case .inspect: mountPolicy == .stayInRootScope ? [.mountBoundary] : [.permissionDenied]
                }
                XCTAssertEqual(mount.issues, expected, context)
                XCTAssertNil(mount.directory, context)
            }
        }

        // Without a fault, a junction that is no mount stays a plain link
        // unless followed, and one to a folder outside the root is external.
        for (linkPolicy, mountPolicy) in Self.policyCombinations {
            let context = "plain junction, \(linkPolicy), \(mountPolicy)"
            let junction = try await rootEntry(
                "mount", in: root.path, adapter: WindowsMetadataAdapter(),
                linkPolicy: linkPolicy, mountPolicy: mountPolicy
            ).entry
            XCTAssertEqual(junction.record.kind, .symbolicLink, context)
            XCTAssertEqual(junction.issues, linkPolicy == .followWithinRoot ? [.externalSymbolicLink] : [], context)
            XCTAssertNil(junction.directory, context)
        }
    }

    /// Files beneath a crossed mount are inspected and
    /// revalidated through the mount the scan crossed, with the crossed
    /// volume's identity. Retargeting the mount point to another folder that
    /// holds a hard link to the same file makes it unavailable. Gather never
    /// walks through the mount point. The seam reports the junction as a
    /// volume root, as in the tests above.
    func testInspectionReachesFilesUnderACrossedMountUntilItIsRetargeted() async throws {
        let (root, volume) = try makeMountFixture()
        let other = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-volume-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: volume)
            try? FileManager.default.removeItem(at: other)
        }
        let adapter = WindowsMetadataAdapter(reparseFollowSeam: WindowsReparseFollowSeam(mountedVolume: { name in
            name.displayName == "mount" ? (fileSystemName: "NTFS", driveType: UINT(DRIVE_FIXED)) : nil
        }))
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: adapter.scanRootToken(atPath: root.path),
            mountPolicy: .crossMountedVolumes,
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case let .failed(failure) = event {
                XCTFail("mount traversal failed: \(String(describing: failure.error))")
                break
            }
        }
        XCTAssertTrue(finished)
        let tree = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 3
        ))
        let mount = try XCTUnwrap(tree.items.first { $0.displayName == "mount" })
        XCTAssertEqual(mount.record.kind, .directory)
        let file = try XCTUnwrap(tree.items.first { $0.displayName == "a.bin" && $0.record.parent == mount.record.id })
        let nested = try XCTUnwrap(tree.items.first { $0.displayName == "nested" && $0.record.parent == mount.record.id })
        let deep = try XCTUnwrap(tree.items.first { $0.displayName == "c.bin" && $0.record.parent == nested.record.id })

        let inspected = try await service.inspectionTarget(scan: handle.id, node: file.record.id)
        try await inspected.revalidate()
        let deepInspected = try await service.inspectionTarget(scan: handle.id, node: deep.record.id)
        try await deepInspected.revalidate()
        XCTAssertThrowsError(try WindowsGatheredActions.prepare(inspected, root: root.path))

        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        // Foundation's linkItem makes a symbolic link on Windows, which needs
        // symlink rights; the fixture needs a hard link.
        let linked = other.appendingPathComponent("a.bin").path.withLinkWideString { destination in
            volume.appendingPathComponent("a.bin").path.withLinkWideString { source in
                CreateHardLinkW(destination, source, nil)
            }
        }
        guard linked else {
            XCTFail("CreateHardLinkW failed with error \(GetLastError())")
            return
        }
        try WindowsTestJunction.set(on: root.appendingPathComponent("mount", isDirectory: true), target: other)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("mount\\a.bin").path))
        do {
            try await inspected.revalidate()
            XCTFail("a retargeted mount point revalidated")
        } catch {}
        do {
            _ = try await service.inspectionTarget(scan: handle.id, node: file.record.id)
            XCTFail("a retargeted mount point resolved")
        } catch {}
    }

    /// A follow checks every link it meets, not only the
    /// entry's own. `a` (a drive-letter junction) and `r` (whose data the
    /// seam makes a relative symbolic link) both lead to `b`; the seam makes
    /// `b` a symbolic link to a UNC share. On disk `b` is a junction to a
    /// folder in the root, so nothing here can reach a server, whatever the
    /// adapter opens.
    func testLinkChainToAServerIsRefusedAtTheHopThatLeavesLocalStorage() async throws {
        let root = try makeChainFixture()
        defer { removeChainFixture(root) }
        let unc = symbolicLinkData(#"\??\UNC\diskit.invalid\share"#, relative: false)
        let relativeB = symbolicLinkData("b", relative: true)
        let toServer = WindowsMetadataAdapter(reparseFollowSeam: WindowsReparseFollowSeam(reparseData: { name in
            switch name.displayName {
            case "b": unc
            case "r": relativeB
            default: nil
            }
        }))
        for (linkPolicy, mountPolicy) in Self.policyCombinations {
            for name in ["a", "r", "b"] {
                let context = "\(name), \(linkPolicy), \(mountPolicy)"
                let link = try await rootEntry(
                    name, in: root.path, adapter: toServer,
                    linkPolicy: linkPolicy, mountPolicy: mountPolicy
                ).entry
                XCTAssertEqual(link.record.kind, .symbolicLink, context)
                XCTAssertEqual(link.issues, [.externalSymbolicLink], context)
                XCTAssertFalse(link.record.flags.contains(.followedSymbolicLink), context)
                XCTAssertNil(link.directory, context)
            }
        }

        // The same chain, all local, is followed through both hops.
        for (linkPolicy, mountPolicy) in Self.policyCombinations {
            let context = "local chain, \(linkPolicy), \(mountPolicy)"
            let link = try await rootEntry(
                "a", in: root.path, adapter: WindowsMetadataAdapter(),
                linkPolicy: linkPolicy, mountPolicy: mountPolicy
            ).entry
            XCTAssertEqual(link.issues, [], context)
            guard linkPolicy == .followWithinRoot else {
                XCTAssertNil(link.directory, context)
                continue
            }
            XCTAssertTrue(link.record.flags.contains(.followedSymbolicLink), context)
            let followed = try await XCTUnwrap(link.directory, context)
                .enumerate(linkPolicy: linkPolicy, mountPolicy: mountPolicy)
            XCTAssertEqual(followed.entries.map(\.record.displayName), ["inside.bin"], context)
        }

        // Two junctions to each other stop at the hop bound with the error
        // Windows gives for too many links in one path.
        for name in ["c1", "c2"] {
            let cycle = try await rootEntry(
                name, in: root.path, adapter: WindowsMetadataAdapter(),
                linkPolicy: .followWithinRoot, mountPolicy: .stayInRootScope
            ).entry
            XCTAssertEqual(cycle.issues, [.recoverableIO(code: 1_921)], name)
            XCTAssertNil(cycle.directory, name)
        }
    }

    /// A junction to a drive letter is followed only when that
    /// letter is a local fixed or removable volume. The seam reports the
    /// root's own drive letter as a mapped network drive (or a CD drive), so
    /// the target is local and nothing can reach a server.
    func testDriveLetterTargetIsFollowedOnlyOnALocalVolume() async throws {
        let root = try makeChainFixture()
        defer { removeChainFixture(root) }
        let letter = try XCTUnwrap(Array(root.path.uppercased().utf16).first { (0x41...0x5A).contains($0) })
        for driveType in [UINT(DRIVE_REMOTE), UINT(DRIVE_CDROM)] {
            let adapter = WindowsMetadataAdapter(reparseFollowSeam: WindowsReparseFollowSeam(driveType: { asked in
                asked == letter ? driveType : nil
            }))
            for (linkPolicy, mountPolicy) in Self.policyCombinations {
                let context = "drive type \(driveType), \(linkPolicy), \(mountPolicy)"
                let link = try await rootEntry(
                    "b", in: root.path, adapter: adapter,
                    linkPolicy: linkPolicy, mountPolicy: mountPolicy
                ).entry
                XCTAssertEqual(link.issues, [.externalSymbolicLink], context)
                XCTAssertFalse(link.record.flags.contains(.followedSymbolicLink), context)
                XCTAssertNil(link.directory, context)
            }
        }

        // On the host's own fixed drive the same junction is followed.
        let local = try await rootEntry(
            "b", in: root.path, adapter: WindowsMetadataAdapter(),
            linkPolicy: .followWithinRoot, mountPolicy: .stayInRootScope
        ).entry
        XCTAssertEqual(local.issues, [])
        XCTAssertTrue(local.record.flags.contains(.followedSymbolicLink))
        XCTAssertNotNil(local.directory)
    }

    /// A root holding `target\inside.bin` and junctions `b` to `target`,
    /// `a` and `r` to `b`, and `c1` and `c2` to each other.
    private func makeChainFixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-chain-\(UUID().uuidString)", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data([1]).write(to: target.appendingPathComponent("inside.bin"))
        for (link, linkTarget) in [("b", "target"), ("a", "b"), ("r", "b"), ("c1", "c2"), ("c2", "c1")] {
            let url = root.appendingPathComponent(link, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try WindowsTestJunction.set(on: url, target: root.appendingPathComponent(linkTarget, isDirectory: true))
        }
        return root
    }

    /// Removes the junctions first, so nothing deletes through them.
    private func removeChainFixture(_ root: URL) {
        for link in ["a", "b", "r", "c1", "c2"] {
            _ = root.appendingPathComponent(link).path.withLinkWideString { RemoveDirectoryW($0) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    /// Symbolic-link reparse data naming `substitute`.
    private func symbolicLinkData(_ substitute: String, relative: Bool) -> [UInt8] {
        let name = Array(substitute.utf16).flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }
        var bytes = [UInt8](repeating: 0, count: 20 + name.count)
        func put(_ value: UInt32, at offset: Int, width: Int) {
            for index in 0 ..< width { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(index * 8)) }
        }
        put(0xA000_000C, at: 0, width: 4)
        put(UInt32(12 + name.count), at: 4, width: 2)
        put(UInt32(name.count), at: 10, width: 2)
        put(relative ? 1 : 0, at: 16, width: 4)
        bytes.replaceSubrange(20 ..< 20 + name.count, with: name)
        return bytes
    }

    /// A root holding `mount`, a junction to a folder outside it that holds
    /// a.bin, b.bin and nested\c.bin; that folder stands in for a volume.
    private func makeMountFixture() throws -> (root: URL, volume: URL) {
        let base = FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("diskit-windows-mount-\(UUID().uuidString)", isDirectory: true)
        let volume = base.appendingPathComponent("diskit-windows-volume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let nested = volume.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([1]).write(to: volume.appendingPathComponent("a.bin"))
        try Data([2]).write(to: volume.appendingPathComponent("b.bin"))
        try Data([3]).write(to: nested.appendingPathComponent("c.bin"))
        let mount = root.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        try WindowsTestJunction.set(on: mount, target: volume)
        return (root, volume)
    }

    /// The named entry of a fresh scan root's listing, with the root.
    private func rootEntry(
        _ name: String,
        in rootPath: String,
        adapter: WindowsMetadataAdapter,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy
    ) async throws -> (root: ResolvedScanRoot, entry: TraversalEntry) {
        let resolved = try await adapter.scanRootToken(atPath: rootPath).consume()
        let listing = try await resolved.directory.enumerate(linkPolicy: linkPolicy, mountPolicy: mountPolicy)
        let entry = try XCTUnwrap(
            listing.entries.first { $0.record.displayName.lowercased() == name.lowercased() },
            "\(name) is not listed in \(rootPath)"
        )
        return (resolved, entry)
    }

    /// The first folder a volume is mounted in, from the volumes' mount
    /// paths (drive roots are not folders), or nil when there is none.
    private func existingMountedFolder() throws -> String? {
        var volumeName = [WCHAR](repeating: 0, count: 64)
        let search = volumeName.withUnsafeMutableBufferPointer {
            FindFirstVolumeW($0.baseAddress, DWORD($0.count))
        }
        guard search != INVALID_HANDLE_VALUE, let search else {
            throw XCTSkip("volume enumeration is unavailable with error \(GetLastError())")
        }
        defer { FindVolumeClose(search) }
        repeat {
            var paths = [WCHAR](repeating: 0, count: 4_096)
            var length: DWORD = 0
            let listed = volumeName.withUnsafeBufferPointer { name in
                paths.withUnsafeMutableBufferPointer {
                    GetVolumePathNamesForVolumeNameW(name.baseAddress, $0.baseAddress, DWORD($0.count), &length)
                }
            }
            if listed {
                let names = paths.prefix(Int(length)).split(separator: 0).map {
                    String(decoding: $0, as: UTF16.self)
                }
                if let folder = names.first(where: { $0.count > 3 }) {
                    return String(folder.dropLast(folder.hasSuffix("\\") ? 1 : 0))
                }
            }
        } while volumeName.withUnsafeMutableBufferPointer({
            FindNextVolumeW(search, $0.baseAddress, DWORD($0.count))
        })
        return nil
    }

    /// The mounted volume's root identity, queried the way its filesystem
    /// needs, or nil when a scan could not start on that volume.
    private func mountedVolumeIdentity(
        _ mountedFolder: String
    ) throws -> (identity: WindowsFileIdentity?, description: String) {
        let handle = mountedFolder.withLinkWideString {
            CreateFileW(
                $0,
                DWORD(FILE_READ_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw XCTSkip("the mounted folder \(mountedFolder) can't be opened as an ordinary user: \(GetLastError())")
        }
        defer { CloseHandle(handle) }
        var nameBuffer = [WCHAR](repeating: 0, count: 32)
        guard nameBuffer.withUnsafeMutableBufferPointer({
            GetVolumeInformationByHandleW(handle, nil, 0, nil, nil, nil, $0.baseAddress, DWORD($0.count))
        }) else {
            throw XCTSkip("the mounted volume at \(mountedFolder) can't be queried: \(GetLastError())")
        }
        let fileSystemName = String(decoding: nameBuffer.prefix { $0 != 0 }, as: UTF16.self)
        let driveType = (mountedFolder + "\\").withLinkWideString { GetDriveTypeW($0) }
        let description = "\(mountedFolder): \(fileSystemName), drive type \(driveType)"
        guard driveType == UINT(DRIVE_FIXED) || driveType == UINT(DRIVE_REMOVABLE) else {
            return (nil, description)
        }
        switch fileSystemName.uppercased() {
        case "NTFS":
            var id = FILE_ID_INFO()
            guard GetFileInformationByHandleEx(handle, FileIdInfo, &id, DWORD(MemoryLayout.size(ofValue: id))) else {
                throw XCTSkip("the mounted volume root's NTFS identity can't be queried: \(GetLastError())")
            }
            let identity = try withUnsafeBytes(of: &id.FileId.Identifier) {
                try WindowsFileIdentity.ntfs(
                    volumeSerialNumber: UInt64(id.VolumeSerialNumber),
                    identifierBytes: UnsafeRawBufferPointer(rebasing: $0.prefix(16))
                )
            }
            return (identity, description)
        case "EXFAT", "FAT32":
            var legacy = BY_HANDLE_FILE_INFORMATION()
            guard GetFileInformationByHandle(handle, &legacy) else {
                throw XCTSkip("the mounted volume root's identity can't be queried: \(GetLastError())")
            }
            return (WindowsFileIdentity.legacy(
                volumeSerialNumber: legacy.dwVolumeSerialNumber,
                fileIndexHigh: legacy.nFileIndexHigh,
                fileIndexLow: legacy.nFileIndexLow
            ), description)
        default:
            return (nil, description)
        }
    }

    func testDirectorySymlinkFollowsOnlyWhenHostAlreadyPermitsCreation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data([1]).write(to: target.appendingPathComponent("nested.bin"))
        let link = root.appendingPathComponent("link", isDirectory: true)
        let created = link.path.withLinkWideString { linkName in
            "target".withLinkWideString { targetName in
                CreateSymbolicLinkW(linkName, targetName, DWORD(0x1 | 0x2))
            }
        }
        if created == 0 {
            let code = GetLastError()
            if code == DWORD(ERROR_PRIVILEGE_NOT_HELD) || code == DWORD(ERROR_ACCESS_DENIED) {
                throw XCTSkip("directory symlink creation is unavailable without changing host policy")
            }
            XCTFail("CreateSymbolicLinkW failed with error \(code)")
            return
        }

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter().scanRootToken(atPath: root.path),
            linkPolicy: .followWithinRoot,
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case let .failed(failure) = event {
                XCTFail("symlink traversal failed: \(failure.error)")
                break
            }
        }
        XCTAssertTrue(finished)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 3
        ))
        let linkItem = try XCTUnwrap(hierarchy.items.first { $0.displayName == "link" })
        XCTAssertTrue(linkItem.record.flags.contains(.followedSymbolicLink))
        XCTAssertTrue(hierarchy.items.contains { $0.displayName == "nested.bin" })
    }

    func testOneDriveReparseStateDoesNotChangeDuringMetadataScan() async throws {
        guard let oneDrivePath = ProcessInfo.processInfo.environment["OneDrive"],
              FileManager.default.fileExists(atPath: oneDrivePath) else {
            throw XCTSkip("the host does not expose an ordinary-user OneDrive root")
        }
        let candidate = URL(fileURLWithPath: oneDrivePath, isDirectory: true)
        let before = try attributeTagAndPlaceholderState(candidate)
        guard before.attributes & UInt32(FILE_ATTRIBUTE_REPARSE_POINT) != 0 else {
            throw XCTSkip(
                "the OneDrive root is not a metadata-only placeholder fixture: \(candidate.path), attributes=\(before.attributes), tag=\(before.tag)"
            )
        }

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter().scanRootToken(atPath: candidate.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case let .failed(failure) = event {
                XCTFail("provider-backed metadata scan failed: \(failure.error)")
                break
            }
        }
        XCTAssertTrue(finished)
        let summary = try await service.summary(handle.id)
        XCTAssertGreaterThan(summary.nodeCount, 1)
        let after = try attributeTagAndPlaceholderState(candidate)
        XCTAssertEqual(after.attributes, before.attributes)
        XCTAssertEqual(after.tag, before.tag)
        XCTAssertEqual(after.placeholderState, before.placeholderState)
    }

    private func attributeTagAndPlaceholderState(
        _ url: URL
    ) throws -> (attributes: UInt32, tag: UInt32, placeholderState: UInt32) {
        let nativePath = url.path.replacingOccurrences(of: "/", with: "\\")
        let handle = nativePath.withLinkWideString {
            CreateFileW(
                $0,
                DWORD(FILE_READ_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { CloseHandle(handle) }
        var basic = FILE_BASIC_INFO()
        guard GetFileInformationByHandleEx(
            handle, FileBasicInfo, &basic, DWORD(MemoryLayout.size(ofValue: basic))
        ) else { throw CocoaError(.fileReadUnknown) }
        var reparse = [UInt8](repeating: 0, count: 16 * 1_024)
        var returned: DWORD = 0
        let reparseOK = reparse.withUnsafeMutableBytes {
            DeviceIoControl(
                handle,
                DWORD(0x0009_00a8),
                nil,
                0,
                $0.baseAddress,
                DWORD($0.count),
                &returned,
                nil
            )
        }
        let tag: UInt32
        if reparseOK, returned >= 8 {
            tag = UInt32(reparse[0]) | UInt32(reparse[1]) << 8 |
                UInt32(reparse[2]) << 16 | UInt32(reparse[3]) << 24
        } else {
            tag = 0
        }
        let attributes = basic.FileAttributes | (tag == 0 ? 0 : UInt32(FILE_ATTRIBUTE_REPARSE_POINT))
        let library = "cldapi.dll".withLinkWideString { LoadLibraryW($0) }
        guard let library else { throw CocoaError(.featureUnsupported) }
        defer { FreeLibrary(library) }
        guard let address = GetProcAddress(library, "CfGetPlaceholderStateFromAttributeTag") else {
            throw CocoaError(.featureUnsupported)
        }
        typealias PlaceholderStateFunction = @convention(c) (DWORD, DWORD) -> UInt32
        let stateFunction = unsafeBitCast(address, to: PlaceholderStateFunction.self)
        return (attributes, tag, stateFunction(attributes, tag))
    }
}

private final class RestorableDeniedDirectory {
    private let handle: HANDLE
    private let originalDescriptor: PSECURITY_DESCRIPTOR
    private let originalDACL: PACL?
    private var restored = false

    init(_ directory: URL) throws {
        let opened = directory.path.withLinkWideString {
            CreateFileW(
                $0,
                DWORD(READ_CONTROL | WRITE_DAC),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT),
                nil
            )
        }
        guard opened != INVALID_HANDLE_VALUE, let opened else {
            throw CocoaError(.fileReadNoPermission)
        }
        handle = opened

        var descriptor: PSECURITY_DESCRIPTOR?
        var dacl: PACL?
        let queryStatus = GetSecurityInfo(
            opened,
            SE_FILE_OBJECT,
            UInt32(DACL_SECURITY_INFORMATION),
            nil,
            nil,
            &dacl,
            nil,
            &descriptor
        )
        guard queryStatus == DWORD(ERROR_SUCCESS), let descriptor else {
            CloseHandle(opened)
            throw CocoaError(.fileReadNoPermission)
        }
        originalDescriptor = descriptor
        originalDACL = dacl

        var everyoneSID = [UInt8](repeating: 0, count: 68)
        var everyoneSIDBytes = DWORD(everyoneSID.count)
        let madeSID = everyoneSID.withUnsafeMutableBytes {
            CreateWellKnownSid(WinWorldSid, nil, $0.baseAddress, &everyoneSIDBytes)
        }
        guard madeSID else {
            LocalFree(descriptor)
            CloseHandle(opened)
            throw CocoaError(.fileReadNoPermission)
        }
        var aclBytes = [UInt8](repeating: 0, count: 256)
        let denied = everyoneSID.withUnsafeMutableBytes { sidBytes in
            aclBytes.withUnsafeMutableBytes { aclStorage -> Bool in
                let acl = aclStorage.baseAddress!.assumingMemoryBound(to: ACL.self)
                guard InitializeAcl(acl, DWORD(aclStorage.count), DWORD(ACL_REVISION)) else {
                    return false
                }
                return AddAccessDeniedAceEx(
                    acl,
                    DWORD(ACL_REVISION),
                    0,
                    DWORD(FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES),
                    sidBytes.baseAddress
                )
            }
        }
        guard denied else {
            LocalFree(descriptor)
            CloseHandle(opened)
            throw CocoaError(.fileReadNoPermission)
        }
        let denyStatus = aclBytes.withUnsafeMutableBytes {
            SetSecurityInfo(
                opened,
                SE_FILE_OBJECT,
                UInt32(DACL_SECURITY_INFORMATION),
                nil,
                nil,
                $0.baseAddress!.assumingMemoryBound(to: ACL.self),
                nil
            )
        }
        guard denyStatus == DWORD(ERROR_SUCCESS) else {
            LocalFree(descriptor)
            CloseHandle(opened)
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    func restore() throws {
        guard !restored else { return }
        let status = SetSecurityInfo(
            handle,
            SE_FILE_OBJECT,
            UInt32(DACL_SECURITY_INFORMATION),
            nil,
            nil,
            originalDACL,
            nil
        )
        guard status == DWORD(ERROR_SUCCESS) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        restored = true
    }

    deinit {
        if !restored {
            _ = SetSecurityInfo(
                handle,
                SE_FILE_OBJECT,
                UInt32(DACL_SECURITY_INFORMATION),
                nil,
                nil,
                originalDACL,
                nil
            )
        }
        LocalFree(originalDescriptor)
        CloseHandle(handle)
    }
}

private extension String {
    func withLinkWideString<Result>(
        _ body: (UnsafePointer<WCHAR>) throws -> Result
    ) rethrows -> Result {
        var units = Array(utf16)
        units.append(0)
        return try units.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}
