import DiskitLocalization
import DiskitScanner
import Foundation
import Testing
import WinSDK
import DiskitWindowsMFTComparison
@testable import DiskitWindowsAdapter

@Suite("Windows native NTFS", .serialized)
struct WindowsNativeTests {
    @Test func attributedTraversalMatchesOrdinaryAndBalancesNativeOperations() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "diskit-windows-attribution-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nested,
            withIntermediateDirectories: false
        )
        try Data(repeating: 0x41, count: 9_001).write(
            to: nested.appendingPathComponent("payload.bin")
        )
        try Data([1, 2, 3, 4]).write(
            to: root.appendingPathComponent("small.txt")
        )
        // A second file opened in the root's listing, where its stream
        // buffer is reused; folders are not opened.
        try Data([5, 6]).write(
            to: root.appendingPathComponent("other.txt")
        )

        let ordinary = try await NTFSLiveTreeComparison.normalizedSignature(
            for: WindowsMetadataAdapter().scanRootToken(atPath: root.path)
        )
        let attribution = WindowsScannerAttribution()
        let attributed = try await NTFSLiveTreeComparison.normalizedSignature(
            for: WindowsMetadataAdapter(
                scannerAttribution: attribution
            ).scanRootToken(atPath: root.path)
        )
        #expect(attributed == ordinary)
        // Entries are opened, and their streams queried, only where the
        // by-name query fails; this tree has no named streams or folder
        // index allocation, so opening measures it alike.
        let scratchAttribution = WindowsScannerAttribution()
        let scratch = try await NTFSLiveTreeComparison.normalizedSignature(
            for: WindowsMetadataAdapter(
                scannerAttribution: scratchAttribution,
                streamBufferStrategy: .directoryScratch,
                byNameFault: { _ in true }
            ).scanRootToken(atPath: root.path)
        )
        #expect(scratch == ordinary)
        let scratchSnapshot = scratchAttribution.snapshot()
        let freshAttribution = WindowsScannerAttribution()
        let fresh = try await NTFSLiveTreeComparison.normalizedSignature(
            for: WindowsMetadataAdapter(
                scannerAttribution: freshAttribution,
                streamBufferStrategy: .freshPerEntry,
                byNameFault: { _ in true }
            ).scanRootToken(atPath: root.path)
        )
        #expect(fresh == ordinary)
        let freshSnapshot = freshAttribution.snapshot()
        #expect(
            scratchSnapshot.streamBufferAllocationCount <
                freshSnapshot.streamBufferAllocationCount
        )

        let snapshot = attribution.snapshot()
        #expect(snapshot.rootCount == 1)
        #expect(
            snapshot.solidStateRootCount +
                snapshot.unknownMediaRootCount == 1
        )
        #expect(snapshot.directoryCount == 2)
        #expect(snapshot.parsedRecordCount == 4)
        #expect(snapshot.directoryBufferAllocationCount == snapshot.directoryCount)
        #expect(snapshot.processedEntryCount == 4)
        #expect(snapshot.constructedEntryCount == snapshot.processedEntryCount)
        #expect(snapshot.directoryParsedBytes > 0)
        #expect(
            snapshot.directoryQueryCallCount ==
                snapshot.directoryQuerySuccessCount +
                snapshot.directoryQueryEndCount +
                snapshot.directoryQueryFailureCount
        )
        #expect(
            snapshot.relativeOpenCallCount ==
                snapshot.relativeOpenSuccessCount +
                snapshot.relativeOpenFailureCount
        )
        // Each NTFS file takes one by-name query in place of the open, the
        // identity, standard and stream queries and the close, and
        // a folder none: its listing record serves. Only the root
        // keeps them, and the folder's own open for listing checks its
        // identity and measures its allocation in one query.
        #expect(snapshot.entryRelativeOpenCallCount == 0)
        #expect(snapshot.byNameQueryCallCount == 3)
        #expect(snapshot.byNameQuerySuccessCount == 3)
        #expect(snapshot.byNameQueryFailureCount == 0)
        #expect(snapshot.byNameFallbackCount == 0)
        #expect(snapshot.statQueryCallCount == 0)
        #expect(snapshot.standardQueryCallCount == 1)
        #expect(snapshot.identityQueryCallCount == 1)
        #expect(snapshot.folderMeasureQueryCallCount == 1)
        #expect(snapshot.folderMeasureQuerySuccessCount == 1)
        // A folder's named streams are not counted, so not queried.
        #expect(snapshot.streamQueryCallCount == 0)
        #expect(snapshot.handleCloseCount == 0)
        // The nested folder opens again for its listing, and its handle
        // closes once listed; the root arrives open.
        #expect(snapshot.folderReopenCallCount == 1)
        #expect(snapshot.folderHandleCloseCount == 1)
        #expect(snapshot.folderReopenNanoseconds <= snapshot.relativeOpenNanoseconds)
        // Where the query fails, each file is opened and measured as before.
        #expect(scratchSnapshot.byNameQueryFailureCount == 3)
        #expect(scratchSnapshot.byNameFallbackCount == 3)
        #expect(scratchSnapshot.entryRelativeOpenCallCount == 3)
        #expect(scratchSnapshot.statQuerySuccessCount == 3)
        #expect(scratchSnapshot.standardQueryCallCount == 1)
        #expect(
            snapshot.identityQueryCallCount ==
                snapshot.identityQuerySuccessCount +
                snapshot.identityQueryFailureCount
        )
        #expect(
            snapshot.standardQueryCallCount ==
                snapshot.standardQuerySuccessCount +
                snapshot.standardQueryFailureCount
        )
        #expect(
            snapshot.streamQueryCallCount ==
                snapshot.streamQuerySuccessCount +
                snapshot.streamQueryEndFallbackCount +
                snapshot.streamQueryRetryCount +
                snapshot.streamQueryFailureCount
        )
        #expect(snapshot.clockReadCount > 0)

        let unknownMediaAttribution = WindowsScannerAttribution()
        let unknownMedia = try await NTFSLiveTreeComparison.normalizedSignature(
            for: WindowsMetadataAdapter(
                scannerAttribution: unknownMediaAttribution,
                mediaClassificationStrategy: .localUnknownControl
            ).scanRootToken(atPath: root.path)
        )
        #expect(unknownMedia == ordinary)
        #expect(unknownMediaAttribution.snapshot().solidStateRootCount == 0)
        #expect(unknownMediaAttribution.snapshot().unknownMediaRootCount == 1)
    }

    /// A folder too wide for one listing call reuses one listing buffer, and
    /// every call's names reach their own entries.
    @Test func wideFolderReusesOneListingBufferWithNamesIntact() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let padding = String(repeating: "listing-", count: 8)
        var expected: Set<String> = []
        for index in 0 ..< 1_000 {
            let name = String(format: "entry-%04d-", index) + padding +
                (index.isMultiple(of: 7) ? "h\u{E9}llo-\u{65E5}\u{672C}.bin" : ".bin")
            try Data([UInt8(truncatingIfNeeded: index)]).write(
                to: root.appendingPathComponent(name)
            )
            expected.insert(name)
        }

        let attribution = WindowsScannerAttribution()
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter(scannerAttribution: attribution)
                .scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case .failed = event { break }
        }
        try #require(finished)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let children = hierarchy.items.filter { $0.depth == 1 }
        #expect(Set(children.map(\.displayName)) == expected)
        for item in children {
            let utf16LE = item.displayName.utf16.flatMap {
                [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
            }
            #expect(item.comparisonName == utf16LE)
        }
        let snapshot = attribution.snapshot()
        #expect(snapshot.directoryCount == 1)
        #expect(snapshot.entryMetadataFailureCount == 0)
        // More than one call returned records, then the end call.
        #expect(snapshot.directoryQuerySuccessCount >= 2)
        #expect(snapshot.directoryBufferAllocationCount == snapshot.directoryCount)
    }

    @Test func aWideFolderKeepsItsListingOrderAndChildren() async throws {
        // Over two blocks of entries: the listing sends each full block as
        // it is read, to an idle worker or inspected where it is listed.
        // Whoever inspects a block, the folder's children are
        // all inserted, in the order the file system lists them.
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileCount = pooledEntryLimit * 3 + 7
        for index in 0 ..< fileCount {
            try Data([UInt8(truncatingIfNeeded: index)]).write(
                to: root.appendingPathComponent("f\(index).bin")
            )
        }
        for index in 0 ..< 3 {
            let folder = root.appendingPathComponent("sub-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([1]).write(to: folder.appendingPathComponent("inner.bin"))
        }
        let listed = try systemListingOrder(root)
        try #require(listed.count == fileCount + 3)

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter().scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false),
            maximumConcurrentDirectories: 4
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case .failed = event { break }
        }
        try #require(finished)
        let summary = try await service.summary(handle.id)
        #expect(summary.nodeCount == 1 + fileCount + 3 + 3)
        var children: [TreeRow] = []
        var cursor: TreePageCursor?
        repeat {
            let page = try await service.treeChildren(TreeChildrenQuery(
                scan: handle.id, root: summary.root.id, parent: summary.root.id,
                pageSize: 1_000, cursor: cursor
            ))
            children += page.items
            cursor = page.nextCursor
        } while cursor != nil
        let inserted = children.sorted { $0.record.id < $1.record.id }
        #expect(inserted.map(\.displayName) == listed, "children are inserted in listing order")
        #expect(inserted.filter { $0.record.kind == .directory }.map(\.displayName) == ["sub-0", "sub-1", "sub-2"])
    }

    /// The folder's names in the order the file system lists them, read with
    /// FindFirstFileW, apart from the adapter.
    private func systemListingOrder(_ folder: URL) throws -> [String] {
        var data = WIN32_FIND_DATAW()
        let handle = (folder.path + "\\*").withWideString { FindFirstFileW($0, &data) }
        try #require(handle != INVALID_HANDLE_VALUE)
        defer { FindClose(handle) }
        var names: [String] = []
        repeat {
            let name = withUnsafeBytes(of: data.cFileName) { raw in
                String(decoding: raw.bindMemory(to: UInt16.self).prefix { $0 != 0 }, as: UTF16.self)
            }
            if name != ".", name != ".." { names.append(name) }
        } while FindNextFileW(handle, &data)
        return names
    }

    @Test func boundedMetadataPipelineMatchesSerialWideDirectory() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0 ..< 96 {
            try Data(
                repeating: UInt8(truncatingIfNeeded: index),
                count: 4_097 + index
            ).write(
                to: root.appendingPathComponent(
                    String(format: "file-%03d.bin", index)
                )
            )
        }
        let first = root.appendingPathComponent("file-000.bin")
        try Data(repeating: 0x55, count: 8_193).write(
            to: URL(fileURLWithPath: first.path + ":named")
        )
        let alias = root.appendingPathComponent("z-hardlink.bin")
        let linked = alias.path.withWideString { destination in
            first.path.withWideString { source in
                CreateHardLinkW(destination, source, nil)
            }
        }
        try #require(linked)
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nested,
            withIntermediateDirectories: false
        )
        try Data([1, 2, 3]).write(
            to: nested.appendingPathComponent("payload.bin")
        )

        let serialAttribution = WindowsScannerAttribution()
        let serial = try await NTFSLiveTreeComparison.normalizedSignature(
            for: WindowsMetadataAdapter(
                scannerAttribution: serialAttribution
            ).scanRootToken(atPath: root.path)
        )
        let pipelineAttribution = WindowsScannerAttribution()
        let pipeline = try await NTFSLiveTreeComparison.normalizedSignature(
            for: WindowsMetadataAdapter(
                scannerAttribution: pipelineAttribution,
                metadataPipelineStrategy: .bounded(width: 4)
            ).scanRootToken(atPath: root.path)
        )
        #expect(pipeline == serial)

        let snapshot = pipelineAttribution.snapshot()
        #expect(snapshot.metadataPipelineDirectoryCount == 1)
        #expect(snapshot.metadataPipelineEntryCount == 98)
        #expect(snapshot.metadataPipelineWorkerCount == 4)
        #expect(snapshot.metadataPipelineMaximumWidth == 4)
        #expect(snapshot.processedEntryCount == 99)
        #expect(
            snapshot.relativeOpenCallCount ==
                snapshot.relativeOpenSuccessCount +
                snapshot.relativeOpenFailureCount
        )
        #expect(
            snapshot.identityQueryCallCount ==
                snapshot.identityQuerySuccessCount +
                snapshot.identityQueryFailureCount
        )
        #expect(
            snapshot.standardQueryCallCount ==
                snapshot.standardQuerySuccessCount +
                snapshot.standardQueryFailureCount
        )
        #expect(
            snapshot.streamQueryCallCount ==
                snapshot.streamQuerySuccessCount +
                snapshot.streamQueryEndFallbackCount +
                snapshot.streamQueryRetryCount +
                snapshot.streamQueryFailureCount
        )
    }

    @Test func ordinaryTreeScansThroughNativeAdapter() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-native-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data(repeating: 0x5a, count: 8_193).write(to: nested.appendingPathComponent("payload.bin"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("small.txt"))

        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter().scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case let .failed(failure) = event {
                Issue.record("native traversal failed: \(String(describing: failure.error))")
                break
            }
        }
        #expect(finished)
        let summary = try await service.summary(handle.id)
        #expect(summary.nodeCount == 4)
        #expect(summary.root.aggregateBytes > 0)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 3
        ))
        #expect(hierarchy.items.contains { $0.displayName == "payload.bin" })
        #expect(hierarchy.items.contains { $0.displayName == "small.txt" })
    }

    @Test func hardLinksShareOnePortableStorageContribution() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = root.appendingPathComponent("a-owner.bin")
        let alias = root.appendingPathComponent("z-alias.bin")
        try Data(repeating: 0x33, count: 65_537).write(to: owner)
        let linked = alias.path.withWideString { destination in
            owner.path.withWideString { source in CreateHardLinkW(destination, source, nil) }
        }
        try #require(linked)

        let (service, handle) = try await completedScan(root)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let ownerItem = try #require(hierarchy.items.first { $0.displayName == "a-owner.bin" })
        let aliasItem = try #require(hierarchy.items.first { $0.displayName == "z-alias.bin" })
        #expect(ownerItem.record.reportedBytes == aliasItem.record.reportedBytes)
        #expect(ownerItem.record.flags.contains(.storageOwner))
        #expect(aliasItem.record.flags.contains(.storageReference))
        #expect(ownerItem.record.contributedBytes == ownerItem.record.reportedBytes)
        #expect(aliasItem.record.contributedBytes == 0)
    }

    /// The by-name query measures an entry's unnamed data, so a named stream
    /// is not counted; an entry opened
    /// because that query failed still counts every stream, without reading
    /// content.
    @Test func namedStreamAllocationCountsOnlyWhereTheEntryIsOpened() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("streams.bin")
        try Data(repeating: 0x44, count: 65_537).write(to: file)
        func opening() -> WindowsMetadataAdapter {
            WindowsMetadataAdapter(
                scannerAttribution: WindowsScannerAttribution(),
                byNameFault: { $0.displayName == "streams.bin" }
            )
        }
        let (_, _, beforeByName) = try await completedScanWithSummary(root)
        let (_, _, beforeOpened) = try await completedScanWithSummary(root, adapter: opening())
        #expect(beforeOpened.root.aggregateBytes == beforeByName.root.aggregateBytes)
        try Data(repeating: 0x55, count: 65_537).write(
            to: URL(fileURLWithPath: file.path + ":second")
        )
        let (_, _, afterByName) = try await completedScanWithSummary(root)
        let (_, _, afterOpened) = try await completedScanWithSummary(root, adapter: opening())
        #expect(afterByName.root.aggregateBytes == beforeByName.root.aggregateBytes)
        #expect(afterOpened.root.aggregateBytes > beforeOpened.root.aggregateBytes)
    }

    /// A folder is not queried by name, which counts its index only while it
    /// is cached: its listing record serves, and its
    /// own open for listing measures its index, which moves its ancestors'
    /// totals, in the query that checks its identity. Re-stat
    /// agrees.
    @Test func aFolderCountsItsIndexMeasuredWhereItIsListed() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("indexed", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let index = try growIndex(of: folder)
        #expect(index > 0)
        func scanned(_ adapter: WindowsMetadataAdapter) async throws -> (folder: NodeRecord, root: UInt64) {
            let (service, handle, summary) = try await completedScanWithSummary(root, adapter: adapter)
            let hierarchy = try await service.projection(HierarchyQuery(
                scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
            ))
            let folder = try #require(hierarchy.items.first { $0.displayName == "indexed" }).record
            return (folder, summary.root.aggregateBytes)
        }
        // A fault for the folder's name changes nothing: no by-name query is
        // made, and the folder is opened only for its listing.
        let attribution = WindowsScannerAttribution()
        let (folderRecord, rootBytes) = try await scanned(WindowsMetadataAdapter(
            scannerAttribution: attribution,
            byNameFault: { $0.displayName == "indexed" }
        ))
        #expect(folderRecord.reportedBytes == index)
        // Its total and the root's include it.
        #expect(folderRecord.aggregateBytes >= index)
        #expect(rootBytes >= folderRecord.aggregateBytes)
        let snapshot = attribution.snapshot()
        #expect(snapshot.byNameQueryFailureCount == 0)
        #expect(snapshot.entryRelativeOpenCallCount == 0)
        #expect(snapshot.folderReopenCallCount == 1)
        #expect(snapshot.folderMeasureQuerySuccessCount == 1)
        #expect(snapshot.identityQueryCallCount == 1)
        #expect(try await scanned(WindowsMetadataAdapter()).folder.reportedBytes == index)
        #expect(WindowsMetadataAdapter().restat(display(root, "indexed"), fileSystem: .ntfs) == .present(
            kind: .directory, bytes: index, sharedStorage: false))
    }

    /// A folder opened as the scan's root, or otherwise, counts its index
    /// alone, as a listed folder does: a named stream adds nothing and is
    /// not queried. Re-stat agrees.
    @Test(arguments: [false, true], [false, true])
    func anOpenedFolderCountsItsIndexAlone(indexed: Bool, streamed: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // More than one 4,096-byte block; none while the file record holds it.
        let index = indexed ? try growIndex(of: root) : 0
        if indexed { #expect(index > 4_096) }
        if streamed {
            // Larger than the index, so the two can't be mistaken.
            try Data(repeating: 0x55, count: 1_048_577).write(to: URL(fileURLWithPath: root.path + ":named"))
            #expect(index < 1_048_577)
        }

        let attribution = WindowsScannerAttribution()
        let adapter = WindowsMetadataAdapter(scannerAttribution: attribution)
        let (_, _, summary) = try await completedScanWithSummary(root, adapter: adapter)
        #expect(summary.root.reportedBytes == index)
        let snapshot = attribution.snapshot()
        #expect(snapshot.identityQueryCallCount == 1)
        #expect(snapshot.standardQueryCallCount == 1)
        #expect(snapshot.streamQueryCallCount == 0)

        let opened = try adapter.openRoot(root.path)
        defer { CloseHandle(opened) }
        #expect(try adapter.inspect(opened, fileSystem: .ntfs).allocation == index)
        #expect(adapter.restat(display(root), fileSystem: .ntfs) == .present(
            kind: .directory, bytes: index, sharedStorage: false))
    }

    /// A reparse point keeps every stream, as the root and as an entry.
    @Test func anOpenedReparsePointCountsItsNamedStreams() async throws {
        let root = try makeRoot()
        let target = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: target)
        }
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: false)
        // Written while the folder is still ordinary, so it is the link's own.
        try Data(repeating: 0x55, count: 65_537).write(to: URL(fileURLWithPath: link.path + ":named"))
        try WindowsTestJunction.set(on: link, target: target)

        let (service, handle) = try await completedScan(root)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let listed = try #require(hierarchy.items.first { $0.displayName == "link" }).record
        #expect(try #require(listed.reportedBytes) >= 65_537)
        let (_, _, opened) = try await completedScanWithSummary(link)
        #expect(opened.root.reportedBytes == listed.reportedBytes)
    }

    /// A reparse-point folder counts its index plus its named streams, as
    /// an entry and as the root, as the MFT route does. NTFS sets
    /// no reparse point on a folder that holds entries, and an emptied
    /// folder's index goes back into its file record, so a junction made
    /// here never has an allocated index: that index is measured on an
    /// ordinary folder opened as every reparse-point folder is
    /// (`folderCountsStreams`), and the junction is scanned with its own.
    @Test(arguments: [false, true])
    func aReparsePointFolderCountsItsIndexAndNamedStreams(streamed: Bool) async throws {
        let root = try makeRoot()
        let target = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: target)
        }
        let folder = root.appendingPathComponent("indexed", isDirectory: true)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: false)
        let index = try growIndex(of: folder)
        // More than one 4,096-byte block, so not held in the file record.
        try #require(index > 4_096)
        let linkIndex = try standardAllocation(of: link)
        var streams: UInt64 = 0
        var linkStreams: UInt64 = 0
        if streamed {
            // Larger than the index, so the two can't be mistaken; the
            // link's written while it is still ordinary, so it is its own.
            let stream = URL(fileURLWithPath: folder.path + ":named")
            let linkStream = URL(fileURLWithPath: link.path + ":named")
            try Data(repeating: 0x55, count: 1_048_577).write(to: stream)
            try Data(repeating: 0x55, count: 1_048_577).write(to: linkStream)
            streams = try standardAllocation(of: stream)
            linkStreams = try standardAllocation(of: linkStream)
            try #require(streams > index)
        }
        try WindowsTestJunction.set(on: link, target: target)

        let adapter = WindowsMetadataAdapter()
        let opened = try adapter.openRoot(folder.path)
        defer { CloseHandle(opened) }
        #expect(try adapter.inspect(opened, fileSystem: .ntfs, folderCountsStreams: true).allocation
            == index + streams)

        let (service, handle) = try await completedScan(root)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let listed = try #require(hierarchy.items.first { $0.displayName == "link" }).record
        #expect(listed.reportedBytes == linkIndex + linkStreams)
        let (_, _, linkRoot) = try await completedScanWithSummary(link)
        #expect(linkRoot.root.reportedBytes == linkIndex + linkStreams)
    }

    /// A delete-pending entry fails the by-name query, so it falls back to
    /// the open, which reports it as before.
    @Test func aFailedByNameQueryFallsBackToTheOpen() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(count: 4_097).write(to: root.appendingPathComponent("kept.bin"))
        let pending = root.appendingPathComponent("pending.bin")
        try Data(count: 10).write(to: pending)
        let opened = pending.path.withWideString {
            CreateFileW(
                $0, DWORD(DELETE), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil
            )
        }
        let pendingHandle = try #require(opened == INVALID_HANDLE_VALUE ? nil : opened)
        defer { CloseHandle(pendingHandle) }
        // FILE_DISPOSITION_INFO is one BOOLEAN, DeleteFile; the name stays
        // listed until the handle closes.
        var deleteFile: UInt8 = 1
        try #require(SetFileInformationByHandle(pendingHandle, FileDispositionInfo, &deleteFile, 1))

        let attribution = WindowsScannerAttribution()
        let (service, handle, _) = try await completedScanWithSummary(
            root,
            adapter: WindowsMetadataAdapter(scannerAttribution: attribution)
        )
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let kept = try #require(hierarchy.items.first { $0.displayName == "kept.bin" })
        let gone = try #require(hierarchy.items.first { $0.displayName == "pending.bin" })
        #expect(kept.record.reportedBytes != nil)
        #expect(gone.record.reportedBytes == nil)
        let snapshot = attribution.snapshot()
        #expect(snapshot.byNameQuerySuccessCount == 1)
        #expect(snapshot.byNameQueryFailureCount == 1)
        #expect(snapshot.byNameFallbackCount == 1)
        #expect(snapshot.entryRelativeOpenCallCount == 1)
        #expect(snapshot.relativeOpenFailureCount == 1)
        #expect(snapshot.entryMetadataFailureCount == 1)
    }

    @Test func retainedInspectionRejectsTargetReplacement() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("inspect-me.bin")
        try Data(repeating: 1, count: 4_097).write(to: file)
        let (service, handle) = try await completedScan(root)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let node = try #require(
            hierarchy.items.first { $0.displayName == "inspect-me.bin" }?.record.id
        )
        let retained = try await service.inspectionTarget(scan: handle.id, node: node)
        #expect(retained.relativePathComponents == [Array("inspect-me.bin".utf16).flatMap {
            [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
        }])
        try await retained.revalidate()

        let old = root.appendingPathComponent("old.bin")
        try FileManager.default.moveItem(at: file, to: old)
        try Data(repeating: 2, count: 4_097).write(to: file)
        await #expect(throws: (any Error).self) { try await retained.revalidate() }
        await #expect(throws: (any Error).self) {
            _ = try await service.inspectionTarget(scan: handle.id, node: node)
        }
    }

    @Test func replacementBetweenEnumerationAndOpenIsReportedWithoutMisattribution() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "race.bin"
        let original = root.appendingPathComponent(name)
        let moved = root.appendingPathComponent("enumerated-object.bin")
        try Data(repeating: 1, count: 4_097).write(to: original)

        let originalPath = original.path
        let movedPath = moved.path
        let adapter = WindowsMetadataAdapter(beforeEntryOpen: { component in
            guard component.displayName == name else { return }
            let renamed = originalPath.withWideString { source in
                movedPath.withWideString { destination in MoveFileW(source, destination) }
            }
            guard renamed else { return }
            let replacement = originalPath.withWideString {
                CreateFileW(
                    $0,
                    DWORD(GENERIC_WRITE),
                    DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                    nil,
                    DWORD(CREATE_NEW),
                    DWORD(FILE_ATTRIBUTE_NORMAL),
                    nil
                )
            }
            if replacement != INVALID_HANDLE_VALUE, let replacement {
                CloseHandle(replacement)
            }
        })
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: adapter.scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished: ScanFinished?
        for await event in handle.events {
            if case let .finished(value) = event { finished = value; break }
            if case let .failed(failure) = event {
                Issue.record("replacement-race scan failed: \(String(describing: failure.error))")
                break
            }
        }
        let result = try #require(finished)
        #expect(result.warnings.contains(.vanishedOrReplaced))
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let raced = try #require(hierarchy.items.first { $0.displayName == name })
        #expect(raced.record.reportedBytes == nil)
        #expect(!raced.record.flags.contains(.storageOwner))
        #expect(!raced.record.flags.contains(.storageReference))
        #expect(hierarchy.items.count == 2)
    }

    // Traversal opens each entry relative to its parent and re-stat opens the
    // NT path, so neither depends on the process being long-path aware (the
    // test runner is not) or on the system's LongPathsEnabled policy.
    // Foundation can't create or remove the fixture's deep entries here, so
    // they are made and deleted through `\\?\` paths.
    @Test func entryBeyondMaxPathIsScannedAndRestated() async throws {
        let root = try makeRoot()
        let components = (1...5).map { "level-\($0)-" + String(repeating: "x", count: 52) }
        let levels = components.indices.map { index in
            ([extendedPath(root)] + components[...index]).joined(separator: "\\")
        }
        let file = levels[levels.count - 1] + "\\deep.bin"
        defer {
            _ = file.withWideString { DeleteFileW($0) }
            for level in levels.reversed() { _ = level.withWideString { RemoveDirectoryW($0) } }
            try? FileManager.default.removeItem(at: root)
        }
        for level in levels { try #require(level.withWideString { CreateDirectoryW($0, nil) }) }
        try writeExtended(file, count: 1)
        let path = display(root, components + ["deep.bin"])
        try #require(path.utf16.count > Int(MAX_PATH))
        let (service, handle, summary) = try await completedScanWithSummary(root)
        #expect(summary.nodeCount == 7)
        #expect(summary.state == .completed)

        await service.snapshotDidBecomeVisible(handle.id)
        try writeExtended(file, count: 1_048_576)
        #expect(await waitForInvalidation(handle) == .sizeChanged(path: path))
    }

    private func extendedPath(_ url: URL) -> String {
        #"\\?\"# + url.path.replacingOccurrences(of: "/", with: "\\")
    }

    private func writeExtended(_ path: String, count: Int) throws {
        let handle = path.withWideString {
            CreateFileW($0, DWORD(GENERIC_WRITE), 0, nil, DWORD(CREATE_ALWAYS), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        }
        try #require(handle != INVALID_HANDLE_VALUE && handle != nil)
        defer { CloseHandle(handle) }
        let bytes = [UInt8](repeating: 1, count: count)
        var written: DWORD = 0
        let wrote = bytes.withUnsafeBytes { WriteFile(handle, $0.baseAddress, DWORD(count), &written, nil) }
        try #require(wrote && written == DWORD(count))
    }

    @Test func visibleNestedGrowthInvalidatesWithItsPath() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let file = nested.appendingPathComponent("mutable.bin")
        try Data([1]).write(to: file)
        let (service, handle) = try await completedScan(root)
        let before = try await service.summary(handle.id)

        await service.snapshotDidBecomeVisible(handle.id)
        try Data(count: 1_048_576).write(to: file)
        let cause = await waitForInvalidation(handle)
        #expect(cause == .sizeChanged(path: display(root, "nested", "mutable.bin")))
        let after = try await service.summary(handle.id)
        #expect(after.state == .stale)
        #expect(after.nodeCount == before.nodeCount)
        #expect(after.root.aggregateBytes == before.root.aggregateBytes)
    }

    @Test func invalidationBaselineBeginsAtResultPresentation() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let file = nested.appendingPathComponent("mutable.bin")
        try Data([1]).write(to: file)
        let (service, handle) = try await completedScan(root)

        try Data(count: 1_048_576).write(to: file)
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await service.summary(handle.id).state == .completed)

        await service.snapshotDidBecomeVisible(handle.id)
        try await Task.sleep(for: .milliseconds(250))
        #expect(try await service.summary(handle.id).state == .completed)

        try Data(count: 2_097_152).write(to: file)
        #expect(await waitForInvalidation(handle) != nil)
        #expect(try await service.summary(handle.id).state == .stale)
    }

    @Test func cancellationRetainsANavigablePartialResult() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for directoryIndex in 0 ..< 80 {
            let directory = root.appendingPathComponent("d-\(directoryIndex)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            for fileIndex in 0 ..< 12 {
                try Data(repeating: UInt8(truncatingIfNeeded: fileIndex), count: 1_025).write(
                    to: directory.appendingPathComponent("f-\(fileIndex).bin")
                )
            }
        }
        // Traversal holds at its first entry open until cancellation has been
        // requested, so the scan cannot finish first.
        let gate = TraversalGate()
        defer { gate.release() }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter(beforeEntryOpen: { _ in gate.hold() })
                .scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        try #require(await gate.waitUntilReached(), "traversal never reached its first entry open")
        await service.cancelScan(handle.id)
        gate.release()
        switch await terminalEvent(handle) {
        case .cancelled?:
            break
        case let .failed(failure)?:
            Issue.record("cancelled traversal failed: \(String(describing: failure.error))")
            return
        case let other:
            Issue.record("expected a cancelled terminal, got \(String(describing: other))")
            return
        }
        let summary = try await service.summary(handle.id)
        if case .cancelled = summary.state {} else {
            Issue.record("expected a cancelled retained snapshot")
        }
        #expect(summary.nodeCount >= 1)
        _ = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 2
        ))
    }

    @Test func cancellationAfterCompletionKeepsTheFinishedResult() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("file.bin"))
        let (service, handle) = try await completedScan(root)
        await service.cancelScan(handle.id)
        let summary = try await service.summary(handle.id)
        #expect(summary.state == .completed)
        #expect(summary.nodeCount == 2)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        #expect(hierarchy.items.contains { $0.displayName == "file.bin" })
    }

    @Test func fileRootIsRejectedBeforeAStartedEvent() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("not-a-directory.bin")
        try Data([1]).write(to: file)
        let service = ScanService()
        do {
            _ = try await service.startScan(ScanRequest(
                root: WindowsMetadataAdapter().scanRootToken(atPath: file.path)
            ))
            Issue.record("a file root must not start")
        } catch {
            #expect(error as? ScanStartError == .unsupportedRootKind)
        }
    }

    // A cloud provider recalls a placeholder file opened for its data, so a
    // file root must be rejected from an attribute-only open. A handle that
    // shares nothing refuses every data open of the file but not that one.
    @Test func fileRootIsRejectedWithoutOpeningItsData() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("held.bin")
        try Data([1]).write(to: file)
        let held = file.path.withWideString {
            CreateFileW($0, DWORD(GENERIC_READ), 0, nil, DWORD(OPEN_EXISTING), 0, nil)
        }
        try #require(held != INVALID_HANDLE_VALUE && held != nil)
        defer { CloseHandle(held) }
        do {
            _ = try await ScanService().startScan(ScanRequest(
                root: WindowsMetadataAdapter().scanRootToken(atPath: file.path)
            ))
            Issue.record("a file root must not start")
        } catch {
            #expect(error as? ScanStartError == .unsupportedRootKind)
        }
    }

    /// A Windows call that fails while opening the root reaches
    /// people with the system's own text after the unavailable-folder text.
    @Test func aRootOpenFailureCarriesTheSystemError() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await ScanService().startScan(ScanRequest(
                root: WindowsMetadataAdapter().scanRootToken(atPath: root.path + "\\in<valid")
            ))
            Issue.record("an invalid root name must not start")
        } catch {
            let system = WindowsSystemError(code: DWORD(ERROR_INVALID_NAME)).productMessage
            #expect(system.key == .error_system_text)
            #expect(error as? ScanStartError == .unavailableRootDetail(system))
            #expect(ProductMessage(error: error).english == "The selected folder is unavailable: " + system.english)
        }
    }

    @Test func unicodeComponentRoundTripsThroughRetainedInspection() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Case-é-😀\u{2007}.bin"
        try Data([9]).write(to: root.appendingPathComponent(name))
        let (service, handle) = try await completedScan(root)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let node = try #require(hierarchy.items.first { $0.displayName == name }?.record.id)
        let target = try await service.inspectionTarget(scan: handle.id, node: node)
        let raw = Array(name.utf16).flatMap {
            [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
        }
        #expect(target.relativePathComponents == [raw])
        try await target.revalidate()
    }

    @Test func selectedRootRenameInvalidatesThroughParentWatch() async throws {
        let root = try makeRoot()
        let renamed = root.deletingLastPathComponent()
            .appendingPathComponent(root.lastPathComponent + "-renamed", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: renamed)
        }
        try Data([1]).write(to: root.appendingPathComponent("file"))
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: root, to: renamed)
        let cause = await waitForInvalidation(handle)
        guard case .rootChanged = cause else {
            Issue.record("expected a root change, got \(String(describing: cause))")
            return
        }
        #expect(try await service.summary(handle.id).state == .stale)
    }

    /// When the root's parent path ends in a junction, the parent
    /// watch is on the folder the junction refers to, which holds the root,
    /// so renaming the root there invalidates the snapshot.
    @Test func aRootUnderAJunctionInvalidatesOnRename() async throws {
        let folder = try makeRoot()
        let holder = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: holder)
            try? FileManager.default.removeItem(at: folder)
        }
        let root = folder.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data([1]).write(to: root.appendingPathComponent("file"))
        let link = holder.appendingPathComponent("link", isDirectory: true)
        try createJunction(at: link, target: folder)
        let (service, handle) = try await completedScan(link.appendingPathComponent("root", isDirectory: true))
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: root, to: sibling(of: root, "root-renamed"))
        try await expectRootChange(service, handle)
    }

    @Test func aRootOpenedByAnotherCaseSpellingInvalidatesOnRename() async throws {
        let root = try makeRoot()
        let renamed = sibling(of: root, root.lastPathComponent + "-renamed")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: renamed)
        }
        try Data([1]).write(to: root.appendingPathComponent("file"))
        let (service, handle) = try await completedScan(sibling(of: root, root.lastPathComponent.uppercased()))
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: root, to: renamed)
        try await expectRootChange(service, handle)
    }

    @Test func aCaseOnlyRootRenameInvalidates() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("file"))
        // Opened by one spelling and renamed to a third, so neither record
        // carries the supplied spelling byte for byte.
        let (service, handle) = try await completedScan(sibling(of: root, root.lastPathComponent.uppercased()))
        await service.snapshotDidBecomeVisible(handle.id)
        let name = root.lastPathComponent
        try rename(root, to: sibling(of: root, name.prefix(6).uppercased() + name.dropFirst(6)))
        try await expectRootChange(service, handle)
    }

    @Test func similarlyNamedSiblingsLeaveTheRootCurrent() async throws {
        let root = try makeRoot()
        let renamed = sibling(of: root, root.lastPathComponent + "-renamed")
        let longer = sibling(of: root, root.lastPathComponent + "-other")
        let shorter = sibling(of: root, String(root.lastPathComponent.dropLast()))
        defer {
            for url in [root, renamed, longer, shorter] { try? FileManager.default.removeItem(at: url) }
        }
        try Data([1]).write(to: root.appendingPathComponent("file"))
        // Opened by another case spelling, so matching ignores case here.
        let (service, handle) = try await completedScan(sibling(of: root, root.lastPathComponent.uppercased()))
        await service.snapshotDidBecomeVisible(handle.id)
        try Data([1]).write(to: longer)
        try FileManager.default.moveItem(at: longer, to: shorter)
        try FileManager.default.removeItem(at: shorter)
        try await Task.sleep(for: .seconds(1))
        #expect(try await service.summary(handle.id).state == .completed)
        // The parent watch was live: the root's own rename still stales.
        try FileManager.default.moveItem(at: root, to: renamed)
        try await expectRootChange(service, handle)
    }

    @Test(.enabled(if: shortNamesAvailable, "the temporary folder's volume creates no 8.3 short names"))
    func aRootOpenedByItsShortNameInvalidatesOnRename() async throws {
        let root = try makeLongNamedRoot()
        let renamed = sibling(of: root, root.lastPathComponent + " renamed")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: renamed)
        }
        try Data([1]).write(to: root.appendingPathComponent("file"))
        let short = try #require(Self.shortPath(root))
        try #require(short.lastPathComponent != root.lastPathComponent)
        let (service, handle) = try await completedScan(short)
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: root, to: renamed)
        try await expectRootChange(service, handle)
    }

    // Windows may name the root in the parent record by either name; a
    // rename through the short name is the likeliest to report it.
    @Test(.enabled(if: shortNamesAvailable, "the temporary folder's volume creates no 8.3 short names"))
    func aRootRenamedThroughItsShortNameInvalidates() async throws {
        let root = try makeLongNamedRoot()
        let renamed = sibling(of: root, root.lastPathComponent + " renamed")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: renamed)
        }
        try Data([1]).write(to: root.appendingPathComponent("file"))
        let short = try #require(Self.shortPath(root))
        try #require(short.lastPathComponent != root.lastPathComponent)
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)
        try rename(short, to: renamed)
        try await expectRootChange(service, handle)
    }

    @Test(.enabled(if: caseSensitiveFoldersAvailable, "this host cannot mark a folder case-sensitive"))
    func aCaseSensitiveParentKeepsCaseVariantSiblingsApart() async throws {
        let parent = try makeRoot()
        defer { try? FileManager.default.removeItem(at: parent) }
        try #require(Self.markCaseSensitive(parent))
        let root = parent.appendingPathComponent("Selected", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data([1]).write(to: root.appendingPathComponent("file"))
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)
        // A different entry here, though it folds to the root's name.
        let variant = parent.appendingPathComponent("selected")
        try Data([1]).write(to: variant)
        try rename(variant, to: parent.appendingPathComponent("selected-2"))
        try await Task.sleep(for: .seconds(1))
        #expect(try await service.summary(handle.id).state == .completed)
        try rename(root, to: parent.appendingPathComponent("Selected-2", isDirectory: true))
        try await expectRootChange(service, handle)
    }

    @Test func irrelevantChurnKeepsTheSnapshotCurrent() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // 8 MiB at the root puts the visible threshold (about 8.4 KB) above
        // the one or two clusters any churned file can hold at a time.
        try Data(count: 8_388_608).write(to: root.appendingPathComponent("large.bin"))
        let small = root.appendingPathComponent("small.bin")
        try Data(count: 100).write(to: small)
        let log = root.appendingPathComponent("app.log")
        try Data(count: 10).write(to: log)
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)

        for round in 0 ..< 20 {
            try Data(repeating: UInt8(round), count: 100).write(to: small)
            let temporary = root.appendingPathComponent("~tmp\(round)")
            try Data(count: 1_000).write(to: temporary)
            try FileManager.default.removeItem(at: temporary)
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(count: 10))
            try handle.close()
        }
        let folder = root.appendingPathComponent("new folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(count: 10).write(to: folder.appendingPathComponent("note.txt"))
        try await Task.sleep(for: .seconds(1))
        #expect(try await service.summary(handle.id).state == .completed)

        // The watch was live: a visible change still stales.
        try Data(count: 1_048_576).write(to: root.appendingPathComponent("download.bin"))
        #expect(await waitForInvalidation(handle) == .sizeChanged(path: display(root, "download.bin")))
    }

    @Test func replacingAndRenamingAPresentedFileIsMeasured() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("report.txt")
        try Data(count: 10).write(to: file)
        try anchor(root)
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)
        // ReplaceFile, as Chrome and Office save: rename to a backup, move the
        // replacement into place, delete the backup.
        let replacement = root.appendingPathComponent("report.txt.tmp")
        try Data(count: 20).write(to: replacement)
        // The product holds no handle that could refuse ReplaceFileW, so a
        // failure is another opener's; keep its error code.
        let (replaced, replaceError) = file.path.withWideString { target in
            replacement.path.withWideString { source in
                let replaced = ReplaceFileW(target, source, nil, 0, nil, nil)
                return (replaced, replaced ? DWORD(0) : GetLastError())
            }
        }
        try #require(replaced, "ReplaceFileW failed with Win32 error \(replaceError)")
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("report-old.txt"))
        try await Task.sleep(for: .seconds(1))
        #expect(try await service.summary(handle.id).state == .completed)
        try Data(count: 1_048_576).write(to: root.appendingPathComponent("visible.bin"))
        #expect(await waitForInvalidation(handle) == .sizeChanged(path: display(root, "visible.bin")))
    }

    @Test func renamingAPresentedFolderFallsBackToStale() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(count: 10).write(to: folder.appendingPathComponent("a.jpg"))
        try anchor(root)
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("photos-2026"))
        #expect(await waitForInvalidation(handle) == .uncertainChange(path: display(root, "photos"), .renamed))
    }

    @Test func aPathBeneathAFormerFileIsAKindChange() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = root.appendingPathComponent("entry")
        try Data(count: 10).write(to: entry)
        try anchor(root)
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)
        try FileManager.default.removeItem(at: entry)
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: false)
        try Data(count: 10).write(to: entry.appendingPathComponent("inner"))
        let cause = await waitForInvalidation(handle)
        #expect(cause == .uncertainChange(path: display(root, "entry"), .kindChanged)
            || cause == .uncertainChange(path: display(root, "entry", "inner"), .kindChanged),
            "cause: \(String(describing: cause))")
    }

    @Test func aNewHardLinkIsBoundedByItsAllocation() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = root.appendingPathComponent("owner.bin")
        try Data(count: 10).write(to: owner)
        let large = root.appendingPathComponent("large.bin")
        try Data(repeating: 5, count: 16_777_216).write(to: large)
        try anchor(root)
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)
        func link(_ source: URL, _ name: String) -> Bool {
            root.appendingPathComponent(name).path.withWideString { destination in
                source.path.withWideString { source in CreateHardLinkW(destination, source, nil) }
            }
        }
        // A small file's link cannot change a total visibly, however counted.
        try #require(link(owner, "alias.bin"))
        try await Task.sleep(for: .seconds(1))
        let state = try await service.summary(handle.id).state
        #expect(state == .completed)
        // A large one could.
        try #require(link(large, "large-alias.bin"))
        guard case .uncertainChange(_, .sharedStorage) = await waitForInvalidation(handle) else {
            Issue.record("expected a shared-storage fallback")
            return
        }
    }

    @Test func restatMeasuresAsTheScanAndReadsDeletePendingAsGone() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let streamed = root.appendingPathComponent("streamed.bin")
        try Data(count: 70_000).write(to: streamed)
        try Data(count: 9_000).write(to: URL(fileURLWithPath: streamed.path + ":extra"))
        let (service, handle) = try await completedScan(root)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let scanned = try #require(hierarchy.items.first { $0.displayName == "streamed.bin" }?.record)
        let adapter = WindowsMetadataAdapter()
        #expect(adapter.restat(display(root, "streamed.bin"), fileSystem: .ntfs) == .present(
            kind: .regularFile, bytes: try #require(scanned.reportedBytes), sharedStorage: false))
        #expect(adapter.restat(display(root, "missing.bin"), fileSystem: .ntfs) == .notFound)
        #expect(adapter.restat(display(root, "streamed.bin", "below"), fileSystem: .ntfs) == .notFound)

        // Win32 reports a delete-pending open as access denied; re-stat must not.
        let pending = root.appendingPathComponent("pending.bin")
        try Data(count: 10).write(to: pending)
        let opened = pending.path.withWideString {
            CreateFileW(
                $0, DWORD(DELETE), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil
            )
        }
        let pendingHandle = try #require(opened == INVALID_HANDLE_VALUE ? nil : opened)
        defer { CloseHandle(pendingHandle) }
        // FILE_DISPOSITION_INFO is one BOOLEAN, DeleteFile.
        var deleteFile: UInt8 = 1
        let marked = SetFileInformationByHandle(pendingHandle, FileDispositionInfo, &deleteFile, 1)
        try #require(marked)
        #expect(adapter.restat(display(root, "pending.bin"), fileSystem: .ntfs) == .notFound)
    }

    @Test func anUnmeasurableEntryFallsBackToStale() async throws {
        let root = try makeRoot()
        let outside = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try Data(count: 10).write(to: root.appendingPathComponent("file"))
        try anchor(root)
        let (service, handle) = try await completedScan(root)
        await service.snapshotDidBecomeVisible(handle.id)
        // A junction's target decides how the scan counts it; re-stat cannot.
        let link = root.appendingPathComponent("link", isDirectory: true)
        try createJunction(at: link, target: outside)
        #expect(await waitForInvalidation(handle) == .uncertainChange(path: display(root, "link"), .restatFailed))
    }

    @Test func junctionPoliciesFollowOnlyProvedContainedTargets() async throws {
        let root = try makeRoot()
        let outside = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let target = root.appendingPathComponent("z-target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data([1]).write(to: target.appendingPathComponent("inside.bin"))
        try Data([2]).write(to: outside.appendingPathComponent("outside.bin"))
        let insideLink = root.appendingPathComponent("a-inside-link", isDirectory: true)
        let outsideLink = root.appendingPathComponent("b-outside-link", isDirectory: true)
        try createJunction(at: insideLink, target: target)
        try createJunction(at: outsideLink, target: outside)
        try #require(FileManager.default.fileExists(
            atPath: insideLink.appendingPathComponent("inside.bin").path
        ))

        let (noFollowService, noFollowHandle) = try await completedScan(root)
        let noFollow = try await noFollowService.projection(HierarchyQuery(
            scan: noFollowHandle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 3
        ))
        let noFollowInside = try #require(
            noFollow.items.first { $0.displayName == "a-inside-link" }
        )
        #expect(noFollowInside.record.kind == .symbolicLink)
        #expect(!noFollowInside.record.flags.contains(.followedSymbolicLink))
        #expect(!noFollow.items.contains { $0.record.parent == noFollowInside.record.id })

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
                Issue.record("junction traversal failed: \(String(describing: failure.error))")
                break
            }
        }
        try #require(finished)
        let followed = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 3
        ))
        let inside = try #require(followed.items.first { $0.displayName == "a-inside-link" })
        let external = try #require(followed.items.first { $0.displayName == "b-outside-link" })
        #expect(inside.record.flags.contains(.followedSymbolicLink))
        #expect(!external.record.flags.contains(.followedSymbolicLink))
        #expect(!followed.items.contains { $0.record.parent == external.record.id })
        #expect(followed.items.contains { $0.record.flags.contains(.repeatedDirectory) })
        #expect(followed.items.filter { $0.displayName == "inside.bin" }.count == 1)
        #expect(!followed.items.contains { $0.displayName == "outside.bin" })
    }

    /// A file the scan reached through a followed junction,
    /// which won deduplication, is inspected and revalidated through that
    /// junction. Retargeting the junction to another folder in the root that
    /// holds a hard link to the same file makes it unavailable, though the
    /// path still names an object with the scanned file ID. Gather never
    /// walks through the junction.
    @Test func inspectionReachesAFileUnderAFollowedAliasUntilItIsRetargeted() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("z-target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data([1]).write(to: target.appendingPathComponent("inside.bin"))
        let alias = root.appendingPathComponent("a-alias", isDirectory: true)
        try createJunction(at: alias, target: target)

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
                Issue.record("junction traversal failed: \(String(describing: failure.error))")
                break
            }
        }
        try #require(finished)
        let tree = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 3
        ))
        let aliasItem = try #require(tree.items.first { $0.displayName == "a-alias" })
        #expect(aliasItem.record.flags.contains(.followedSymbolicLink))
        let file = try #require(tree.items.first {
            $0.displayName == "inside.bin" && $0.record.parent == aliasItem.record.id
        })
        func utf16LE(_ name: String) -> [UInt8] {
            name.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
        }

        let inspected = try await service.inspectionTarget(scan: handle.id, node: file.record.id)
        #expect(inspected.relativePathComponents == [utf16LE("a-alias"), utf16LE("inside.bin")])
        try await inspected.revalidate()
        #expect(throws: (any Error).self) {
            _ = try WindowsGatheredActions.prepare(inspected, root: root.path)
        }

        let other = root.appendingPathComponent("y-other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        // Foundation's linkItem makes a symbolic link on Windows, which needs
        // symlink rights; the fixture needs a hard link.
        let linked = other.appendingPathComponent("inside.bin").path.withWideString { destination in
            target.appendingPathComponent("inside.bin").path.withWideString { source in
                CreateHardLinkW(destination, source, nil)
            }
        }
        try #require(linked, "CreateHardLinkW failed with error \(GetLastError())")
        try WindowsTestJunction.set(on: alias, target: other)
        try #require(FileManager.default.fileExists(atPath: alias.appendingPathComponent("inside.bin").path))
        await #expect(throws: (any Error).self) { try await inspected.revalidate() }
        await #expect(throws: (any Error).self) {
            _ = try await service.inspectionTarget(scan: handle.id, node: file.record.id)
        }
    }

    @Test func sparseCompressedAndResidentFilesUseAllocatedBytes() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sparse = root.appendingPathComponent("sparse.bin")
        let compressed = root.appendingPathComponent("compressed.bin")
        let resident = root.appendingPathComponent("resident.bin")
        try createSparseFile(at: sparse, logicalBytes: 64 * 1_024 * 1_024)
        try Data(repeating: 0x41, count: 2 * 1_024 * 1_024).write(to: compressed)
        try enableCompression(at: compressed)
        try Data([1]).write(to: resident)

        let (service, handle) = try await completedScan(root)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ))
        let sparseItem = try #require(hierarchy.items.first { $0.displayName == "sparse.bin" })
        let compressedItem = try #require(
            hierarchy.items.first { $0.displayName == "compressed.bin" }
        )
        let residentItem = try #require(
            hierarchy.items.first { $0.displayName == "resident.bin" }
        )
        #expect(sparseItem.record.reportedBytes == 0)
        #expect((compressedItem.record.reportedBytes ?? UInt64.max) < 2 * 1_024 * 1_024)
        #expect(residentItem.record.reportedBytes != 1)
        #expect((residentItem.record.reportedBytes ?? UInt64.max) < 4_096)
    }

    @Test func longPathTraversesAndRevalidatesWithoutPathReconstruction() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let components = (0 ..< 8).map { "component-\($0)-abcdefghijklmnop" }
        let fileName = "deep-file.bin"
        try createExtendedLengthTree(root: root, components: components, fileName: fileName)
        #expect((components.reduce(root.path) { $0 + "\\" + $1 } + "\\" + fileName).utf16.count > 260)

        let (service, handle, summary) = try await completedScanWithSummary(root)
        #expect(summary.nodeCount == components.count + 2)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 16
        ))
        let file = try #require(hierarchy.items.first { $0.displayName == fileName })
        let target = try await service.inspectionTarget(scan: handle.id, node: file.record.id)
        #expect(target.relativePathComponents.count == components.count + 1)
        try await target.revalidate()
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-native-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    /// Adds enough names to `folder` to move its index out of its file
    /// record, and returns the index's allocation, as the folder's handle's
    /// standard query reports it.
    private func growIndex(of folder: URL) throws -> UInt64 {
        for index in 0 ..< 200 {
            try Data([1]).write(to: folder.appendingPathComponent(
                String(format: "an-entry-with-a-long-enough-name-%03d.bin", index)
            ))
        }
        return try standardAllocation(of: folder)
    }

    /// What the standard query reports for `url`: a folder's index, or a
    /// stream's allocation for a `path:name` stream.
    private func standardAllocation(of url: URL) throws -> UInt64 {
        let opened = url.path.withWideString {
            CreateFileW(
                $0, DWORD(FILE_READ_ATTRIBUTES), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil
            )
        }
        let handle = try #require(opened == INVALID_HANDLE_VALUE ? nil : opened)
        defer { CloseHandle(handle) }
        var standard = FILE_STANDARD_INFO()
        try #require(GetFileInformationByHandleEx(
            handle, FileStandardInfo, &standard, DWORD(MemoryLayout.size(ofValue: standard))
        ))
        return UInt64(standard.AllocationSize.QuadPart)
    }

    /// A root whose name is not a valid 8.3 name, so a volume that makes
    /// short names gives it one.
    private func makeLongNamedRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit long named root \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func sibling(of url: URL, _ name: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
    }

    /// Renames with `MoveFileExW`, which also takes a case-only rename.
    private func rename(_ source: URL, to destination: URL) throws {
        let moved = source.path.withWideString { from in
            destination.path.withWideString { to in MoveFileExW(from, to, 0) }
        }
        guard moved else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func shortPath(_ url: URL) -> URL? {
        url.path.withWideString { source -> URL? in
            var buffer = [WCHAR](repeating: 0, count: 32_768)
            let length = Int(GetShortPathNameW(source, &buffer, DWORD(buffer.count)))
            guard length != 0, length < buffer.count else { return nil }
            return URL(
                fileURLWithPath: String(decoding: buffer.prefix(length), as: UTF16.self),
                isDirectory: true
            )
        }
    }

    private static let shortNamesAvailable: Bool = {
        let probe = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit short name probe \(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: probe, withIntermediateDirectories: false)) != nil
        else { return false }
        defer { try? FileManager.default.removeItem(at: probe) }
        guard let short = shortPath(probe) else { return false }
        return short.lastPathComponent != probe.lastPathComponent
    }()

    /// Marks an empty owned folder case-sensitive. False when the host
    /// cannot (the filesystem or Windows lacks per-directory case sensitivity).
    private static func markCaseSensitive(_ folder: URL) -> Bool {
        let handle = folder.path.withWideString {
            CreateFileW(
                $0,
                DWORD(FILE_WRITE_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else { return false }
        defer { CloseHandle(handle) }
        var info = FILE_CASE_SENSITIVE_INFO(Flags: ULONG(FILE_CS_FLAG_CASE_SENSITIVE_DIR))
        return SetFileInformationByHandle(
            handle, FileCaseSensitiveInfo, &info, DWORD(MemoryLayout.size(ofValue: info))
        )
    }

    private static let caseSensitiveFoldersAvailable: Bool = {
        let probe = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-case-probe-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: probe, withIntermediateDirectories: false)) != nil
        else { return false }
        defer { try? FileManager.default.removeItem(at: probe) }
        return markCaseSensitive(probe)
    }()

    private func expectRootChange(_ service: ScanService, _ handle: ScanHandle) async throws {
        let cause = await waitForInvalidation(handle)
        guard case .rootChanged = cause else {
            Issue.record("expected a root change, got \(String(describing: cause))")
            return
        }
        #expect(try await service.summary(handle.id).state == .stale)
    }

    private func completedScan(_ root: URL) async throws -> (ScanService, ScanHandle) {
        let (service, handle, _) = try await completedScanWithSummary(root)
        return (service, handle)
    }

    private func completedScanWithSummary(
        _ root: URL,
        adapter: WindowsMetadataAdapter = WindowsMetadataAdapter()
    ) async throws -> (ScanService, ScanHandle, ScanSummary) {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: adapter.scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case let .failed(failure) = event {
                Issue.record("native traversal failed: \(String(describing: failure.error))")
                break
            }
        }
        try #require(finished)
        return (service, handle, try await service.summary(handle.id))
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

    /// The scan's traversal terminal (`.finished`, `.cancelled` or `.failed`),
    /// or nil when none arrives within `timeout` or the stream ends. On the
    /// deadline, or when this task is cancelled, the consumer is cancelled and
    /// joined before this returns.
    private func terminalEvent(
        _ handle: ScanHandle,
        timeout: Duration = .seconds(30)
    ) async -> ScanEvent? {
        await withTaskGroup(of: ScanEvent?.self) { group in
            group.addTask {
                for await event in handle.events {
                    switch event {
                    case .finished, .cancelled, .failed: return event
                    default: continue
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// An 8 MiB file, so incidental allocation changes stay below the visible
    /// threshold and only the fallback under test can stale the snapshot.
    private func anchor(_ root: URL) throws {
        try Data(count: 8_388_608).write(to: root.appendingPathComponent("anchor.bin"))
    }

    /// The display path the Windows watch reports beneath a fixture root.
    private func display(_ root: URL, _ components: String...) -> String {
        display(root, components)
    }

    private func display(_ root: URL, _ components: [String]) -> String {
        ([WindowsInvalidationMonitor.displayRoot(root.path)] + components).joined(separator: "\\")
    }

    private func createJunction(at link: URL, target: URL) throws {
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: false)
        try WindowsTestJunction.set(on: link, target: target)
    }

    private func createSparseFile(at url: URL, logicalBytes: Int64) throws {
        let handle = url.path.withWideString {
            CreateFileW(
                $0,
                DWORD(GENERIC_WRITE),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(CREATE_NEW),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { CloseHandle(handle) }
        var returned: DWORD = 0
        guard DeviceIoControl(
            handle,
            DWORD(0x0009_00c4),
            nil,
            0,
            nil,
            0,
            &returned,
            nil
        ) else { throw CocoaError(.fileWriteUnknown) }
        var distance = LARGE_INTEGER()
        distance.QuadPart = logicalBytes
        guard SetFilePointerEx(handle, distance, nil, DWORD(FILE_BEGIN)), SetEndOfFile(handle) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func enableCompression(at url: URL) throws {
        let handle = url.path.withWideString {
            CreateFileW(
                $0,
                DWORD(0xc000_0000),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { CloseHandle(handle) }
        var format = UInt16(COMPRESSION_FORMAT_DEFAULT)
        var returned: DWORD = 0
        guard DeviceIoControl(
            handle,
            DWORD(0x0009_c040),
            &format,
            DWORD(MemoryLayout.size(ofValue: format)),
            nil,
            0,
            &returned,
            nil
        ) else { throw CocoaError(.fileWriteUnknown) }
    }

    private func createExtendedLengthTree(
        root: URL,
        components: [String],
        fileName: String
    ) throws {
        var current = "\\\\?\\" + root.path.replacingOccurrences(of: "/", with: "\\")
        for component in components {
            current += "\\" + component
            let created = current.withWideString { CreateDirectoryW($0, nil) }
            guard created || GetLastError() == DWORD(ERROR_ALREADY_EXISTS) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let filePath = current + "\\" + fileName
        let handle = filePath.withWideString {
            CreateFileW(
                $0,
                DWORD(GENERIC_WRITE),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(CREATE_NEW),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { CloseHandle(handle) }
        var byte: UInt8 = 1
        var written: DWORD = 0
        guard WriteFile(handle, &byte, 1, &written, nil), written == 1 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// Holds the first caller of `hold()` until `release()`, or for at most
/// `bound`, so a test that never releases cannot hang traversal. Later
/// callers pass straight through.
private final class TraversalGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var reached = false
    private var released = false
    private let bound: TimeInterval

    init(bound: TimeInterval = 30) {
        self.bound = bound
    }

    func hold() {
        condition.lock()
        defer { condition.unlock() }
        guard !reached else { return }
        reached = true
        let deadline = Date(timeIntervalSinceNow: bound)
        while !released, condition.wait(until: deadline) {}
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    /// Whether a caller reached `hold()` within `timeout`; false sooner when
    /// the waiting task is cancelled.
    func waitUntilReached(timeout: Duration = .seconds(30)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if condition.withLock({ reached }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition.withLock { reached }
    }
}

private extension String {
    func withWideString<Result>(_ body: (UnsafePointer<WCHAR>) throws -> Result) rethrows -> Result {
        var units = Array(utf16)
        units.append(0)
        return try units.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}
