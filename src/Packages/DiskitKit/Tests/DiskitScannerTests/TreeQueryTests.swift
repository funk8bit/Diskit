@testable import DiskitScanner
import XCTest

/// Reference-shaped retained data for the root → Users → user selection
/// progression. Tiny/deep nodes stay available independently of chart caps.
struct TreemapReferenceFixture {
    let store: TreeStore
    let users: NodeID
    let home: NodeID
    let tiny: NodeID
    let directFile: NodeID

    static func make(scan: ScanID = ScanID(rawValue: 1)) async throws -> Self {
        let store = TreeStore(scanID: scan, root: DiscoveredEntry(
            displayName: "Fixture", kind: .directory, reportedBytes: 4
        ))
        let users = try await store.insert(.init(
            displayName: "Users", kind: .directory, reportedBytes: 2
        ), under: store.rootID)
        let home = try await store.insert(.init(
            displayName: "user", kind: .directory, reportedBytes: 2
        ), under: users)
        let directFile = try await store.insert(.init(
            displayName: "video.mov", kind: .regularFile, reportedBytes: 900
        ), under: home)
        let deep = try await store.insert(.init(
            displayName: "deep", kind: .directory, reportedBytes: 0
        ), under: home)
        let tiny = try await store.insert(.init(
            displayName: "tiny.txt", kind: .regularFile, reportedBytes: 1
        ), under: deep)
        let system = try await store.insert(.init(
            displayName: "System", kind: .directory, reportedBytes: 0
        ), under: store.rootID)
        let library = try await store.insert(.init(
            displayName: "library.bin", kind: .regularFile, reportedBytes: 80
        ), under: system)
        let rootFile = try await store.insert(.init(
            displayName: "root.dat", kind: .regularFile, reportedBytes: 11
        ), under: store.rootID)
        for id in [directFile, tiny, deep, home, users, library, system, rootFile, store.rootID] {
            try await store.complete(id)
        }
        await store.finishSuccess(unaccountedSpace: nil)
        return Self(store: store, users: users, home: home, tiny: tiny, directFile: directFile)
    }
}

