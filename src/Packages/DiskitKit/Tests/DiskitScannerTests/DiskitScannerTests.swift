@testable import DiskitScanner
import XCTest

final class DiskitScannerTests: XCTestCase {
    func testSmallObjectAggregationUsesStrictThresholdAndConservesBytes() throws {
        let root = NodeID(rawValue: 0)
        let nodes = [
            SmallObjectAggregationNode(id: NodeID(rawValue: 1), parent: root, bytes: 2_999),
            SmallObjectAggregationNode(id: NodeID(rawValue: 2), parent: root, bytes: 3_000),
            SmallObjectAggregationNode(id: NodeID(rawValue: 3), parent: root, bytes: 3_001),
            SmallObjectAggregationNode(id: NodeID(rawValue: 4), parent: root, bytes: 0),
        ]

        let groups = SmallObjectAggregator.make(nodes: nodes, rootBytes: 1_000_000)

        XCTAssertEqual(groups.count, 1)
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group.id, NodeID(rawValue: 1))
        XCTAssertEqual(group.parent, root)
        XCTAssertEqual(group.memberIDs, [NodeID(rawValue: 1), NodeID(rawValue: 4)])
        XCTAssertEqual(group.bytes, 2_999)
        let retained = nodes.filter { !Set(group.memberIDs).contains($0.id) }
        XCTAssertEqual(retained.reduce(0) { $0 + $1.bytes } + group.bytes, 9_000)
    }

    func testSmallObjectAggregationIsParentLocalAndDeterministic() {
        let nodes = [
            SmallObjectAggregationNode(id: NodeID(rawValue: 4), parent: NodeID(rawValue: 10), bytes: 10),
            SmallObjectAggregationNode(id: NodeID(rawValue: 3), parent: NodeID(rawValue: 10), bytes: 10),
            SmallObjectAggregationNode(id: NodeID(rawValue: 2), parent: NodeID(rawValue: 20), bytes: 10),
            SmallObjectAggregationNode(id: NodeID(rawValue: 1), parent: NodeID(rawValue: 20), bytes: 10),
        ]

        let groups = SmallObjectAggregator.make(nodes: nodes, rootBytes: 10_000)

        XCTAssertEqual(groups.map(\.parent), [NodeID(rawValue: 10), NodeID(rawValue: 20)])
        XCTAssertEqual(groups[0].memberIDs, [NodeID(rawValue: 3), NodeID(rawValue: 4)])
        XCTAssertEqual(groups[1].memberIDs, [NodeID(rawValue: 1), NodeID(rawValue: 2)])
    }

    private let scope = VolumeScopeID(low: 7)

    func testFakeAdapterBuildsArenaAndAggregatesDirectories() async throws {
        let adapter = FakeAdapter(rootBytes: 4)
        let store = adapter.store

        let users = try await adapter.insert(
            .init(displayName: "Users", kind: .directory, reportedBytes: 2),
            under: store.rootID
        )
        try await adapter.begin(users)
        let photo = try await adapter.insert(
            .init(displayName: "photo.raw", kind: .regularFile, reportedBytes: 10),
            under: users
        )
        try await adapter.complete(photo)
        try await adapter.complete(users)
        try await adapter.complete(store.rootID)

        let root = try await store.record(store.rootID)
        let children = try await store.children(of: store.rootID)
        let snapshot = await store.snapshot()

        XCTAssertEqual(root.aggregateBytes, 16)
        XCTAssertEqual(root.completeness, .complete)
        XCTAssertEqual(children, [users])
        XCTAssertEqual(snapshot.records.count, 3)
        XCTAssertEqual(snapshot.displayName(for: snapshot.records[2].name), "photo.raw")
    }

    func testUnknownBytesRemainUnknownAndMakeAncestorsIncomplete() async throws {
        let adapter = FakeAdapter(rootBytes: 1)
        let store = adapter.store
        let unknown = try await adapter.insert(
            .init(displayName: "placeholder", kind: .regularFile, reportedBytes: nil),
            under: store.rootID
        )
        try await adapter.complete(unknown)
        try await adapter.complete(store.rootID)

        let leaf = try await store.record(unknown)
        let root = try await store.record(store.rootID)

        XCTAssertNil(leaf.reportedBytes)
        XCTAssertTrue(leaf.flags.contains(.metadataUnavailable))
        XCTAssertEqual(
            leaf.completeness,
            .incomplete(knownBytes: 0, reasonSummary: .unknownBytes)
        )
        XCTAssertEqual(
            root.completeness,
            .incomplete(
                knownBytes: 1,
                reasonSummary: [.unknownBytes, .unknownDescendants]
            )
        )
    }

    func testLaterLexicographicallySmallerHardLinkAtomicallyBecomesOwner() async throws {
        let adapter = FakeAdapter(rootBytes: 0)
        let store = adapter.store
        let identity = StorageIdentity.hardLink(
            StorageObjectKey(scope: scope, object: 42)
        )
        let zDirectory = try await adapter.insert(
            .init(displayName: "z", kind: .directory, reportedBytes: 0),
            under: store.rootID
        )
        let aDirectory = try await adapter.insert(
            .init(displayName: "a", kind: .directory, reportedBytes: 0),
            under: store.rootID
        )
        let first = try await adapter.insert(
            .init(
                displayName: "shared.bin",
                kind: .regularFile,
                reportedBytes: 100,
                storageIdentity: identity
            ),
            under: zDirectory
        )
        let middle = try await adapter.insert(
            .init(
                displayName: "shared-copy.bin",
                kind: .regularFile,
                reportedBytes: 100,
                storageIdentity: identity
            ),
            under: zDirectory
        )
        let revisionBeforeMove = await store.revision
        let second = try await adapter.insert(
            .init(
                displayName: "shared.bin",
                kind: .regularFile,
                reportedBytes: 100,
                storageIdentity: identity
            ),
            under: aDirectory
        )

        let oldOwner = try await store.record(first)
        let oldReference = try await store.record(middle)
        let newOwner = try await store.record(second)
        let root = try await store.record(store.rootID)
        let revisionAfterMove = await store.revision

        XCTAssertEqual(oldOwner.reportedBytes, 100)
        XCTAssertEqual(oldOwner.contributedBytes, 0)
        XCTAssertEqual(oldOwner.aggregateBytes, 0)
        XCTAssertEqual(oldOwner.storageOwner, second)
        XCTAssertTrue(oldOwner.flags.contains(.storageReference))
        XCTAssertEqual(oldReference.storageOwner, second)
        XCTAssertEqual(newOwner.contributedBytes, 100)
        XCTAssertEqual(newOwner.storageOwner, second)
        XCTAssertTrue(newOwner.flags.contains(.storageOwner))
        XCTAssertEqual(root.aggregateBytes, 100)
        XCTAssertEqual(revisionAfterMove.rawValue, revisionBeforeMove.rawValue + 1)
    }

    func testDescendingHardLinkDiscoveryKeepsOwnerWritesLinear() async throws {
        let store = FakeAdapter(rootBytes: 0).store
        for entry in descendingHardLinks() {
            let id = try await store.insert(entry, under: store.rootID)
            let newest = try await store.record(id)
            let root = try await store.record(store.rootID)
            XCTAssertEqual(newest.storageOwner, id)
            XCTAssertEqual(root.aggregateBytes, 10)
        }
        await assertDescendingHardLinkOwnership(store)
    }

    func testDescendingHardLinkAttributedDiscoveryKeepsOwnerWritesLinear() async throws {
        let store = FakeAdapter(rootBytes: 0).store
        let inserted = try await store.insertInitialChildren(
            descendingHardLinks().map { .init(entry: $0, lifecycle: .complete([])) },
            under: store.rootID,
            attribution: TreeStoreInsertionAttribution()
        )
        XCTAssertEqual(inserted.count, descendingHardLinkCount)
        await assertDescendingHardLinkOwnership(store)
    }

    /// A storage owner's measured bytes move its ancestors and advance the
    /// revision; a storage reference's change only its own reported bytes,
    /// since it contributes nothing.
    func testMeasuredBytesRespectStorageOwnership() async throws {
        let store = FakeAdapter(rootBytes: 0).store
        let identity = StorageIdentity.hardLink(StorageObjectKey(scope: VolumeScopeID(low: 1), object: 9))
        let inserted = try await store.insertInitialChildren([
            .init(entry: DiscoveredEntry(
                displayName: "a", kind: .directory, reportedBytes: 0, storageIdentity: identity
            ), lifecycle: .enumerating),
            .init(entry: DiscoveredEntry(
                displayName: "b", kind: .directory, reportedBytes: 0, storageIdentity: identity
            ), lifecycle: .complete([])),
        ], under: store.rootID)
        let owner = NodeID(rawValue: UInt32(inserted.first!))
        let reference = NodeID(rawValue: UInt32(inserted.last!))
        let before = await store.snapshot().revision
        _ = try await store.insertInitialChildren([], under: owner, measuredBytes: 4_096)
        let measured = await store.snapshot().revision
        XCTAssertGreaterThan(measured.rawValue, before.rawValue)
        let ownerRecord = try await store.record(owner)
        XCTAssertEqual(ownerRecord.reportedBytes, 4_096)
        XCTAssertEqual(ownerRecord.contributedBytes, 4_096)
        XCTAssertEqual(ownerRecord.aggregateBytes, 4_096)
        _ = try await store.insertInitialChildren([], under: reference, measuredBytes: 8_192)
        let referenceRecord = try await store.record(reference)
        XCTAssertEqual(referenceRecord.reportedBytes, 8_192)
        XCTAssertEqual(referenceRecord.contributedBytes, 0)
        XCTAssertEqual(referenceRecord.aggregateBytes, 0)
        let rootRecord = try await store.record(store.rootID)
        XCTAssertEqual(rootRecord.aggregateBytes, 4_096)
        // An unchanged measurement changes nothing, not even the revision.
        let settled = await store.snapshot().revision
        _ = try await store.insertInitialChildren([], under: owner, measuredBytes: 4_096)
        let unchanged = await store.snapshot().revision
        XCTAssertEqual(unchanged, settled)
    }

    func testDescendingHardLinkImportKeepsOwnerWritesLinear() async throws {
        let store = FakeAdapter(rootBytes: 0).store
        try await store.beginContainer(store.rootID)
        let result = try await store.importCompleteTree(ScannerTreeImport(
            nodes: descendingHardLinks().map {
                ScannerTreeImportNode(parent: 0, entry: $0)
            },
            traversedContainerCount: 1,
            issueCount: 0,
            issueCounts: [],
            warnings: []
        ))
        guard case .completed(insertedNodes: descendingHardLinkCount) = result else {
            return XCTFail("the import must complete with every link")
        }
        await assertDescendingHardLinkOwnership(store)
    }

    /// A batch adds its bytes to the ancestors in one walk and advances the
    /// revision once. Its records must end as inserting the same
    /// entries one at a time leaves them: with ownership moving from an entry
    /// of the same batch and from one inserted earlier, unknown sizes,
    /// reasons, and a batch whose sum overflows.
    func testBatchedInsertionMatchesPerEntryInsertion() async throws {
        let link = StorageIdentity.hardLink(StorageObjectKey(scope: scope, object: 31))
        let clone = StorageIdentity.fullClone(StorageObjectKey(scope: scope, object: 32))
        func folder(_ name: String) -> TreeStore.InitialChild {
            .init(entry: .init(displayName: name, kind: .directory, reportedBytes: 0), lifecycle: .enumerating)
        }
        func file(
            _ name: String,
            _ bytes: UInt64?,
            _ identity: StorageIdentity? = nil,
            reasons: IncompletenessReasons = []
        ) -> TreeStore.InitialChild {
            .init(
                entry: .init(displayName: name, kind: .regularFile, reportedBytes: bytes, storageIdentity: identity),
                lifecycle: .complete(reasons)
            )
        }
        // Ids follow insertion order: b 1, o 2, z 3.
        let batches: [(parent: UInt32, children: [TreeStore.InitialChild])] = [
            (0, [folder("b"), folder("o"), folder("z"), file("top.bin", 10)]),
            // "copy.bin" takes the link from "shared.bin" of the same batch.
            (3, [file("shared.bin", 100, link), file("unknown", nil), file("copy.bin", 100, link),
                 file("clone-a", 50, clone), file("clone-b", 50, clone),
                 file("warned", 7, reasons: .unknownDescendants)]),
            // "b/h.bin" takes it from "z/copy.bin", inserted by an earlier batch.
            (1, [file("before.bin", 5), file("h.bin", 100, link), file("after.bin", 6)]),
            (2, [file("huge", UInt64.max - 5), file("more", 10)]),
            // "a.bin" takes it from "b/h.bin" once the root has overflowed.
            (0, [file("zz.bin", 3), file("a.bin", 100, link)]),
        ]
        let perEntry = FakeAdapter(rootBytes: 1).store
        let batched = FakeAdapter(rootBytes: 1).store
        let attributed = FakeAdapter(rootBytes: 1).store
        for store in [perEntry, batched, attributed] {
            try await store.beginContainer(store.rootID)
        }
        for (offset, batch) in batches.enumerated() {
            let parent = NodeID(rawValue: batch.parent)
            for child in batch.children {
                let id = try await perEntry.insert(child.entry, under: parent)
                switch child.lifecycle {
                case .enumerating: try await perEntry.beginContainer(id)
                case let .complete(reasons): try await perEntry.complete(id, reasons: reasons)
                }
            }
            let before = await batched.revision
            let ids = try await batched.insertInitialChildren(batch.children, under: parent)
            let after = await batched.revision
            let attributedIDs = try await attributed.insertInitialChildren(
                batch.children, under: parent, attribution: TreeStoreInsertionAttribution())
            let expected = await perEntry.snapshot().records
            let batchedRecords = await batched.snapshot().records
            let attributedRecords = await attributed.snapshot().records
            let expectedOrder = try await perEntry.children(of: parent)
            let batchedOrder = try await batched.children(of: parent)
            XCTAssertEqual(after.rawValue, before.rawValue + 1, "batch \(offset): one revision")
            XCTAssertEqual(ids, attributedIDs, "batch \(offset)")
            XCTAssertEqual(batchedRecords, expected, "batch \(offset)")
            XCTAssertEqual(attributedRecords, expected, "batch \(offset)")
            XCTAssertEqual(batchedOrder, expectedOrder, "batch \(offset)")
        }
        // The fixture reaches the cases it names.
        let records = await batched.snapshot().records
        XCTAssertEqual(records[1].aggregateBytes, 11)
        XCTAssertEqual(records[3].aggregateBytes, 57)
        XCTAssertEqual(records[2].aggregateBytes, .max)
        XCTAssertTrue(records[2].flags.contains(.arithmeticOverflow))
        XCTAssertTrue(records[0].flags.contains(.arithmeticOverflow))
        XCTAssertEqual(records.last?.storageOwner, records.last?.id)
        XCTAssertEqual(records.filter { $0.flags.contains(.storageOwner) && $0.storageOwner != nil }.count, 2)
    }

    private let descendingHardLinkCount = 200

    /// One hard-link identity discovered under successively smaller names, so
    /// every entry takes ownership from the one before it.
    private func descendingHardLinks() -> [DiscoveredEntry] {
        let identity = StorageIdentity.hardLink(
            StorageObjectKey(scope: scope, object: 157)
        )
        return (0..<descendingHardLinkCount).reversed().map { index in
            DiscoveredEntry(
                displayName: "link-\(1_000 + index)",
                kind: .regularFile,
                reportedBytes: 10,
                storageIdentity: identity
            )
        }
    }

    private func assertDescendingHardLinkOwnership(
        _ store: TreeStore,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let snapshot = await store.snapshot()
        let ownerWrites = await store.storageOwnerWriteCount
        // The last entry discovered has the smallest name.
        let owner = NodeID(rawValue: UInt32(descendingHardLinkCount))
        XCTAssertEqual(
            snapshot.records.count,
            descendingHardLinkCount + 1,
            file: file,
            line: line
        )
        XCTAssertEqual(snapshot.records[0].aggregateBytes, 10, file: file, line: line)
        XCTAssertNil(snapshot.records[0].storageOwner, file: file, line: line)
        let links = snapshot.records.dropFirst()
        XCTAssertTrue(
            links.allSatisfy { $0.storageOwner == owner },
            "every link must export the canonical owner",
            file: file,
            line: line
        )
        XCTAssertEqual(
            links.filter { $0.flags.contains(.storageOwner) }.map(\.id),
            [owner],
            file: file,
            line: line
        )
        XCTAssertEqual(
            links.filter { $0.flags.contains(.storageReference) }.count,
            descendingHardLinkCount - 1,
            file: file,
            line: line
        )
        XCTAssertEqual(
            links.map(\.contributedBytes).reduce(0, +),
            10,
            file: file,
            line: line
        )
        XCTAssertEqual(
            links.map(\.aggregateBytes).reduce(0, +),
            10,
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            ownerWrites,
            2 * descendingHardLinkCount,
            "owner writes must stay linear in the entries discovered",
            file: file,
            line: line
        )
    }

    func testFullClonesDeduplicateButDistinctIdentityKindsDoNotCollide() async throws {
        let adapter = FakeAdapter(rootBytes: 0)
        let store = adapter.store
        let key = StorageObjectKey(scope: scope, object: 99)
        let cloneOwner = try await adapter.insert(
            .init(
                displayName: "a-clone",
                kind: .regularFile,
                reportedBytes: 50,
                storageIdentity: .fullClone(key)
            ),
            under: store.rootID
        )
        let cloneReference = try await adapter.insert(
            .init(
                displayName: "b-clone",
                kind: .regularFile,
                reportedBytes: 50,
                storageIdentity: .fullClone(key)
            ),
            under: store.rootID
        )
        let hardLink = try await adapter.insert(
            .init(
                displayName: "hard-link",
                kind: .regularFile,
                reportedBytes: 50,
                storageIdentity: .hardLink(key)
            ),
            under: store.rootID
        )

        let owner = try await store.record(cloneOwner)
        let reference = try await store.record(cloneReference)
        let separate = try await store.record(hardLink)
        let root = try await store.record(store.rootID)

        XCTAssertEqual(owner.contributedBytes, 50)
        XCTAssertEqual(reference.contributedBytes, 0)
        XCTAssertEqual(reference.storageOwner, cloneOwner)
        XCTAssertEqual(separate.contributedBytes, 50)
        XCTAssertEqual(root.aggregateBytes, 100)
    }

    func testRepeatedDirectoryIdentityIsRetainedAsReference() async throws {
        let adapter = FakeAdapter(rootBytes: 0)
        let store = adapter.store
        let identity = StorageIdentity.hardLink(
            StorageObjectKey(scope: scope, object: 123)
        )
        let owner = try await adapter.insert(
            .init(
                displayName: "a-directory",
                kind: .directory,
                reportedBytes: 8,
                storageIdentity: identity
            ),
            under: store.rootID
        )
        let reference = try await adapter.insert(
            .init(
                displayName: "b-directory",
                kind: .directory,
                reportedBytes: 8,
                storageIdentity: identity
            ),
            under: store.rootID
        )

        let ownerRecord = try await store.record(owner)
        let referenceRecord = try await store.record(reference)

        XCTAssertTrue(ownerRecord.flags.contains(.storageOwner))
        XCTAssertEqual(referenceRecord.storageOwner, owner)
        XCTAssertTrue(referenceRecord.flags.contains(.storageReference))
        XCTAssertTrue(referenceRecord.flags.contains(.repeatedDirectory))
        XCTAssertEqual(referenceRecord.contributedBytes, 0)
    }

    func testRepeatedDirectoryOwnershipNeverMovesAfterTraversalCanBeScheduled() async throws {
        let adapter = FakeAdapter(rootBytes: 0)
        let store = adapter.store
        let identity = StorageIdentity.hardLink(
            StorageObjectKey(scope: scope, object: 124)
        )
        let first = try await adapter.insert(
            .init(
                displayName: "z-first-directory",
                kind: .directory,
                reportedBytes: 8,
                storageIdentity: identity
            ),
            under: store.rootID
        )
        let lexicallyEarlier = try await adapter.insert(
            .init(
                displayName: "a-later-directory",
                kind: .directory,
                reportedBytes: 8,
                storageIdentity: identity
            ),
            under: store.rootID
        )

        let firstRecord = try await store.record(first)
        let laterRecord = try await store.record(lexicallyEarlier)
        XCTAssertTrue(firstRecord.flags.contains(.storageOwner))
        XCTAssertFalse(firstRecord.flags.contains(.repeatedDirectory))
        XCTAssertEqual(laterRecord.storageOwner, first)
        XCTAssertTrue(laterRecord.flags.contains(.repeatedDirectory))
        XCTAssertEqual(laterRecord.aggregateBytes, 0)
    }

    func testCheckedAggregationSaturatesAndMarksOverflowIncomplete() async throws {
        let adapter = FakeAdapter(rootBytes: UInt64.max)
        let store = adapter.store
        let child = try await adapter.insert(
            .init(displayName: "one-more", kind: .regularFile, reportedBytes: 1),
            under: store.rootID
        )
        try await adapter.complete(child)
        try await adapter.complete(store.rootID)

        let root = try await store.record(store.rootID)

        XCTAssertEqual(root.aggregateBytes, UInt64.max)
        XCTAssertTrue(root.flags.contains(.arithmeticOverflow))
        XCTAssertEqual(
            root.completeness,
            .incomplete(knownBytes: UInt64.max, reasonSummary: .arithmeticOverflow)
        )
    }

    func testCancellationStopsDiscoveryAndRetainsNavigablePartialTree() async throws {
        let adapter = FakeAdapter(rootBytes: 2)
        let store = adapter.store
        let retained = try await adapter.insert(
            .init(displayName: "retained", kind: .regularFile, reportedBytes: 3),
            under: store.rootID
        )

        let cancellingRevision = await store.requestCancellation()
        do {
            _ = try await adapter.insert(
                .init(displayName: "rejected", kind: .regularFile, reportedBytes: 4),
                under: store.rootID
            )
            XCTFail("insertion should stop once cancellation is requested")
        } catch {
            XCTAssertEqual(error as? TreeStoreError, .scanIsCancelling)
        }
        let terminalRevision = await store.finishCancellation()
        let snapshot = await store.snapshot()

        XCTAssertEqual(terminalRevision.rawValue, cancellingRevision.rawValue + 1)
        XCTAssertEqual(snapshot.state, .cancelled(.requested))
        XCTAssertEqual(snapshot.records.count, 2)
        XCTAssertEqual(snapshot.records[Int(retained.rawValue)].aggregateBytes, 3)
        XCTAssertTrue(snapshot.records[0].flags.contains(.cancelled))
        XCTAssertEqual(
            snapshot.records[0].completeness,
            .incomplete(knownBytes: 5, reasonSummary: .cancelled)
        )
    }

    func testCancelledTreeImportLeavesAtomicRootOnlyResult() async throws {
        let store = TreeStore(
            scanID: ScanID(rawValue: 7),
            root: DiscoveredEntry(
                displayName: "root",
                kind: .directory,
                reportedBytes: 2
            )
        )
        try await store.beginContainer(store.rootID)
        let importValue = ScannerTreeImport(
            nodes: [
                ScannerTreeImportNode(
                    parent: 0,
                    entry: DiscoveredEntry(
                        displayName: "would-have-been-imported",
                        kind: .regularFile,
                        reportedBytes: 3
                    )
                ),
            ],
            traversedContainerCount: 1,
            issueCount: 0,
            issueCounts: [],
            warnings: []
        )

        let result = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.importCompleteTree(importValue)
        }.value
        guard case .cancelled = result else {
            return XCTFail("cancelled import must not publish a partial arena")
        }
        _ = await store.requestCancellation()
        _ = await store.finishCancellation()
        let snapshot = await store.snapshot()

        XCTAssertEqual(snapshot.state, .cancelled(.requested))
        XCTAssertEqual(snapshot.records.count, 1)
        XCTAssertEqual(snapshot.records[0].aggregateBytes, 2)
        XCTAssertEqual(
            snapshot.records[0].completeness,
            .incomplete(knownBytes: 2, reasonSummary: .cancelled)
        )
    }

    func testNamesAreInternedAndComparisonBytesControlOwnership() async throws {
        let adapter = FakeAdapter(rootBytes: 0)
        let store = adapter.store
        let identity = StorageIdentity.hardLink(
            StorageObjectKey(scope: scope, object: 77)
        )
        let later = try await adapter.insert(
            .init(
                displayName: "same display",
                comparisonName: [0xFF],
                kind: .regularFile,
                reportedBytes: 1,
                storageIdentity: identity
            ),
            under: store.rootID
        )
        let earlier = try await adapter.insert(
            .init(
                displayName: "same display",
                comparisonName: [0x01],
                kind: .regularFile,
                reportedBytes: 1,
                storageIdentity: identity
            ),
            under: store.rootID
        )
        let duplicateName = try await adapter.insert(
            .init(
                displayName: "same display",
                comparisonName: [0x01],
                kind: .regularFile,
                reportedBytes: 2
            ),
            under: store.rootID
        )

        let snapshot = await store.snapshot()
        let laterRecord = snapshot.records[Int(later.rawValue)]
        let earlierRecord = snapshot.records[Int(earlier.rawValue)]
        let duplicateRecord = snapshot.records[Int(duplicateName.rawValue)]

        XCTAssertEqual(laterRecord.storageOwner, earlier)
        XCTAssertNotEqual(laterRecord.name, earlierRecord.name)
        XCTAssertEqual(earlierRecord.name, duplicateRecord.name)
        XCTAssertEqual(snapshot.names.filter { $0 == "same display" }.count, 2)
    }

    func testCoreArenaNodeLayoutStaysWithinBudget() async {
        let adapter = FakeAdapter(rootBytes: 0)
        let metrics = await adapter.store.storageMetrics

        XCTAssertEqual(metrics.nodeCount, 1)
        XCTAssertLessThanOrEqual(metrics.nodeStride, 256)
        XCTAssertGreaterThanOrEqual(metrics.arenaCapacityBytes, metrics.nodeStride)
    }

    func testDeepChainFileTypeRegionsUseBoundedWorkAndExactTotals() async throws {
        let store = TreeStore(
            scanID: ScanID(rawValue: 98),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0)
        )
        // A hard-linked pair at the root, then one 1-byte file per level.
        let link = StorageIdentity.hardLink(StorageObjectKey(scope: scope, object: 5))
        let pair = [
            try await store.insert(DiscoveredEntry(
                displayName: "a.txt", kind: .regularFile, reportedBytes: 5, storageIdentity: link
            ), under: store.rootID),
            try await store.insert(DiscoveredEntry(
                displayName: "b.txt", kind: .regularFile, reportedBytes: 5, storageIdentity: link
            ), under: store.rootID),
        ]
        let depth = 2_000
        var levels: [NodeID] = []
        var parent = store.rootID
        for level in 0..<depth {
            parent = try await store.insert(
                DiscoveredEntry(displayName: "d\(level)", kind: .directory, reportedBytes: 0),
                under: parent
            )
            levels.append(parent)
            _ = try await store.insert(
                DiscoveredEntry(displayName: "f.bin", kind: .regularFile, reportedBytes: 1),
                under: parent
            )
        }
        let empty = try await store.insert(
            DiscoveredEntry(displayName: "empty", kind: .directory, reportedBytes: 0),
            under: parent
        )
        let snapshot = await store.snapshot()
        let alias = try XCTUnwrap(pair.first {
            snapshot.records[Int($0.rawValue)].contributedBytes == 0
        })
        let files = UInt64(depth)
        let summary = [
            FileTypeTotal(type: "bin", bytes: files, count: files),
            FileTypeTotal(type: "txt", bytes: 5, count: 2),
        ]
        // Linear in the tree; a parent walk per file costs depth squared over two.
        let bound = 2 * snapshot.records.count

        func aggregate(
            root: NodeID, _ represented: [NodeID]
        ) throws -> (histogram: FileTypeHistogram, operations: Int) {
            var operations = -1
            let histogram = try FileTypeAggregator.aggregate(
                snapshot: snapshot, root: root, representedNodes: represented,
                regionOperations: { operations = $0 }
            )
            return (histogram, operations)
        }
        func rows(_ result: FileTypeHistogram) -> [NodeID: [FileTypeTotal]] {
            Dictionary(uniqueKeysWithValues: result.regionSummaries.map { ($0.node, $0.rows) })
        }

        let none = try aggregate(root: store.rootID, [])
        XCTAssertEqual(none.operations, 0, "no regions requested, so no region work")
        XCTAssertEqual(none.histogram.summary?.rows, summary)
        XCTAssertEqual(none.histogram.totalAllocatedBytes, files + 5)
        XCTAssertTrue(none.histogram.regionSummaries.isEmpty)
        XCTAssertTrue(none.histogram.regionMappings.isEmpty)

        let rootOnly = try aggregate(root: store.rootID, [store.rootID])
        XCTAssertLessThanOrEqual(rootOnly.operations, bound)
        XCTAssertEqual(rootOnly.histogram.summary?.rows, summary)
        XCTAssertEqual(rows(rootOnly.histogram), [store.rootID: summary])

        // Nested regions, a file that is its own region and contributes no
        // bytes, and a region with no files.
        let middle = levels[depth / 2]
        let represented = [store.rootID, alias, levels[0], middle, levels[depth - 1], empty]
        let nested = try aggregate(root: store.rootID, represented)
        XCTAssertLessThanOrEqual(nested.operations, bound)
        XCTAssertEqual(nested.histogram.summary?.rows, summary)
        XCTAssertEqual(rows(nested.histogram), [
            store.rootID: summary,
            alias: [FileTypeTotal(type: "txt", bytes: 0, count: 1)],
            levels[0]: [FileTypeTotal(type: "bin", bytes: files, count: files)],
            middle: [FileTypeTotal(type: "bin", bytes: files / 2, count: files / 2)],
            levels[depth - 1]: [FileTypeTotal(type: "bin", bytes: 1, count: 1)],
            empty: [],
        ])
        XCTAssertEqual(
            nested.histogram.regionMappings,
            represented.dropLast().map { node in
                FileTypeRegionMapping(node: node, types: node == store.rootID ? ["bin", "txt"]
                    : node == alias ? ["txt"] : ["bin"])
            }
        )

        // Regions above the queried root, or beside it, receive nothing.
        let scoped = try aggregate(root: middle, [store.rootID, alias, middle])
        XCTAssertLessThanOrEqual(scoped.operations, bound)
        XCTAssertEqual(rows(scoped.histogram), [
            store.rootID: [],
            alias: [],
            middle: [FileTypeTotal(type: "bin", bytes: files / 2, count: files / 2)],
        ])
    }

    func testWideTerminalPresentationIsBoundedAndRanksCollapsedAggregate() async throws {
        let store = TreeStore(
            scanID: ScanID(rawValue: 99),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0)
        )
        let width = 100_001
        var oracle: [(id: NodeID, name: String, bytes: UInt64)] = []
        oracle.reserveCapacity(width)
        for offset in 0..<width {
            let name = String(format: "item-%06d", offset)
            let bytes = UInt64(offset % 1_000 + 1)
            let id = try await store.insert(
                DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: bytes),
                under: store.rootID
            )
            oracle.append((id, name, bytes))
        }

        let page = try await store.presentationPage(
            focusedNode: store.rootID,
            visibleDepth: 3,
            listPageSize: 1_000
        )

        XCTAssertLessThanOrEqual(
            page.hierarchy.items.count + page.hierarchy.smallObjectAggregates.count,
            TreeStore.presentationItemLimit
        )
        XCTAssertEqual(page.hierarchy.items.map(\.record.id), [store.rootID])
        let aggregate = try XCTUnwrap(page.hierarchy.smallObjectAggregates.first)
        XCTAssertEqual(aggregate.memberCount, width)
        XCTAssertEqual(aggregate.bytes, oracle.reduce(UInt64(0)) { $0 + $1.bytes })
        XCTAssertEqual(page.totalListCount, width)

        XCTAssertEqual(page.listEntries.count, 1)
        guard case let .smallObjectAggregate(rankedAggregate) = page.listEntries[0] else {
            return XCTFail("Expected the collapsed aggregate to be globally ranked")
        }
        XCTAssertEqual(rankedAggregate.id, aggregate.id)
        XCTAssertEqual(rankedAggregate.bytes, aggregate.bytes)
        XCTAssertTrue(page.listItems.isEmpty)

        let members = try await store.smallObjectMemberPage(
            focusedNode: store.rootID,
            parent: store.rootID,
            aggregateID: aggregate.id,
            pageSize: 1_000,
            pageIndex: 0
        )
        XCTAssertEqual(members.totalCount, width)
        XCTAssertEqual(members.items.count, 1_000)
    }

    func testZeroByteFocusPresentationCountsQueuedSiblingsInTheBound() async throws {
        // A zero-byte focus aggregates nothing, so every child is projected.
        // Each folder fits on its own; together they would exceed the bound.
        let store = TreeStore(
            scanID: ScanID(rawValue: 98),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0)
        )
        let folderWidth = TreeStore.presentationItemLimit * 6 / 10
        var folders: [NodeID] = []
        for folder in 0..<3 {
            let id = try await store.insert(
                DiscoveredEntry(displayName: "folder-\(folder)", kind: .directory, reportedBytes: 0),
                under: store.rootID
            )
            folders.append(id)
            for offset in 0..<folderWidth {
                _ = try await store.insert(
                    DiscoveredEntry(displayName: "empty-\(offset)", kind: .regularFile, reportedBytes: 0),
                    under: id
                )
            }
        }

        let page = try await store.presentationPage(
            focusedNode: store.rootID,
            visibleDepth: 2,
            listPageSize: 1_000
        )

        XCTAssertEqual(page.summary.root.aggregateBytes, 0)
        XCTAssertTrue(page.hierarchy.smallObjectAggregates.isEmpty)
        XCTAssertLessThanOrEqual(
            page.hierarchy.items.count + page.hierarchy.smallObjectAggregates.count,
            TreeStore.presentationItemLimit
        )
        // The root and all three folders stay visible; one folder expands and
        // the other two report hidden descendants.
        XCTAssertEqual(page.hierarchy.items.count, 1 + folders.count + folderWidth)
        let folderItems = page.hierarchy.items.filter { folders.contains($0.record.id) }
        XCTAssertEqual(folderItems.count, folders.count)
        XCTAssertEqual(folderItems.filter(\.hasHiddenDescendants).count, folders.count - 1)
    }

    func testPresentationListRanksAggregateGloballyInBothDirections() async throws {
        let store = TreeStore(
            scanID: ScanID(rawValue: 101),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0)
        )
        let largest = try await store.insert(
            DiscoveredEntry(displayName: "largest", kind: .regularFile, reportedBytes: 500),
            under: store.rootID
        )
        _ = try await store.insert(
            DiscoveredEntry(displayName: "middle", kind: .regularFile, reportedBytes: 300),
            under: store.rootID
        )
        _ = try await store.insert(
            DiscoveredEntry(displayName: "tiny-a", kind: .regularFile, reportedBytes: 1),
            under: store.rootID
        )
        _ = try await store.insert(
            DiscoveredEntry(displayName: "tiny-b", kind: .regularFile, reportedBytes: 1),
            under: store.rootID
        )

        let descending = try await store.presentationPage(
            focusedNode: store.rootID,
            visibleDepth: 3,
            listPageSize: 2
        )
        guard case let .item(firstDescending) = descending.listEntries[0],
              case let .item(secondDescending) = descending.listEntries[1] else {
            return XCTFail("Expected the two largest real nodes")
        }
        XCTAssertEqual(firstDescending.record.id, largest)
        XCTAssertEqual(firstDescending.record.aggregateBytes, 500)
        XCTAssertEqual(secondDescending.record.aggregateBytes, 300)

        let ascending = try await store.presentationPage(
            focusedNode: store.rootID,
            visibleDepth: 3,
            listPageSize: 2,
            listAscending: true
        )
        guard case let .smallObjectAggregate(firstAscending) = ascending.listEntries[0],
              case let .item(secondAscending) = ascending.listEntries[1] else {
            return XCTFail("Expected the aggregate and next-smallest real node")
        }
        XCTAssertEqual(firstAscending.bytes, 2)
        XCTAssertEqual(secondAscending.record.aggregateBytes, 300)
    }

    /// A page handed back comes back unprojected while its store and
    /// arguments are unchanged; any other argument, a change of the store or
    /// another store's page projects anew.
    func testPresentationPageIsReusedUntilItsStoreOrArgumentsChange() async throws {
        func makeStore(_ scan: UInt64) async throws -> (TreeStore, NodeID) {
            let store = TreeStore(scanID: ScanID(rawValue: scan),
                root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
            let folder = try await store.insert(
                DiscoveredEntry(displayName: "folder", kind: .directory, reportedBytes: 0), under: store.rootID)
            _ = try await store.insert(
                DiscoveredEntry(displayName: "a", kind: .regularFile, reportedBytes: 10), under: folder)
            return (store, folder)
        }
        let (store, folder) = try await makeStore(95)
        func page(_ previous: ScanPresentationPage?, focus: NodeID? = nil, depth: Int = 3,
                  ascending: Bool = false, in pageStore: TreeStore? = nil) async throws -> ScanPresentationPage {
            let source = pageStore ?? store
            return try await source.presentationPage(focusedNode: focus ?? source.rootID, visibleDepth: depth,
                listPageSize: 100, listAscending: ascending, reusing: previous)
        }
        func names(_ page: ScanPresentationPage) -> [String] { page.listItems.map(\.displayName) }

        let first = try await page(nil)
        var projected = await store.presentationProjectionCount
        XCTAssertEqual(projected, 1)
        let reused = try await page(first)
        var now = await store.presentationProjectionCount
        XCTAssertEqual(now, projected, "an unchanged store and the same arguments reuse the page")
        XCTAssertTrue(reused.isSame(as: first))
        XCTAssertEqual(names(reused), names(first))
        XCTAssertEqual(reused.projectionDuration, first.projectionDuration)

        let variants: [(String, () async throws -> ScanPresentationPage)] = [
            ("focus", { try await page(first, focus: folder) }),
            ("depth", { try await page(first, depth: 2) }),
            ("order", { try await page(first, ascending: true) })]
        for (label, next) in variants {
            let other = try await next()
            now = await store.presentationProjectionCount
            XCTAssertEqual(now, projected + 1, "another \(label) projects anew")
            XCTAssertFalse(other.isSame(as: first), label)
            projected = now
        }

        // A change of the store advances its revision: the page is projected
        // with the change, and an earlier page is not handed back.
        _ = try await store.insert(
            DiscoveredEntry(displayName: "b", kind: .regularFile, reportedBytes: 20), under: folder)
        let changed = try await page(first)
        now = await store.presentationProjectionCount
        XCTAssertEqual(now, projected + 1)
        XCTAssertGreaterThan(changed.summary.revision, first.summary.revision)
        XCTAssertEqual(names(changed), ["folder", "b", "a"])
        XCTAssertFalse(changed.isSame(as: first))
        projected = now
        // So does a change of the scan's state alone.
        await store.finishSuccess(unaccountedSpace: nil)
        let completed = try await page(changed)
        now = await store.presentationProjectionCount
        XCTAssertEqual(now, projected + 1)
        XCTAssertEqual(completed.summary.state, .completed)
        XCTAssertEqual(changed.summary.state, .active)

        // Another scan's store at the same revision projects its own page.
        let (otherStore, _) = try await makeStore(94)
        let otherFirst = try await page(nil, in: otherStore)
        let otherReused = try await page(first, in: otherStore)
        XCTAssertEqual(otherFirst.summary.revision, first.summary.revision)
        let otherProjected = await otherStore.presentationProjectionCount
        XCTAssertEqual(otherProjected, 2, "a page of another scan is never handed back")
        XCTAssertEqual(otherReused.summary.scan, ScanID(rawValue: 94))
    }

    /// Comparisons a binary search takes over the k + 1 places a candidate
    /// can go among a page's k rows: ⌈log2 (k + 1)⌉.
    private func rankingSearchSteps(_ rows: Int) -> Int { Int.bitWidth - rows.leadingZeroBitCount }

    /// At the root of a wide tree (3,000 equal files in
    /// `payload` beside two large files) the list ranks 3,003 candidates for
    /// 1,000 rows, each file's size tie broken by name. The rows are kept in
    /// order as they are ranked, not sorted anew, and each
    /// parent's path is made once for the rows under it.
    func testRootListKeepsItsRowsInOrderAndMakesEachParentPathOnce() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 851),
            root: DiscoveredEntry(displayName: "gather", kind: .directory, reportedBytes: 0))
        let payload = try await store.insert(
            DiscoveredEntry(displayName: "payload", kind: .directory, reportedBytes: 0), under: store.rootID)
        for (name, bytes) in [("tail.txt", UInt64(6 << 20)), ("crafted", UInt64(8 << 20))] {
            _ = try await store.insert(
                DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: bytes), under: store.rootID)
        }
        for index in 0..<3_000 {
            _ = try await store.insert(DiscoveredEntry(displayName: "member-\(index)", kind: .regularFile,
                reportedBytes: 4_096), under: payload)
        }
        let members = (0..<3_000).map { "member-\($0)" }.sorted()
        // The Linux clients' depths and fraction (`PresentationPolicy`).
        func page(ascending: Bool) async throws -> (ScanPresentationPage, comparisons: Int, parentPaths: Int) {
            let (comparisons, parentPaths) = (await store.presentationComparisonCount, await store.parentPathCount)
            let page = try await store.presentationPage(focusedNode: store.rootID, visibleDepth: 12,
                listVisibleDepth: 3, hierarchySmallObjectFractionThreshold: 0.0001, listPageSize: 1_000,
                listAscending: ascending)
            return (page, await store.presentationComparisonCount - comparisons,
                    await store.parentPathCount - parentPaths)
        }

        let (largest, comparisons, parentPaths) = try await page(ascending: false)
        XCTAssertEqual(largest.totalListCount, 3_003)
        XCTAssertEqual(largest.listItems.map(\.displayName), ["payload", "crafted", "tail.txt"] + members.prefix(997))
        XCTAssertEqual(largest.listItems.map(\.relativeParentPath),
            Array(repeating: "", count: 3) + Array(repeating: "payload", count: 997))
        XCTAssertEqual(largest.listItems.map(\.presentationDepth),
            Array(repeating: 1, count: 3) + Array(repeating: 2, count: 997))
        // Each candidate takes at most a test against the last row, two
        // against its neighbours' gap and a binary search of up to k + 1
        // places. Sorting the rows anew after ranking them took
        // 50,099 here, taking them from a heap 37,835.
        XCTAssertLessThanOrEqual(comparisons, 3_003 * (3 + rankingSearchSteps(1_000)),
                                 "comparisons ranking and ordering the list")
        XCTAssertEqual(parentPaths, 2, "one parent path for the root's rows and one for payload's")

        let (smallest, _, ascendingPaths) = try await page(ascending: true)
        XCTAssertEqual(smallest.listItems.map(\.displayName), Array(members.prefix(1_000)))
        XCTAssertEqual(ascendingPaths, 1, "one parent path for payload's rows")

        // Rows further down share their parent's whole path.
        let sub = try await store.insert(
            DiscoveredEntry(displayName: "sub", kind: .directory, reportedBytes: 0), under: payload)
        for name in ["deep-a", "deep-b"] {
            _ = try await store.insert(
                DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: 1 << 20), under: sub)
        }
        let (nested, _, nestedPaths) = try await page(ascending: false)
        let deep = nested.listItems.filter { $0.displayName.hasPrefix("deep-") }
        XCTAssertEqual(deep.map(\.displayName), ["deep-a", "deep-b"])
        XCTAssertEqual(deep.map(\.relativeParentPath), ["payload/sub", "payload/sub"])
        XCTAssertEqual(deep.map(\.presentationDepth), [3, 3])
        XCTAssertEqual(nestedPaths, 3, "one parent path each for the root's, payload's and sub's rows")
    }

    /// List candidates of equal size wider than a page arrive in
    /// reverse order, their ties broken by name (files added in name order)
    /// or by identity (one file of the same name in each of 3,000 folders,
    /// which the list folds into Smaller Objects); after their folder or
    /// Smaller Objects, each takes at most three comparisons, not a heap's
    /// displacement of its root. A folder of 999 equal files with the
    /// folder fills one page of 1,000 in reverse order: at most two each.
    /// The rows the ranking moves are node IDs, Smaller Objects
    /// included, not candidates that can carry a whole Smaller Objects item.
    func testListOfEqualSizesKeepsItsRowsInOrderWithoutSiftingThem() async throws {
        func store(_ scan: UInt64) -> TreeStore {
            TreeStore(scanID: ScanID(rawValue: scan),
                      root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        }
        func add(_ store: TreeStore, _ name: String, _ bytes: UInt64, kind: NodeKind = .regularFile,
                 under parent: NodeID) async throws -> NodeID {
            try await store.insert(DiscoveredEntry(displayName: name, kind: kind, reportedBytes: bytes), under: parent)
        }
        func page(_ store: TreeStore, ascending: Bool) async throws -> (ScanPresentationPage, comparisons: Int) {
            let comparisons = await store.presentationComparisonCount
            let (moves, bytes) = (await store.presentationRowMoveCount, await store.presentationRowBytesMoved)
            let page = try await store.presentationPage(focusedNode: store.rootID, visibleDepth: 12,
                listVisibleDepth: 3, hierarchySmallObjectFractionThreshold: 0.0001, listPageSize: 1_000,
                listAscending: ascending)
            let moved = await store.presentationRowMoveCount - moves
            let movedBytes = await store.presentationRowBytesMoved - bytes
            XCTAssertGreaterThan(moved, 0)
            XCTAssertLessThanOrEqual(movedBytes, moved * MemoryLayout<NodeID>.stride,
                                     "bytes the list's rows moved, ascending \(ascending)")
            return (page, await store.presentationComparisonCount - comparisons)
        }

        let byName = store(721)
        let payload = try await add(byName, "payload", 0, kind: .directory, under: byName.rootID)
        var named: [NodeID] = []
        for index in 0..<3_000 {
            named.append(try await add(byName, String(format: "f-%04d", index), 4_096, under: payload))
        }
        let byIdentity = store(722)
        var same: [NodeID] = []
        for index in 0..<3_000 {
            let folder = try await add(byIdentity, "z-\(index)", 0, kind: .directory, under: byIdentity.rootID)
            same.append(try await add(byIdentity, "same", 4_096, under: folder))
        }
        for ascending in [false, true] {
            let (names, nameComparisons) = try await page(byName, ascending: ascending)
            XCTAssertEqual(names.listItems.map(\.record.id),
                           ascending ? Array(named.prefix(1_000)) : [payload] + named.prefix(999))
            XCTAssertLessThanOrEqual(nameComparisons, 3_001 * 3, "ties broken by name, ascending \(ascending)")

            let (identities, identityComparisons) = try await page(byIdentity, ascending: ascending)
            XCTAssertEqual(identities.totalListCount, 6_000)
            XCTAssertEqual(identities.listItems.map(\.record.id), Array(same.prefix(ascending ? 1_000 : 999)))
            var leadsWithSmallerObjects = false
            if case .smallObjectAggregate = identities.listEntries.first { leadsWithSmallerObjects = true }
            XCTAssertEqual(leadsWithSmallerObjects, !ascending, "the folders' Smaller Objects lead the largest first")
            XCTAssertLessThanOrEqual(identityComparisons, 3_001 * 3, "ties broken by identity, ascending \(ascending)")
        }

        let filled = store(723)
        let folder = try await add(filled, "payload", 0, kind: .directory, under: filled.rootID)
        var files: [NodeID] = []
        for index in 0..<999 {
            files.append(try await add(filled, String(format: "f-%03d", index), 512, under: folder))
        }
        for ascending in [false, true] {
            let (one, comparisons) = try await page(filled, ascending: ascending)
            XCTAssertEqual(one.listItems.map(\.record.id), ascending ? files + [folder] : [folder] + files)
            XCTAssertLessThanOrEqual(comparisons, 1_000 * 2, "one page in reverse order, ascending \(ascending)")
        }
    }

    /// Names compared in place order as their `String`s do: equal
    /// names, a prefix before its extension, the first differing byte, and
    /// non-ASCII names, canonically equivalent ones included.
    func testNameDisplayOrderMatchesStringOrder() {
        let samples = ["", "a", "ab", "abc", "abd", "b", "B", "member-1", "member-10", "member-2",
                       "e\u{301}", "\u{E9}", "f", "\u{E4}b", "z"]
        var arena = NameArena()
        let ids = samples.map { name in
            Array(name.utf8).withUnsafeBufferPointer { arena.append(display: $0, comparison: $0) }
        }
        for (left, leftName) in zip(ids, samples) {
            for (right, rightName) in zip(ids, samples) {
                let expected = leftName == rightName ? 0 : leftName < rightName ? -1 : 1
                XCTAssertEqual(arena.displayOrder(Int(left.rawValue), Int(right.rawValue)), expected,
                               "\(leftName) / \(rightName)")
            }
        }
    }

    /// A tree page ranks its siblings for the page and one
    /// lookahead, and its rows are not sorted anew. `payload` holds
/// 3,000 equal files, so the size order falls to identity and the name
    /// orders to the names. The rows are kept in order as they are
    /// ranked, so siblings of equal size, which the chain hands over newest
    /// first while their ties break oldest first, take at most two
    /// comparisons each, and one page of 1,000 equal files one each.
    func testTreeSiblingPageKeepsItsRowsInOrderAsTheyArrive() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 865),
            root: DiscoveredEntry(displayName: "gather", kind: .directory, reportedBytes: 0))
        let payload = try await store.insert(
            DiscoveredEntry(displayName: "payload", kind: .directory, reportedBytes: 0), under: store.rootID)
        var files: [(id: NodeID, name: String)] = []
        for index in 0..<3_000 {
            let id = try await store.insert(DiscoveredEntry(displayName: "member-\(index)", kind: .regularFile,
                reportedBytes: 4_096), under: payload)
            files.append((id, "member-\(index)"))
        }
        // In any order, each candidate takes at most a test against the last
        // row, two against its neighbours' gap and a binary search of the
        // k + 1 places among k = 1,001 rows (the page and one lookahead).
        // Siblings of equal size take at most two: a heap of the page
        // instead displaced its root for each (53,901 on the first page).
        for (sort, expected, perCandidate) in [
            (TreeSortDescriptor(.size, ascending: false), files.map(\.id), 2),
            (TreeSortDescriptor(.name, ascending: true), files.sorted { $0.name < $1.name }.map(\.id),
             3 + rankingSearchSteps(1_001)),
            (TreeSortDescriptor(.name, ascending: false), files.sorted { $0.name > $1.name }.map(\.id),
             3 + rankingSearchSteps(1_001)),
        ] {
            var cursor: TreePageCursor?
            var ids: [NodeID] = []
            var comparisons: [Int] = []
            repeat {
                let counted = await store.treeComparisonCount
                let page = try await store.treeChildren(TreeChildrenQuery(scan: store.scanID, root: store.rootID,
                    parent: payload, sort: sort, pageSize: 1_000, cursor: cursor))
                comparisons.append(await store.treeComparisonCount - counted)
                ids += page.items.map(\.record.id)
                cursor = page.nextCursor
            } while cursor != nil
            XCTAssertEqual(ids, expected, "\(sort)")
            XCTAssertEqual(comparisons.count, 3, "\(sort)")
            for (index, count) in comparisons.enumerated() {
                // A later page ranks only the siblings held after its cursor;
                // it compared each of the 3,000 with its cursor
                // first.
                let bound = perCandidate * (3_000 - 1_000 * index)
                XCTAssertLessThanOrEqual(count, bound, "\(sort), page \(index)")
            }
        }

        // One page of 1,000 equal files arrives in reverse order: one
        // comparison for each after the first (15,965 from a heap).
        let single = try await store.insert(
            DiscoveredEntry(displayName: "single", kind: .directory, reportedBytes: 0), under: store.rootID)
        var equal: [NodeID] = []
        for index in 0..<1_000 {
            equal.append(try await store.insert(DiscoveredEntry(displayName: "equal-\(index)", kind: .regularFile,
                reportedBytes: 512), under: single))
        }
        let counted = await store.treeComparisonCount
        let page = try await store.treeChildren(TreeChildrenQuery(scan: store.scanID, root: store.rootID,
            parent: single, sort: TreeSortDescriptor(.size, ascending: false), pageSize: 1_000))
        let comparisons = await store.treeComparisonCount - counted
        XCTAssertEqual(page.items.map(\.record.id), equal)
        XCTAssertNil(page.nextCursor)
        XCTAssertLessThanOrEqual(comparisons, 999, "one page of equal files")
    }

    /// The page after the last tree page, at its revision, ranks
    /// only the siblings held after its cursor. A page asked again, another
    /// parent's page between them or a new revision walks the chain again,
    /// comparing each sibling with the cursor, and hands back the same rows.
    func testTreePageAfterTheLastRanksOnlyTheSiblingsHeldAfterIt() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 873),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        let payload = try await store.insert(
            DiscoveredEntry(displayName: "payload", kind: .directory, reportedBytes: 0), under: store.rootID)
        var files: [NodeID] = []
        for index in 0..<3_000 {
            files.append(try await store.insert(DiscoveredEntry(displayName: "member-\(index)", kind: .regularFile,
                reportedBytes: 4_096), under: payload))
        }
        let other = try await store.insert(
            DiscoveredEntry(displayName: "other", kind: .directory, reportedBytes: 0), under: store.rootID)
        _ = try await store.insert(
            DiscoveredEntry(displayName: "only", kind: .regularFile, reportedBytes: 1), under: other)
        func page(_ parent: NodeID, after cursor: TreePageCursor?) async throws
            -> (page: TreeChildrenPage, comparisons: Int) {
            let counted = await store.treeComparisonCount
            let page = try await store.treeChildren(TreeChildrenQuery(scan: store.scanID, root: store.rootID,
                parent: parent, sort: TreeSortDescriptor(.size, ascending: false), pageSize: 1_000, cursor: cursor))
            return (page, await store.treeComparisonCount - counted)
        }

        let first = try await page(payload, after: nil)
        let second = try await page(payload, after: first.page.nextCursor)
        XCTAssertEqual(second.page.items.map(\.record.id), Array(files[1_000..<2_000]))
        XCTAssertEqual(second.page.totalCount, 3_000)
        // Equal sizes: at most two comparisons for each of the 2,000 held
        // siblings, and none with the cursor.
        XCTAssertLessThanOrEqual(second.comparisons, 2 * 2_000, "the page after the last")

        let again = try await page(payload, after: first.page.nextCursor)
        XCTAssertEqual(again.page.items.map(\.record.id), second.page.items.map(\.record.id))
        XCTAssertEqual(again.page.nextCursor, second.page.nextCursor)
        XCTAssertGreaterThan(again.comparisons, 3_000, "a page asked again walks the chain")

        _ = try await page(other, after: nil)
        let third = try await page(payload, after: again.page.nextCursor)
        XCTAssertEqual(third.page.items.map(\.record.id), Array(files[2_000...]))
        XCTAssertNil(third.page.nextCursor)
        XCTAssertGreaterThan(third.comparisons, 3_000, "another parent's page between them")

        // While the scan runs, a cursor stays valid at later revisions, so
        // the page after a new sibling is added walks the chain and finds it.
        let restart = try await page(payload, after: nil)
        let added = try await store.insert(DiscoveredEntry(displayName: "member-3000", kind: .regularFile,
            reportedBytes: 4_096), under: payload)
        var later = try await page(payload, after: restart.page.nextCursor)
        XCTAssertEqual(later.page.totalCount, 3_001)
        XCTAssertGreaterThan(later.comparisons, 3_000, "a new revision")
        var ids = later.page.items.map(\.record.id)
        while let cursor = later.page.nextCursor {
            later = try await page(payload, after: cursor)
            ids += later.page.items.map(\.record.id)
        }
        XCTAssertEqual(ids, Array(files[1_000...]) + [added])
    }

    /// An aggregate's Smaller Objects members are sorted once for
    /// its revision, and its other pages, of any size, are taken from them;
    /// the next revision sorts them again. 5,000 members of seven sizes, their
    /// ties broken by identity, beside one large file; pages of 200, as the
    /// clients ask for.
    func testSmallObjectMemberPagesSortTheMembersOncePerRevision() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 866),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        _ = try await store.insert(
            DiscoveredEntry(displayName: "large", kind: .regularFile, reportedBytes: 1 << 40), under: store.rootID)
        var members: [(id: NodeID, bytes: UInt64)] = []
        for index in 0..<5_000 {
            let bytes = UInt64((index * 31) % 7 + 1) * 1_024
            let id = try await store.insert(DiscoveredEntry(displayName: "small-\(index)", kind: .regularFile,
                reportedBytes: bytes), under: store.rootID)
            members.append((id, bytes))
        }
        let expected = members.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.id < $1.id }.map(\.id)
        let presentation = try await store.presentationPage(
            focusedNode: store.rootID, visibleDepth: 3, listPageSize: 1_000)
        let aggregate = try XCTUnwrap(presentation.hierarchy.smallObjectAggregates.first)
        XCTAssertEqual(aggregate.id, expected[0], "an aggregate is named by its first member")
        func page(_ index: Int, size: Int = 200) async throws -> (SmallObjectMemberPage, comparisons: Int) {
            let counted = await store.memberComparisonCount
            let page = try await store.smallObjectMemberPage(focusedNode: store.rootID, parent: store.rootID,
                aggregateID: aggregate.id, pageSize: size, pageIndex: index)
            return (page, await store.memberComparisonCount - counted)
        }

        var walked: [NodeID] = []
        var comparisons: [Int] = []
        for index in 0...25 {
            let (memberPage, count) = try await page(index)
            XCTAssertEqual(memberPage.totalCount, 5_000)
            XCTAssertEqual(memberPage.pageIndex, index)
            walked += memberPage.items.map(\.record.id)
            comparisons.append(count)
        }
        XCTAssertEqual(walked, expected, "the pages walked in turn hold every member once, in order")
        XCTAssertGreaterThan(comparisons[0], 0, "the first page sorts the members")
        // Sorting them again for each page took the first page's count each.
        XCTAssertEqual(comparisons.dropFirst().reduce(0, +), 0, "the other pages compare no members")
        let (wide, wideCount) = try await page(4, size: 1_000)
        XCTAssertEqual(wide.items.map(\.record.id), Array(expected[4_000...]))
        XCTAssertEqual(wideCount, 0, "a page of another size takes the same sorted members")

        // The next revision sorts its members again.
        let added = try await store.insert(DiscoveredEntry(displayName: "small-added", kind: .regularFile,
            reportedBytes: 1_024), under: store.rootID)
        let (last, lastCount) = try await page(25)
        XCTAssertEqual(last.totalCount, 5_001)
        XCTAssertEqual(last.items.map(\.record.id), [added])
        XCTAssertGreaterThan(lastCount, 0, "a new revision sorts its members")

        // A stale aggregate is refused as before, whatever page is asked for.
        for index in [0, 3, Int.max] {
            do {
                _ = try await store.smallObjectMemberPage(focusedNode: store.rootID, parent: store.rootID,
                    aggregateID: expected[1], pageSize: 200, pageIndex: index)
                XCTFail("a member other than the first names no aggregate")
            } catch QueryError.querySnapshotExpired {}
        }
        do {
            _ = try await store.smallObjectMemberPage(focusedNode: store.rootID, parent: store.rootID,
                aggregateID: aggregate.id, pageSize: 200, pageIndex: Int.max)
            XCTFail("a page past every offset is refused")
        } catch QueryError.invalidQuery {}
    }

    /// The presentation page's queue and visited node's children,
    /// and the table of its list rows' parent paths, are the store's,
    /// refilled from page to page: a projection no wider than an earlier
    /// one, at the same revision or a later one, allocates none of them.
    /// The wide tree: the hierarchy visits its
    /// 3,004 nodes and the list's rows have two parents.
    func testPresentationPagesRefillTheStoresQueueChildrenAndParentPaths() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 874),
            root: DiscoveredEntry(displayName: "gather", kind: .directory, reportedBytes: 0))
        let payload = try await store.insert(
            DiscoveredEntry(displayName: "payload", kind: .directory, reportedBytes: 0), under: store.rootID)
        for (name, bytes) in [("tail.txt", UInt64(6 << 20)), ("crafted", UInt64(8 << 20))] {
            _ = try await store.insert(
                DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: bytes), under: store.rootID)
        }
        for index in 0..<3_000 {
            _ = try await store.insert(DiscoveredEntry(displayName: "member-\(index)", kind: .regularFile,
                reportedBytes: 4_096), under: payload)
        }
        func allocations() async -> [Int] {
            [await store.presentationQueueAllocationCount, await store.projectedChildrenAllocationCount,
             await store.parentPathTableAllocationCount]
        }
        // The Linux clients' depths and fraction (`PresentationPolicy`).
        func page(ascending: Bool) async throws -> (ScanPresentationPage, allocations: [Int]) {
            let before = await allocations()
            let page = try await store.presentationPage(focusedNode: store.rootID, visibleDepth: 12,
                listVisibleDepth: 3, hierarchySmallObjectFractionThreshold: 0.0001, listPageSize: 1_000,
                listAscending: ascending)
            return (page, zip(await allocations(), before).map { $0 - $1 })
        }
        func outline(_ page: ScanPresentationPage) -> [String] {
            page.hierarchy.items.map { "\($0.record.id) \($0.depth) \($0.hasHiddenDescendants)" }
        }

        let (first, firstAllocations) = try await page(ascending: false)
        XCTAssertEqual(first.hierarchy.items.count, 3_004)
        XCTAssertTrue(firstAllocations.allSatisfy { $0 > 0 },
                      "the first page allocates the queue, the children and the parent paths: \(firstAllocations)")
        // Another order projects the page again at the same revision.
        let (other, otherAllocations) = try await page(ascending: true)
        XCTAssertEqual(otherAllocations, [0, 0, 0], "the queue, the children and the parent paths, refilled")
        XCTAssertEqual(outline(other), outline(first))
        XCTAssertEqual(other.listItems.map(\.relativeParentPath), Array(repeating: "payload", count: 1_000))
        // A later revision, the scan's state alone, needs no more of them.
        await store.finishSuccess(unaccountedSpace: nil)
        let (completed, completedAllocations) = try await page(ascending: false)
        XCTAssertGreaterThan(completed.summary.revision, first.summary.revision)
        XCTAssertEqual(completedAllocations, [0, 0, 0], "at a later revision")
        XCTAssertEqual(outline(completed), outline(first))
        XCTAssertEqual(completed.listItems.map(\.relativeParentPath),
                       first.listItems.map(\.relativeParentPath))
    }

    /// A Smaller Objects member page's rows share their parent's
    /// path through the store's table: the first page allocates it, the
    /// pages after it reuse it. 1,000 equal files in `payload` beside one
    /// large file, its members ranked by identity, in pages of 200.
    func testSmallObjectMemberPagesReuseTheStoresParentPathTable() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 875),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        let payload = try await store.insert(
            DiscoveredEntry(displayName: "payload", kind: .directory, reportedBytes: 0), under: store.rootID)
        _ = try await store.insert(
            DiscoveredEntry(displayName: "large", kind: .regularFile, reportedBytes: 1 << 40), under: store.rootID)
        var members: [NodeID] = []
        for index in 0..<1_000 {
            members.append(try await store.insert(DiscoveredEntry(displayName: "member-\(index)",
                kind: .regularFile, reportedBytes: 512), under: payload))
        }
        var allocations: [Int] = []
        var walked: [NodeID] = []
        for index in 0..<5 {
            let before = await store.parentPathTableAllocationCount
            let page = try await store.smallObjectMemberPage(focusedNode: store.rootID, parent: payload,
                aggregateID: members[0], pageSize: 200, pageIndex: index)
            allocations.append(await store.parentPathTableAllocationCount - before)
            XCTAssertEqual(page.items.map(\.relativeParentPath), Array(repeating: "payload", count: 200))
            XCTAssertEqual(page.items.map(\.presentationDepth), Array(repeating: 2, count: 200))
            walked += page.items.map(\.record.id)
        }
        XCTAssertEqual(walked, members)
        XCTAssertLessThanOrEqual(allocations[0], 1, "one parent's path")
        XCTAssertEqual(Array(allocations.dropFirst()), [0, 0, 0, 0],
                       "the member pages after the first reuse the parent-path table")
    }

    /// The presentation page's breadcrumb ancestors, the focus and
    /// its ancestors up to the root, are the store's, refilled from page to
    /// page: a focus no deeper than an earlier one allocates none, at the
    /// same revision or a later one. Three nested folders below the root, a
    /// file in each.
    func testPresentationPagesRefillTheStoresBreadcrumbAncestors() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 8_751),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        var chain = [store.rootID]
        for name in ["a", "b", "c"] {
            let folder = try await store.insert(
                DiscoveredEntry(displayName: name, kind: .directory, reportedBytes: 0), under: chain[chain.count - 1])
            _ = try await store.insert(
                DiscoveredEntry(displayName: "\(name).txt", kind: .regularFile, reportedBytes: 1_024), under: folder)
            chain.append(folder)
        }
        func page(focus depth: Int) async throws -> (crumbs: [String], allocations: Int) {
            let before = await store.breadcrumbAncestorsAllocationCount
            let page = try await store.presentationPage(focusedNode: chain[depth], visibleDepth: 3,
                                                        listPageSize: 100)
            return (page.hierarchy.breadcrumbs.map { "\($0.displayName) \($0.depth)" },
                    await store.breadcrumbAncestorsAllocationCount - before)
        }

        let deepest = try await page(focus: 3)
        XCTAssertEqual(deepest.crumbs, ["root 0", "a 1", "b 2", "c 3"])
        XCTAssertGreaterThan(deepest.allocations, 0, "the first page allocates the ancestors")
        let root = try await page(focus: 0)
        let middle = try await page(focus: 2)
        await store.finishSuccess(unaccountedSpace: nil)
        let later = try await page(focus: 3)
        XCTAssertEqual(root.crumbs, ["root 0"])
        XCTAssertEqual(middle.crumbs, ["root 0", "a 1", "b 2"])
        XCTAssertEqual(later.crumbs, deepest.crumbs)
        XCTAssertEqual([root.allocations, middle.allocations, later.allocations], [0, 0, 0],
                       "the ancestors, refilled at the same revision and a later one")
    }

    /// The arrays a presentation page hands to the caller whose
    /// counts are known before they are filled, its breadcrumbs, hierarchy
    /// items and list items, are each allocated once, at that count, rather
    /// than grown from empty. The wide tree,
    /// at the root (3,004 items, 1,000 list rows) and at `payload` (its
    /// 3,000 files are one Smaller Objects entry in the list, so the list
    /// holds no item).
    func testPresentationPagesAllocateTheirPublishedArraysOnce() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 8_752),
            root: DiscoveredEntry(displayName: "gather", kind: .directory, reportedBytes: 0))
        let payload = try await store.insert(
            DiscoveredEntry(displayName: "payload", kind: .directory, reportedBytes: 0), under: store.rootID)
        for (name, bytes) in [("tail.txt", UInt64(6 << 20)), ("crafted", UInt64(8 << 20))] {
            _ = try await store.insert(
                DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: bytes), under: store.rootID)
        }
        for index in 0..<3_000 {
            _ = try await store.insert(DiscoveredEntry(displayName: "member-\(index)", kind: .regularFile,
                reportedBytes: 4_096), under: payload)
        }
        func allocations() async -> [Int] {
            [await store.breadcrumbsAllocationCount, await store.hierarchyItemsAllocationCount,
             await store.listItemsAllocationCount]
        }
        // The Linux clients' depths and fraction (`PresentationPolicy`).
        func page(_ focus: NodeID, ascending: Bool = false) async throws
            -> (shape: [Int], allocations: [Int]) {
            let before = await allocations()
            let page = try await store.presentationPage(focusedNode: focus, visibleDepth: 12,
                listVisibleDepth: 3, hierarchySmallObjectFractionThreshold: 0.0001, listPageSize: 1_000,
                listAscending: ascending)
            return ([page.hierarchy.breadcrumbs.count, page.hierarchy.items.count, page.listEntries.count,
                     page.listItems.count], zip(await allocations(), before).map { $0 - $1 })
        }

        let root = try await page(store.rootID)
        let other = try await page(store.rootID, ascending: true)
        let focused = try await page(payload)
        await store.finishSuccess(unaccountedSpace: nil)
        let later = try await page(store.rootID)
        XCTAssertEqual([root.shape, other.shape, focused.shape, later.shape],
                       [[1, 3_004, 1_000, 1_000], [1, 3_004, 1_000, 1_000], [2, 3_001, 1, 0],
                        [1, 3_004, 1_000, 1_000]])
        XCTAssertEqual([root.allocations, other.allocations, focused.allocations, later.allocations],
                       [[1, 1, 1], [1, 1, 1], [1, 1, 0], [1, 1, 1]],
                       "breadcrumbs, hierarchy items and list items, each allocated once, an empty one not at all")
    }

    /// The Smaller Objects members a member page sorts are the
    /// store's, refilled with their capacity kept for another aggregate or
    /// revision: once a wider aggregate's members were held, the members of
    /// a narrower one, or of the wider one at a later revision, allocate
    /// none. 1,000 equal files in `wide` and 600 in `narrow` beside one
    /// large file, ranked by identity, in pages of 200.
    func testSmallObjectMemberPagesRefillTheStoresHeldMembers() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 8_753),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0))
        _ = try await store.insert(
            DiscoveredEntry(displayName: "large", kind: .regularFile, reportedBytes: 1 << 40), under: store.rootID)
        var parents: [NodeID] = []
        var members: [[NodeID]] = []
        for (name, count) in [("wide", 1_000), ("narrow", 600)] {
            let parent = try await store.insert(
                DiscoveredEntry(displayName: name, kind: .directory, reportedBytes: 0), under: store.rootID)
            var ids: [NodeID] = []
            for index in 0..<count {
                ids.append(try await store.insert(DiscoveredEntry(displayName: "member-\(index)",
                    kind: .regularFile, reportedBytes: 512), under: parent))
            }
            parents.append(parent)
            members.append(ids)
        }
        func walk(_ aggregate: Int) async throws -> (ids: [NodeID], allocations: Int) {
            let before = await store.heldMembersAllocationCount
            var ids: [NodeID] = []
            for index in 0..<(members[aggregate].count + 199) / 200 {
                let page = try await store.smallObjectMemberPage(focusedNode: store.rootID,
                    parent: parents[aggregate], aggregateID: members[aggregate][0], pageSize: 200,
                    pageIndex: index)
                ids += page.items.map(\.record.id)
            }
            return (ids, await store.heldMembersAllocationCount - before)
        }

        let wide = try await walk(0)
        XCTAssertEqual(wide.ids, members[0])
        XCTAssertGreaterThan(wide.allocations, 0, "the first aggregate's members are allocated")
        let narrow = try await walk(1)
        await store.finishSuccess(unaccountedSpace: nil)
        let later = try await walk(0)
        XCTAssertEqual(narrow.ids, members[1])
        XCTAssertEqual(later.ids, members[0])
        XCTAssertEqual([narrow.allocations, later.allocations], [0, 0],
                       "another aggregate's members and a later revision's, refilled")
    }

    func testPresentationListRetainsASingleSmallChildWithoutAnAggregate() async throws {
        let store = TreeStore(
            scanID: ScanID(rawValue: 102),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0)
        )
        _ = try await store.insert(
            DiscoveredEntry(displayName: "large", kind: .regularFile, reportedBytes: 500),
            under: store.rootID
        )
        let small = try await store.insert(
            DiscoveredEntry(displayName: "small", kind: .regularFile, reportedBytes: 1),
            under: store.rootID
        )

        let page = try await store.presentationPage(
            focusedNode: store.rootID,
            visibleDepth: 3,
            listPageSize: 2,
            listAscending: true
        )
        guard case let .item(first) = page.listEntries[0] else {
            return XCTFail("Expected the ungrouped small child")
        }
        XCTAssertEqual(first.record.id, small)
    }

    func testPresentationAggregateSaturatesAndReportsCheckedOverflow() async throws {
        let store = TreeStore(
            scanID: ScanID(rawValue: 100),
            root: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0)
        )
        let bytes = UInt64.max / 400
        for offset in 0..<401 {
            _ = try await store.insert(
                DiscoveredEntry(
                    displayName: "small-\(offset)",
                    kind: .regularFile,
                    reportedBytes: bytes
                ),
                under: store.rootID
            )
        }
        let page = try await store.presentationPage(
            focusedNode: store.rootID,
            visibleDepth: 1,
            listPageSize: 10
        )
        let aggregate = try XCTUnwrap(page.hierarchy.smallObjectAggregates.first)
        XCTAssertEqual(aggregate.memberCount, 401)
        XCTAssertEqual(aggregate.bytes, UInt64.max)
        XCTAssertTrue(aggregate.arithmeticOverflow)
    }
}

/// Deterministic stand-in for the later platform adapter. It performs no I/O;
/// tests choose exact discovery order, metadata, failures, and cancellation points.
private struct FakeAdapter: Sendable {
    let store: TreeStore

    init(rootBytes: UInt64?) {
        store = TreeStore(
            scanID: ScanID(rawValue: 1),
            root: DiscoveredEntry(
                displayName: "root",
                kind: .directory,
                reportedBytes: rootBytes
            )
        )
    }

    func insert(_ entry: DiscoveredEntry, under parent: NodeID) async throws -> NodeID {
        try await store.insert(entry, under: parent)
    }

    func begin(_ node: NodeID) async throws {
        try await store.beginContainer(node)
    }

    func complete(
        _ node: NodeID,
        reasons: IncompletenessReasons = []
    ) async throws {
        try await store.complete(node, reasons: reasons)
    }
}