final class TreeQueryTests: XCTestCase {
    func testReferencePagesConserveAccountingAndAncestorsUseImmediateParent() async throws {
        let fixture = try await TreemapReferenceFixture.make()
        let store = fixture.store
        let first = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: store.rootID, pageSize: 2
        ))
        XCTAssertEqual(first.items.map(\.displayName), ["Users", "System"])
        XCTAssertEqual(first.totalCount, 3)
        XCTAssertEqual(first.parent.record.aggregateBytes, 1_000)
        XCTAssertEqual(first.parent.fractionOfParent, 1)
        XCTAssertEqual(first.items[0].record.aggregateBytes, 905)
        XCTAssertEqual(first.items[0].fractionOfParent, 0.905)
        let last = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: store.rootID,
            pageSize: 2, cursor: XCTUnwrap(first.nextCursor)
        ))
        XCTAssertEqual(last.items.map(\.displayName), ["root.dat"])
        XCTAssertNil(last.nextCursor)
        XCTAssertEqual((first.items + last.items).reduce(first.parent.record.contributedBytes) {
            $0 + $1.record.aggregateBytes
        }, first.parent.record.aggregateBytes)

        let path = try await store.treeAncestors(root: store.rootID, node: fixture.tiny)
        XCTAssertEqual(path.items.map(\.displayName), ["Fixture", "Users", "user", "deep", "tiny.txt"])
        XCTAssertEqual(path.items[2].parentWeight, 905)
        XCTAssertEqual(path.items[2].fractionOfParent, 903.0 / 905)
        XCTAssertEqual(path.items[3].fractionOfParent, 1.0 / 903)
        XCTAssertFalse(try XCTUnwrap(path.items.last).hasChildren)
        let scoped = try await store.treeAncestors(root: fixture.home, node: fixture.tiny)
        XCTAssertEqual(scoped.items.map(\.displayName), ["user", "deep", "tiny.txt"])
        XCTAssertEqual(scoped.items[0].fractionOfParent, 1)
        let leaf = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: fixture.directFile
        ))
        XCTAssertEqual(leaf.totalCount, 0)
        XCTAssertTrue(leaf.items.isEmpty)
        XCTAssertNil(leaf.nextCursor)
    }

    func testWideSiblingPagingSortsExactlyWithStableIdentityTies() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: .init(
            displayName: "root", kind: .directory, reportedBytes: 0
        ))
        var entries: [(id: NodeID, name: String, bytes: UInt64)] = []
        for index in 0..<2_057 {
            let name = ["duplicate", "<literal & text>", "مرحبا", "長い名前"][index % 4]
            let bytes = UInt64((index * 31) % 101)
            let id = try await store.insert(.init(
                displayName: name, kind: .regularFile, reportedBytes: bytes
            ), under: store.rootID)
            entries.append((id, name, bytes))
        }
        for field in [TreeSortField.size, .percentOfParent, .name] {
            for ascending in [false, true] {
                let sort = TreeSortDescriptor(field, ascending: ascending)
                var cursor: TreePageCursor?
                var ids: [NodeID] = []
                repeat {
                    let page = try await store.treeChildren(TreeChildrenQuery(
                        scan: store.scanID, root: store.rootID, parent: store.rootID,
                        sort: sort, pageSize: 137, cursor: cursor
                    ))
                    XCTAssertLessThanOrEqual(page.items.count, 137)
                    XCTAssertEqual(page.totalCount, entries.count)
                    ids += page.items.map(\.record.id)
                    cursor = page.nextCursor
                } while cursor != nil
                let expected = entries.sorted {
                    if field == .name, $0.name != $1.name {
                        return ascending ? $0.name < $1.name : $0.name > $1.name
                    }
                    if field != .name, $0.bytes != $1.bytes {
                        return ascending ? $0.bytes < $1.bytes : $0.bytes > $1.bytes
                    }
                    return $0.id < $1.id
                }.map(\.id)
                XCTAssertEqual(ids, expected)
            }
        }
        let capped = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: store.rootID, pageSize: Int.max
        ))
        XCTAssertEqual(capped.items.count, 1_000)
        XCTAssertNotNil(capped.nextCursor)
    }

    func testCursorRejectsChangedRevisionScopeSortAndScan() async throws {
        let fixture = try await TreemapReferenceFixture.make()
        let store = fixture.store
        let first = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: store.rootID, pageSize: 1
        ))
        let cursor = try XCTUnwrap(first.nextCursor)
        for query in [
            TreeChildrenQuery(scan: store.scanID, root: fixture.users, parent: fixture.users, cursor: cursor),
            TreeChildrenQuery(scan: store.scanID, root: store.rootID, parent: fixture.home, cursor: cursor),
            TreeChildrenQuery(scan: store.scanID, root: store.rootID, parent: store.rootID,
                              sort: TreeSortDescriptor(.name), cursor: cursor),
            TreeChildrenQuery(scan: store.scanID, root: store.rootID, parent: store.rootID, pageSize: 0),
        ] {
            do {
                _ = try await store.treeChildren(query)
                XCTFail("Invalid query accepted")
            } catch { XCTAssertEqual(error as? QueryError, .invalidQuery) }
        }
        let other = try await TreemapReferenceFixture.make(scan: ScanID(rawValue: 2)).store
        do {
            _ = try await other.treeChildren(TreeChildrenQuery(
                scan: other.scanID, root: other.rootID, parent: other.rootID, cursor: cursor
            ))
            XCTFail("Cross-scan cursor accepted")
        } catch { XCTAssertEqual(error as? QueryError, .invalidQuery) }
        await store.markStale()
        do {
            _ = try await store.treeChildren(TreeChildrenQuery(
                scan: store.scanID, root: store.rootID, parent: store.rootID, cursor: cursor
            ))
            XCTFail("Old revision accepted")
        } catch { XCTAssertEqual(error as? QueryError, .querySnapshotExpired) }
        do {
            _ = try await store.treeAncestors(root: store.rootID, node: fixture.home,
                                              expectedRevision: first.revision)
            XCTFail("Old ancestor revision accepted")
        } catch { XCTAssertEqual(error as? QueryError, .querySnapshotExpired) }
        let refreshed = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: store.rootID
        ))
        XCTAssertEqual(refreshed.items.map(\.displayName), ["Users", "System", "root.dat"])
    }

    // While the scan runs (active or cancelling), a page, a
    // continuation or an ancestor path at an earlier revision of it, such as
    // the displayed result's, reads its newest state; a later revision is
    // refused, and once the scan has ended its revisions are exact again.
    func testRunningScanQueriesReadItsNewestStateAndRejectOutOfScopeNodes() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: .init(
            displayName: "root", kind: .directory, reportedBytes: 0
        ))
        let left = try await store.insert(.init(displayName: "left", kind: .directory,
                                               reportedBytes: 0), under: store.rootID)
        let right = try await store.insert(.init(displayName: "right", kind: .directory,
                                                reportedBytes: 0), under: store.rootID)
        let first = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: store.rootID, pageSize: 1
        ))
        let new = try await store.insert(.init(displayName: "new", kind: .regularFile,
                                               reportedBytes: 100), under: left)
        let newest = await store.revision
        XCTAssertGreaterThan(newest, first.revision)
        func queries(at revision: Revision) async throws -> (TreeChildrenPage, TreeChildrenPage, TreeAncestorPath) {
            let page = try await store.treeChildren(TreeChildrenQuery(
                scan: store.scanID, root: store.rootID, parent: left, expectedRevision: revision))
            let next = try await store.treeChildren(TreeChildrenQuery(
                scan: store.scanID, root: store.rootID, parent: store.rootID,
                cursor: XCTUnwrap(first.nextCursor), expectedRevision: revision))
            let path = try await store.treeAncestors(root: store.rootID, node: new, expectedRevision: revision)
            return (page, next, path)
        }
        for cancelling in [false, true] {
            if cancelling { await store.requestCancellation() }
            let current = await store.revision
            let (page, next, path) = try await queries(at: first.revision)
            XCTAssertEqual(page.revision, current)
            XCTAssertEqual(page.items.map(\.displayName), ["new"])
            XCTAssertEqual(next.revision, current)
            XCTAssertEqual(next.items.map(\.displayName), ["right"])
            XCTAssertEqual(path.revision, current)
            XCTAssertEqual(path.items.map(\.displayName), ["root", "left", "new"])
            do {
                _ = try await store.treeAncestors(root: store.rootID, node: new,
                    expectedRevision: Revision(rawValue: current.rawValue + 1))
                XCTFail("Later revision accepted")
            } catch { XCTAssertEqual(error as? QueryError, .querySnapshotExpired) }
        }
        let ended = await store.finishCancellation()
        do {
            _ = try await queries(at: first.revision)
            XCTFail("Ended scan's earlier revision accepted")
        } catch { XCTAssertEqual(error as? QueryError, .querySnapshotExpired) }
        do {
            _ = try await store.treeAncestors(root: store.rootID, node: new, expectedRevision: first.revision)
            XCTFail("Ended scan's earlier ancestor revision accepted")
        } catch { XCTAssertEqual(error as? QueryError, .querySnapshotExpired) }
        let path = try await store.treeAncestors(root: store.rootID, node: new, expectedRevision: ended)
        XCTAssertEqual(path.revision, ended)
        do {
            _ = try await store.treeAncestors(root: left, node: right)
            XCTFail("Out of scope node accepted")
        } catch { XCTAssertEqual(error as? QueryError, .invalidQuery) }
        do {
            _ = try await store.treeAncestors(root: store.rootID, node: NodeID(rawValue: .max))
            XCTFail("Unknown node accepted")
        } catch { XCTAssertEqual(error as? QueryError, .unknownNode) }
    }

    func testMetricsPreserveUnknownHardLinkZeroAndOverflowAccounting() async throws {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: .init(
            displayName: "root", kind: .directory, reportedBytes: 0
        ))
        let empty = try await store.treeAncestors(root: store.rootID, node: store.rootID)
        XCTAssertNil(empty.items[0].fractionOfParent)
        let identity = StorageIdentity.hardLink(StorageObjectKey(scope: VolumeScopeID(low: 77), object: 1))
        let reference = try await store.insert(.init(displayName: "z", kind: .regularFile,
            reportedBytes: 100, storageIdentity: identity), under: store.rootID)
        let owner = try await store.insert(.init(displayName: "a", kind: .regularFile,
            reportedBytes: 100, storageIdentity: identity), under: store.rootID)
        let unknown = try await store.insert(.init(displayName: "unknown", kind: .regularFile,
            reportedBytes: nil), under: store.rootID)
        for id in [reference, owner, unknown, store.rootID] { try await store.complete(id) }
        let page = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: store.rootID
        ))
        XCTAssertEqual(page.parent.record.aggregateBytes, 100)
        let link = try XCTUnwrap(page.items.first { $0.record.id == reference })
        XCTAssertEqual(link.record.reportedBytes, 100)
        XCTAssertEqual(link.record.contributedBytes, 0)
        XCTAssertEqual(link.fractionOfParent, 0)
        XCTAssertEqual(link.record.storageOwner, owner)
        let missing = try XCTUnwrap(page.items.first { $0.record.id == unknown })
        XCTAssertNil(missing.record.reportedBytes)
        XCTAssertEqual(missing.record.completeness, .incomplete(knownBytes: 0, reasonSummary: .unknownBytes))
        _ = try await store.insert(.init(displayName: "huge", kind: .regularFile,
            reportedBytes: UInt64.max), under: store.rootID)
        let overflow = try await store.treeChildren(TreeChildrenQuery(
            scan: store.scanID, root: store.rootID, parent: store.rootID
        ))
        XCTAssertNil(overflow.parent.fractionOfParent)
        XCTAssertTrue(overflow.items.allSatisfy { $0.parentWeight == nil && $0.fractionOfParent == nil })
    }

    func testServiceQueriesDoNotMaterializeFullSnapshotAndSurviveCacheEviction() async throws {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(record: .init(displayName: "root", kind: .directory, reportedBytes: 0),
                directory: TraversalDirectory { _, _ in
                    TraversalEnumeration(entries: [
                        TraversalEntry(record: .init(displayName: "one", kind: .regularFile, reportedBytes: 2)),
                        TraversalEntry(record: .init(displayName: "two", kind: .regularFile, reportedBytes: 1)),
                    ])
                }, metric: .allocatedBytes, mediaClass: .localUnknown)
        }))
        _ = await collect(handle.events, until: "finished") {
            if case .finished = $0 { return true }
            return false
        }
        await service.snapshotDidBecomeVisible(handle.id)
        let root = NodeID(rawValue: 0)
        let page = try await service.treeChildren(TreeChildrenQuery(
            scan: handle.id, root: root, parent: root, pageSize: 1
        ))
        let path = try await service.treeAncestors(scan: handle.id, root: root, node: page.items[0].record.id)
        XCTAssertEqual(path.items.map(\.displayName), ["root", "one"])
        let eviction = await service.handleMemoryPressure(.critical)
        XCTAssertFalse(eviction.treeSnapshot)
        XCTAssertEqual(eviction.listSnapshots, 0)
        let next = try await service.treeChildren(TreeChildrenQuery(
            scan: handle.id, root: root, parent: root, cursor: XCTUnwrap(page.nextCursor)
        ))
        XCTAssertEqual(next.items.map(\.displayName), ["two"])
        do {
            _ = try await service.treeChildren(TreeChildrenQuery(scan: ScanID(rawValue: UInt64.max), root: root, parent: root))
            XCTFail("Unknown scan accepted")
        } catch { XCTAssertEqual(error as? QueryError, .unknownScan) }
    }

    func testPointQueriesReadTheStoreWithoutCopyingTheArena() async throws {
        let gate = QueryGate()
        let pending = TraversalDirectory { _, _ in
            await gate.wait()
            return TraversalEnumeration(entries: [
                TraversalEntry(record: .init(displayName: "late", kind: .regularFile, reportedBytes: 3)),
            ])
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(record: .init(displayName: "root", kind: .directory, reportedBytes: 0),
                directory: TraversalDirectory { _, _ in
                    TraversalEnumeration(entries: [
                        TraversalEntry(record: .init(displayName: "one", kind: .regularFile, reportedBytes: 2)),
                        TraversalEntry(record: .init(displayName: "pending", kind: .directory, reportedBytes: 0),
                            directory: pending),
                    ])
                }, metric: .allocatedBytes, mediaClass: .localUnknown)
        }))
        let root = NodeID(rawValue: 0)

        // During the scan, each point query used to copy the whole arena.
        var active = try await service.summary(handle.id)
        for _ in 0..<1_000 where active.nodeCount < 3 {
            try await Task.sleep(for: .milliseconds(1))
            active = try await service.summary(handle.id)
        }
        XCTAssertEqual(active.state, .active)
        XCTAssertEqual(active.nodeCount, 3)
        var named: [NodeDetails] = []
        for node in [NodeID(rawValue: 1), NodeID(rawValue: 2)] {
            named.append(try await service.details(scan: handle.id, node: node))
        }
        let one = try XCTUnwrap(named.first { $0.displayName == "one" })
        let folder = try XCTUnwrap(named.first { $0.displayName == "pending" })
        XCTAssertEqual(one.ancestry, [root, one.record.id])
        XCTAssertEqual(one.record.aggregateBytes, 2)
        let activeCoverage = try await service.gatheredCoverage(
            scan: handle.id, nodes: [one.record.id, folder.record.id],
            gathered: ([folder.record.id], []), operated: ([], []))
        XCTAssertEqual(activeCoverage.gathered, [folder.record.id])
        XCTAssertEqual(activeCoverage.operated, [])
        // The tree reads the running scan's newest state from the store, also
        // at an earlier revision such as the displayed result's.
        let newest = try await service.treeChildren(TreeChildrenQuery(scan: handle.id, root: root, parent: root))
        let earlier = Revision(rawValue: newest.revision.rawValue - 1)
        let page = try await service.treeChildren(TreeChildrenQuery(
            scan: handle.id, root: root, parent: root, expectedRevision: earlier))
        XCTAssertGreaterThanOrEqual(page.revision, newest.revision)
        XCTAssertEqual(Set(page.items.map(\.displayName)), ["one", "pending"])
        let path = try await service.treeAncestors(scan: handle.id, root: root, node: folder.record.id,
                                                   expectedRevision: earlier)
        XCTAssertEqual(path.items.map(\.displayName), ["root", "pending"])
        var copies = await service.treeSnapshotMaterializationCount
        XCTAssertEqual(copies, 0)

        await gate.release()
        _ = await collect(handle.events, until: "finished") {
            if case .finished = $0 { return true }
            return false
        }
        let completed = try await service.summary(handle.id)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.nodeCount, 4)
        XCTAssertEqual(completed.root.aggregateBytes, 5)
        let late = try await service.details(scan: handle.id, node: NodeID(rawValue: 3))
        XCTAssertEqual(late.displayName, "late")
        XCTAssertEqual(late.ancestry, [root, folder.record.id, late.record.id])
        let completedCoverage = try await service.gatheredCoverage(
            scan: handle.id, nodes: [one.record.id, late.record.id],
            gathered: ([one.record.id], [folder.record.id]), operated: ([], []))
        XCTAssertEqual(Set(completedCoverage.gathered), [one.record.id, late.record.id])
        XCTAssertEqual(completedCoverage.operated, [])
        do {
            _ = try await service.treeChildren(TreeChildrenQuery(
                scan: handle.id, root: root, parent: root, expectedRevision: earlier))
            XCTFail("An ended scan's earlier revision accepted")
        } catch { XCTAssertEqual(error as? QueryError, .querySnapshotExpired) }
        do {
            _ = try await service.details(scan: handle.id, node: NodeID(rawValue: 99))
            XCTFail("Unknown node accepted")
        } catch { XCTAssertEqual(error as? QueryError, .unknownNode) }
        copies = await service.treeSnapshotMaterializationCount
        XCTAssertEqual(copies, 0)
        let cached = await service.treeSnapshotCache
        XCTAssertNil(cached)

        // Whole-tree queries still materialize, so the probe is live.
        _ = try await service.projection(HierarchyQuery(scan: handle.id, focusedNode: root, visibleDepth: 1))
        copies = await service.treeSnapshotMaterializationCount
        XCTAssertEqual(copies, 1)
    }

    func testEventChannelCoalescesOnlyTrailingChangedNotices() async throws {
        let scan = ScanID(rawValue: 7)
        func changed(_ revision: UInt64) -> ScanEvent {
            .changed(ScanChangeNotice(
                scan: scan,
                revision: Revision(rawValue: revision),
                progress: ScanProgress(discoveredNodes: revision, completedContainers: 0,
                    pendingContainers: 1, knownBytes: 0, issueCount: 0)
            ))
        }
        let progress = ScanProgress(discoveredNodes: 3, completedContainers: 1,
            pendingContainers: 0, knownBytes: 0, issueCount: 0)
        let finished = ScanEvent.finished(ScanFinished(
            scan: scan, revision: Revision(rawValue: 8), progress: progress, warnings: [],
            elapsed: .zero, completeness: .complete,
            stageTimings: ScanStageTimings(
                directoryEnumeration: .zero, adapterMetadata: .zero, storeInsertion: .zero,
                eventDelivery: .zero, terminalReconciliation: .zero, cancellationDrain: nil,
                enumeratedDirectories: 1, insertedNodes: 3, deliveredEventsBeforeTerminal: 2)))
        let invalidated = ScanEvent.snapshotInvalidated(ScanInvalidation(
            scan: scan, revision: Revision(rawValue: 9)))

        let channel = ScanEventChannel()
        var coalesced: [Bool] = []
        for event in [changed(1), changed(2), changed(3), finished, invalidated,
                      changed(4), changed(5), changed(6)] {
            coalesced.append(await channel.send(event))
        }
        await channel.close()
        var delivered: [ScanEvent] = []
        while let event = await channel.next() { delivered.append(event) }

        XCTAssertEqual(coalesced, [false, false, true, false, false, false, false, true])
        // Neither a terminal event nor an invalidation is overtaken or replaced.
        XCTAssertEqual(delivered, [changed(1), changed(3), finished, invalidated, changed(4), changed(6)])
    }
}

private actor QueryGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

extension TreeQueryTests: @unchecked Sendable {}
