import DiskitScanner
import Foundation
import XCTest

final class SizeRelevantStalenessTests: XCTestCase {
    // root 1_010_100 bytes, so the visible threshold is 1_011 bytes.
    //   big.bin 1_000_000 · docs/{a.txt 1_000, b.txt 2_000} · cache/{c1 500}
    //   linked 6_500 (hard link owner) · locked/ (inaccessible)
    //   owned/ (folder with a storage identity) · owned/inner 100
    private func makeStore() async throws -> TreeStore {
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: DiscoveredEntry(
            displayName: "root", kind: .directory, reportedBytes: 0
        ))
        let root = store.rootID
        try await store.insert(file("big.bin", 1_000_000), under: root)
        let docs = try await store.insert(directory("docs"), under: root)
        try await store.insert(file("a.txt", 1_000), under: docs)
        try await store.insert(file("b.txt", 2_000), under: docs)
        let cache = try await store.insert(directory("cache"), under: root)
        try await store.insert(file("c1", 500), under: cache)
        try await store.insert(DiscoveredEntry(
            displayName: "linked",
            kind: .regularFile,
            reportedBytes: 6_500,
            storageIdentity: .hardLink(StorageObjectKey(scope: VolumeScopeID(low: 1), object: 9))
        ), under: root)
        try await store.insert(DiscoveredEntry(
            displayName: "locked", kind: .directory, reportedBytes: 0, flags: .inaccessible
        ), under: root)
        // Adapters give folders an identity so aliases are detected.
        let owned = try await store.insert(DiscoveredEntry(
            displayName: "owned",
            kind: .directory,
            reportedBytes: 0,
            storageIdentity: .hardLink(StorageObjectKey(scope: VolumeScopeID(low: 1), object: 10))
        ), under: root)
        try await store.insert(file("inner", 100), under: owned)
        await store.finishSuccess(unaccountedSpace: nil)
        return store
    }

    private func file(_ name: String, _ bytes: UInt64) -> DiscoveredEntry {
        DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: bytes)
    }

    private func directory(_ name: String) -> DiscoveredEntry {
        DiscoveredEntry(displayName: name, kind: .directory, reportedBytes: 0)
    }

    private func path(_ relative: String) -> SnapshotChangePath {
        let components = relative.split(separator: "/").map { Array($0.utf8) }
        return SnapshotChangePath(components: components, displayPath: "/root/" + relative)
    }

    private func notice(_ relative: String, _ kind: SnapshotChangeKind = .changed) -> SnapshotChangeNotice {
        .located(path(relative), kind)
    }

    private func present(_ bytes: UInt64, _ kind: NodeKind = .regularFile) -> SnapshotRestat {
        .present(kind: kind, bytes: bytes, sharedStorage: false)
    }

    /// Evaluates batches in order with one tracker, re-stating from `world`.
    private final class Harness: @unchecked Sendable {
        let store: TreeStore
        var tracker: SizeRelevanceTracker
        var world: [String: SnapshotRestat] = [:]

        init(store: TreeStore, tracker: SizeRelevanceTracker) {
            self.store = store
            self.tracker = tracker
        }

        func run(_ batch: [SnapshotChangeNotice]) async -> SizeRelevantInvalidation.Outcome {
            var tracker = self.tracker
            let world = self.world
            let outcome = await SizeRelevantInvalidation.evaluate(
                batch, tracker: &tracker, store: store,
                restat: { world[$0.displayPath] ?? .notFound }
            )
            self.tracker = tracker
            return outcome
        }

        func set(_ relative: String, _ restat: SnapshotRestat?) {
            world["/root/" + relative] = restat
        }

        func rootDrift() -> Int64 { tracker.drift(of: store.rootID) }
    }

    private func harness(
        newDirectories: Bool = true,
        movedDirectories: Bool = false,
        denominator: UInt64? = nil,
        trackedPathLimit: Int? = nil
    ) async throws -> Harness {
        let store = try await makeStore()
        let coverage = SnapshotChangeCoverage(newDirectories: newDirectories, movedDirectories: movedDirectories)
        let initial = await SizeRelevantInvalidation.tracker(for: store, coverage: coverage)
        var tracker = try XCTUnwrap(initial)
        if denominator != nil || trackedPathLimit != nil {
            let root = try await store.record(store.rootID)
            var policy = SizeRelevancePolicy(coverage: coverage)
            if let denominator { policy.visibleFractionDenominator = denominator }
            if let trackedPathLimit { policy.trackedPathLimit = trackedPathLimit }
            tracker = SizeRelevanceTracker(rootBytes: root.aggregateBytes, policy: policy)
        }
        let result = Harness(store: store, tracker: tracker)
        for (name, bytes) in [("big.bin", 1_000_000), ("docs/a.txt", 1_000), ("docs/b.txt", 2_000),
                              ("cache/c1", 500), ("linked", 6_500)] {
            result.set(name, present(UInt64(bytes)))
        }
        result.set("", present(0, .directory))
        result.set("docs", present(0, .directory))
        result.set("cache", present(0, .directory))
        return result
    }

    // MARK: Threshold

    func testThresholdIsOneThousandthOfTheRootRoundedUpAndAtLeastOneByte() {
        let coverage = SnapshotChangeCoverage(newDirectories: true)
        XCTAssertEqual(SizeRelevanceTracker(rootBytes: 1_010_000, policy: .init(coverage: coverage)).threshold, 1_010)
        XCTAssertEqual(SizeRelevanceTracker(rootBytes: 1_010_001, policy: .init(coverage: coverage)).threshold, 1_011)
        XCTAssertEqual(SizeRelevanceTracker(rootBytes: 0, policy: .init(coverage: coverage)).threshold, 1)
        XCTAssertEqual(SizeRelevanceTracker(rootBytes: 999, policy: .init(coverage: coverage)).threshold, 1)
    }

    // MARK: Irrelevant churn

    func testUnchangedRewritesSmallGrowthAndShortLivedFilesStayCurrent() async throws {
        let h = try await harness()
        assertUnchanged(await h.run([notice("docs/a.txt"), notice("docs/a.txt")]))
        h.set("docs/a.txt", present(1_500))
        assertUnchanged(await h.run([notice("docs/a.txt")]))
        // Created and deleted before the batch was judged.
        assertUnchanged(await h.run([notice("docs/~tmp1", .created), notice("docs/~tmp1", .removed)]))
        // Created now, deleted in a later batch.
        h.set("cache/~tmp2", present(400))
        assertUnchanged(await h.run([notice("cache/~tmp2", .created)]))
        h.set("cache/~tmp2", nil)
        assertUnchanged(await h.run([notice("cache/~tmp2", .removed)]))
        XCTAssertEqual(h.rootDrift(), 500)
        XCTAssertEqual(h.tracker.trackedPathCount, 1)
    }

    func testAtomicSaveOverAPresentedFileIsMeasuredNotTreatedAsARename() async throws {
        let h = try await harness()
        h.set("docs/a.txt", present(1_200))
        assertUnchanged(await h.run([
            notice("docs/a.txt.tmp", .created),
            notice("docs/a.txt.tmp", .renamedFrom),
            notice("docs/a.txt", .renamedTo),
        ]))
        XCTAssertEqual(h.rootDrift(), 200)
    }

    func testNewDirectoryIsFollowedWhenTheWatchCoversIt() async throws {
        let h = try await harness(newDirectories: true)
        h.set("cache/new", present(0, .directory))
        h.set("cache/new/f", present(400))
        assertUnchanged(await h.run([notice("cache/new", .created), notice("cache/new/f", .created)]))
        XCTAssertEqual(h.rootDrift(), 400)
        // The folder vanishes without a notice for its child; the child goes too.
        h.set("cache/new", nil)
        h.set("cache/new/f", nil)
        assertUnchanged(await h.run([notice("cache/new", .removed)]))
        XCTAssertEqual(h.rootDrift(), 0)
        XCTAssertEqual(h.tracker.trackedPathCount, 0)
    }

    // MARK: Visible change

    func testVisibleGrowthMarksStaleWithTheChangedPath() async throws {
        let h = try await harness()
        h.set("big.bin", present(1_001_011))
        expectEqual(await h.run([notice("big.bin")]), .stale(.sizeChanged(path: "/root/big.bin")))
    }

    func testSmallChangesAccumulateUntilVisible() async throws {
        let h = try await harness()
        for index in 1...3 {
            h.set("cache/n\(index)", present(300))
            assertUnchanged(await h.run([notice("cache/n\(index)", .created)]))
        }
        h.set("cache/n4", present(300))
        expectEqual(await h.run([notice("cache/n4", .created)]), .stale(.sizeChanged(path: "/root/cache/n4")))
    }

    func testDriftIsJudgedPerFolderNotOnlyAtTheRoot() async throws {
        let h = try await harness()
        h.set("docs/a.txt", present(1_700))
        h.set("cache/c1", present(0))
        assertUnchanged(await h.run([notice("docs/a.txt"), notice("cache/c1")]))
        XCTAssertEqual(h.rootDrift(), 200)
        h.set("docs/a.txt", present(2_100))
        // docs drifts by 1_100 while the root drifts by only 600.
        expectEqual(await h.run([notice("docs/a.txt")]), .stale(.sizeChanged(path: "/root/docs/a.txt")))
        XCTAssertEqual(h.rootDrift(), 600)
    }

    func testRemovingAPresentedFolderCountsItsSubtreeOnce() async throws {
        for childFirst in [true, false] {
            let h = try await harness(denominator: 1)
            h.set("docs", nil)
            h.set("docs/a.txt", nil)
            h.set("docs/b.txt", nil)
            let batch = childFirst
                ? [notice("docs/a.txt", .removed), notice("docs", .removed)]
                : [notice("docs", .removed), notice("docs/a.txt", .removed)]
            assertUnchanged(await h.run(batch))
            assertUnchanged(await h.run([notice("docs/b.txt", .removed)]))
            XCTAssertEqual(h.rootDrift(), -3_000, "child first: \(childFirst)")
        }
    }

    func testRemovingAVisibleFolderMarksStale() async throws {
        let h = try await harness()
        h.set("docs", nil)
        expectEqual(await h.run([notice("docs", .removed)]), .stale(.sizeChanged(path: "/root/docs")))
    }

    func testRecreatedFolderStartsFromZero() async throws {
        let h = try await harness()
        h.set("cache", nil)
        assertUnchanged(await h.run([notice("cache", .removed)]))
        h.set("cache", present(0, .directory))
        h.set("cache/c1", present(300))
        assertUnchanged(await h.run([notice("cache", .created), notice("cache/c1", .created)]))
        XCTAssertEqual(h.rootDrift(), -200)
    }

    // MARK: Fallbacks

    func testUnlocatedNoticesMarkStaleWithTheirReason() async throws {
        for reason in [SnapshotChangeUnlocatedReason.overflow, .watchFailed, .unspecified] {
            let h = try await harness()
            expectEqual(
                await h.run([notice("docs/a.txt"), .unlocated(reason)]),
                .stale(.unlocatedChange(reason))
            )
        }
    }

    func testRenamingAPresentedFileIsMeasured() async throws {
        for kind in [SnapshotChangeKind.renamedFrom, .renamedUnpaired] {
            let h = try await harness()
            h.set("docs/a.txt", nil)
            h.set("cache/a.txt", present(1_000))
            let renamedTo: SnapshotChangeKind = kind == .renamedFrom ? .renamedTo : .renamedUnpaired
            assertUnchanged(await h.run([notice("docs/a.txt", kind), notice("cache/a.txt", renamedTo)]))
            XCTAssertEqual(h.rootDrift(), 0)
        }
        // ReplaceFile: the presented file is renamed to a backup, the
        // replacement takes its name, and the backup is deleted.
        let h = try await harness()
        h.set("docs/a.txt", present(1_200))
        assertUnchanged(await h.run([
            notice("docs/a.txt", .renamedFrom), notice("docs/a.txt~backup", .renamedTo),
            notice("docs/a.txt.tmp", .renamedFrom), notice("docs/a.txt", .renamedTo),
            notice("docs/a.txt~backup", .removed),
        ]))
        XCTAssertEqual(h.rootDrift(), 200)
    }

    func testRenamingAPresentedFolderMarksStale() async throws {
        for kind in [SnapshotChangeKind.renamedFrom, .renamedUnpaired] {
            let h = try await harness()
            h.set("docs", nil)
            expectEqual(
                await h.run([notice("docs", kind)]),
                .stale(.uncertainChange(path: "/root/docs", .renamed))
            )
        }
    }

    func testRenamingANewFolderWithTrackedContentsMarksStale() async throws {
        let h = try await harness()
        h.set("cache/new", present(0, .directory))
        h.set("cache/new/f", present(100))
        assertUnchanged(await h.run([notice("cache/new", .created), notice("cache/new/f", .created)]))
        h.set("cache/new", nil)
        expectEqual(
            await h.run([notice("cache/new", .renamedFrom)]),
            .stale(.uncertainChange(path: "/root/cache/new", .renamed))
        )
    }

    func testDirectoryMovedIntoPlaceMarksStale() async throws {
        for kind in [SnapshotChangeKind.renamedTo, .renamedUnpaired] {
            let h = try await harness()
            h.set("cache/moved", present(0, .directory))
            expectEqual(
                await h.run([notice("cache/moved", kind)]),
                .stale(.uncertainChange(path: "/root/cache/moved", .renamed))
            )
        }
    }

    func testRestatFailureMarksStale() async throws {
        let h = try await harness()
        h.set("docs/a.txt", .failed)
        expectEqual(
            await h.run([notice("docs/a.txt")]),
            .stale(.uncertainChange(path: "/root/docs/a.txt", .restatFailed))
        )
    }

    func testKindChangeMarksStale() async throws {
        let h = try await harness()
        h.set("docs/a.txt", present(0, .directory))
        expectEqual(
            await h.run([notice("docs/a.txt")]),
            .stale(.uncertainChange(path: "/root/docs/a.txt", .kindChanged))
        )
        let below = try await harness()
        below.set("docs/a.txt/inner", present(1))
        expectEqual(
            await below.run([notice("docs/a.txt/inner", .created)]),
            .stale(.uncertainChange(path: "/root/docs/a.txt/inner", .kindChanged))
        )
        let link = try await harness()
        link.set("docs/b.txt", present(2_000, .symbolicLink))
        expectEqual(
            await link.run([notice("docs/b.txt")]),
            .stale(.uncertainChange(path: "/root/docs/b.txt", .kindChanged))
        )
    }

    func testSharedStorageMarksStale() async throws {
        let h = try await harness()
        expectEqual(
            await h.run([notice("linked")]),
            .stale(.uncertainChange(path: "/root/linked", .sharedStorage))
        )
        let removedOwner = try await harness()
        removedOwner.set("linked", nil)
        expectEqual(
            await removedOwner.run([notice("linked", .removed)]),
            .stale(.uncertainChange(path: "/root/linked", .sharedStorage))
        )
        // A folder that owns its identity alone is measured like any folder.
        let folder = try await harness()
        folder.set("owned", present(0, .directory))
        folder.set("owned/inner", present(300))
        assertUnchanged(await folder.run([notice("owned"), notice("owned/inner")]))
        XCTAssertEqual(folder.rootDrift(), 200)
        let created = try await harness()
        created.set("docs/hard", .present(kind: .regularFile, bytes: 2_000, sharedStorage: true))
        expectEqual(
            await created.run([notice("docs/hard", .created)]),
            .stale(.uncertainChange(path: "/root/docs/hard", .sharedStorage))
        )
    }

    func testSharedStorageIsBoundedByItsAllocation() async throws {
        // The threshold is 1_011 bytes. A new link adds no drift, only its
        // allocation as a bound, and re-stating the same path does not add it
        // twice.
        let h = try await harness()
        h.set("docs/link-1", .present(kind: .regularFile, bytes: 400, sharedStorage: true))
        assertUnchanged(await h.run([notice("docs/link-1", .created)]))
        assertUnchanged(await h.run([notice("docs/link-1")]))
        XCTAssertEqual(h.rootDrift(), 0)
        XCTAssertEqual(h.tracker.uncertainty(of: h.store.rootID), 400)
        // A removed link keeps its bound: its bytes may move to another link.
        h.set("docs/link-1", nil)
        assertUnchanged(await h.run([notice("docs/link-1", .removed)]))
        XCTAssertEqual(h.tracker.uncertainty(of: h.store.rootID), 400)
        // Measured drift and the bound add up: 500 + 400 stays below it.
        h.set("docs/a.txt", present(1_500))
        assertUnchanged(await h.run([notice("docs/a.txt")]))
        // 500 + 600 could be visible.
        h.set("docs/link-2", .present(kind: .regularFile, bytes: 200, sharedStorage: true))
        expectEqual(
            await h.run([notice("docs/link-2", .created)]),
            .stale(.uncertainChange(path: "/root/docs/link-1", .sharedStorage))
        )
    }

    func testAMeasuredFileThatBecomesLinkedIsBounded() async throws {
        // b.txt grows by 300 (measured), then gains a link: its drift is
        // replaced by a bound of its largest allocation.
        let h = try await harness()
        h.set("docs/b.txt", present(2_300))
        assertUnchanged(await h.run([notice("docs/b.txt")]))
        XCTAssertEqual(h.rootDrift(), 300)
        h.set("docs/b.txt", .present(kind: .regularFile, bytes: 2_300, sharedStorage: true))
        expectEqual(
            await h.run([notice("docs/b.txt")]),
            .stale(.uncertainChange(path: "/root/docs/b.txt", .sharedStorage))
        )
        XCTAssertEqual(h.rootDrift(), 0)
        XCTAssertEqual(h.tracker.uncertainty(of: h.store.rootID), 2_300)
    }

    func testChangeBeneathAnIncompleteEntryMarksStale() async throws {
        let h = try await harness()
        h.set("locked/secret", present(1))
        expectEqual(
            await h.run([notice("locked/secret", .created)]),
            .stale(.uncertainChange(path: "/root/locked/secret", .incompleteEntry))
        )
    }

    func testNewDirectoryOutsideTheWatchMarksStale() async throws {
        let h = try await harness(newDirectories: false)
        h.set("cache/new", present(0, .directory))
        expectEqual(
            await h.run([notice("cache/new", .created)]),
            .stale(.uncertainChange(path: "/root/cache/new", .unwatchedDirectory))
        )
        // An existing folder's own metadata change is still measured.
        let existing = try await harness(newDirectories: false)
        assertUnchanged(await existing.run([notice("cache")]))
    }

    // MARK: Moved folders, for a source that reports their contents

    func testARenamedFolderIsMeasuredWhenItsContentsAreReported() async throws {
        let h = try await harness(movedDirectories: true)
        // cache (500 bytes, below the threshold) renamed in place: measured.
        h.set("cache", nil)
        h.set("cache-old", present(0, .directory))
        h.set("cache-old/c1", present(500))
        assertUnchanged(await h.run([
            notice("cache", .renamedFrom), notice("cache-old", .renamedTo),
            notice("cache-old/c1", .created),
        ]))
        XCTAssertEqual(h.rootDrift(), 0)
        // docs (3,000 bytes) leaves its own node visibly, wherever it goes.
        h.set("docs", nil)
        h.set("cache-old/docs", present(0, .directory))
        h.set("cache-old/docs/a.txt", present(1_000))
        h.set("cache-old/docs/b.txt", present(2_000))
        expectEqual(
            await h.run([
                notice("docs", .renamedFrom), notice("cache-old/docs", .renamedTo),
                notice("cache-old/docs/a.txt", .created), notice("cache-old/docs/b.txt", .created),
            ]),
            .stale(.sizeChanged(path: "/root/docs"))
        )
    }

    func testAFolderSwapNetsOutWithinABatch() async throws {
        // As Firefox updates a store: build docs-updating, rename docs away,
        // rename the update into place, remove the old copy.
        let swap: [SnapshotChangeNotice] = [
            notice("docs-updating", .created), notice("docs-updating/a.txt", .created),
            notice("docs-updating/b.txt", .created),
            notice("docs", .renamedFrom), notice("docs-backup", .renamedTo),
            notice("docs-backup/a.txt", .created), notice("docs-backup/b.txt", .created),
            notice("docs-updating", .renamedFrom), notice("docs", .renamedTo),
            notice("docs/a.txt", .created), notice("docs/b.txt", .created),
            notice("docs-backup/a.txt", .removed), notice("docs-backup/b.txt", .removed),
            notice("docs-backup", .removed),
        ]
        let h = try await harness(movedDirectories: true)
        h.set("docs/a.txt", present(1_100))
        h.set("docs/b.txt", present(2_000))
        assertUnchanged(await h.run(swap))
        XCTAssertEqual(h.rootDrift(), 100)
        // Without reported contents, a folder rename still falls back.
        let fallback = try await harness()
        fallback.set("docs-backup", present(0, .directory))
        expectEqual(
            await fallback.run([notice("docs", .renamedFrom), notice("docs-backup", .renamedTo)]),
            .stale(.uncertainChange(path: "/root/docs", .renamed))
        )
    }

    func testASwapSplitAcrossBatchesIsJudgedPerBatch() async throws {
        let h = try await harness(movedDirectories: true)
        h.set("docs", nil)
        h.set("docs-backup", present(0, .directory))
        h.set("docs-backup/a.txt", present(1_000))
        h.set("docs-backup/b.txt", present(2_000))
        // Alone in its batch, the shown folder's departure is visible though
        // a replacement follows; the Linux watch coalesces bursts for this.
        expectEqual(
            await h.run([
                notice("docs", .renamedFrom), notice("docs-backup", .renamedTo),
                notice("docs-backup/a.txt", .created), notice("docs-backup/b.txt", .created),
            ]),
            .stale(.sizeChanged(path: "/root/docs"))
        )
    }

    func testTheCauseNamesTheLargestVisibleChange() async throws {
        let h = try await harness()
        h.set("cache/c1", present(600))
        h.set("docs/a.txt", present(9_000))
        expectEqual(
            await h.run([notice("cache/c1"), notice("docs/a.txt")]),
            .stale(.sizeChanged(path: "/root/docs/a.txt"))
        )
    }

    func testANewFolderTheWatchCannotFollowMarksStale() async throws {
        // A per-folder watch covers new folders, except one it reports it
        // could not watch.
        let h = try await harness()
        h.set("cache/new", present(0, .directory))
        assertUnchanged(await h.run([notice("cache/new", .created)]))
        h.set("cache/sealed", present(0, .directory))
        expectEqual(
            await h.run([notice("cache/sealed", .created), notice("cache/sealed", .unwatchedDirectory)]),
            .stale(.uncertainChange(path: "/root/cache/sealed", .unwatchedDirectory))
        )
    }

    func testRootRenameReplacementOrRemovalMarksStale() async throws {
        let renamed = try await harness()
        expectEqual(await renamed.run([notice("", .renamedUnpaired)]), .stale(.rootChanged(path: "/root/")))
        let removed = try await harness()
        removed.set("", nil)
        expectEqual(await removed.run([notice("", .removed)]), .stale(.rootChanged(path: "/root/")))
        let replaced = try await harness()
        replaced.set("", present(0))
        expectEqual(await replaced.run([notice("")]), .stale(.rootChanged(path: "/root/")))
        let touched = try await harness()
        assertUnchanged(await touched.run([notice("")]))
    }

    func testTrackedPathLimitMarksStale() async throws {
        let h = try await harness(trackedPathLimit: 3)
        for index in 1...3 {
            h.set("cache/n\(index)", present(1))
            assertUnchanged(await h.run([notice("cache/n\(index)", .created)]))
        }
        h.set("cache/n4", present(1))
        expectEqual(await h.run([notice("cache/n4", .created)]), .stale(.trackingLimit))
    }

    func testAStoreThatIsNoLongerCompletedEndsJudgement() async throws {
        let h = try await harness()
        await h.store.markStale()
        expectEqual(await h.run([notice("docs/a.txt")]), .finished)
        let tracker = await SizeRelevantInvalidation.tracker(
            for: h.store,
            coverage: SnapshotChangeCoverage(newDirectories: true)
        )
        XCTAssertNil(tracker)
    }

    // MARK: Bounds

    func testTrackedPathLimitCountsSharedAndOrdinaryPathsTogether() async throws {
        // A 400-byte bound and three 1-byte files stay below the 1_011-byte
        // threshold, so only the count can end tracking.
        let h = try await harness(trackedPathLimit: 3)
        h.set("docs/link", .present(kind: .regularFile, bytes: 400, sharedStorage: true))
        assertUnchanged(await h.run([notice("docs/link", .created)]))
        for index in 1...2 {
            h.set("cache/n\(index)", present(1))
            assertUnchanged(await h.run([notice("cache/n\(index)", .created)]))
        }
        XCTAssertEqual(h.tracker.trackedPathCount, 3)
        h.set("cache/n3", present(1))
        expectEqual(await h.run([notice("cache/n3", .created)]), .stale(.trackingLimit))
    }

    func testTrackedPathLimitCountsDeletedSharedPaths() async throws {
        // Deleting an empty hard link adds neither drift nor a bound to judge.
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: directory("root"))
        try await store.insert(file("big.bin", 1_000_000), under: store.rootID)
        for index in 1...3 {
            try await store.insert(DiscoveredEntry(
                displayName: "empty-\(index)",
                kind: .regularFile,
                reportedBytes: 0,
                storageIdentity: .hardLink(StorageObjectKey(scope: VolumeScopeID(low: 1), object: UInt64(index)))
            ), under: store.rootID)
        }
        await store.finishSuccess(unaccountedSpace: nil)
        let policy = SizeRelevancePolicy(trackedPathLimit: 2, coverage: SnapshotChangeCoverage(newDirectories: true))
        let h = Harness(store: store, tracker: SizeRelevanceTracker(rootBytes: 1_000_000, policy: policy))
        for index in 1...2 {
            assertUnchanged(await h.run([notice("empty-\(index)", .removed)]))
        }
        XCTAssertEqual(h.tracker.trackedPathCount, 2)
        XCTAssertEqual(h.tracker.uncertainty(of: store.rootID), 0)
        expectEqual(await h.run([notice("empty-3", .removed)]), .stale(.trackingLimit))
    }

    func testRemovingManyNewSiblingFoldersExaminesOnlyTheirTrackedPaths() async throws {
        let count = 200
        for explicitChildRemovals in [false, true] {
            let h = try await harness()
            var created: [SnapshotChangeNotice] = []
            var removed: [SnapshotChangeNotice] = []
            for index in 0 ..< count {
                h.set("cache/d\(index)", present(0, .directory))
                h.set("cache/d\(index)/f", present(1))
                created += [notice("cache/d\(index)", .created), notice("cache/d\(index)/f", .created)]
            }
            assertUnchanged(await h.run(created))
            XCTAssertEqual(h.rootDrift(), Int64(count))
            XCTAssertEqual(h.tracker.trackedPathCount, 2 * count)
            for index in 0 ..< count {
                h.set("cache/d\(index)", nil)
                h.set("cache/d\(index)/f", nil)
                removed.append(notice("cache/d\(index)", .removed))
                if explicitChildRemovals { removed.append(notice("cache/d\(index)/f", .removed)) }
            }
            assertUnchanged(await h.run(removed))
            XCTAssertEqual(h.rootDrift(), 0, "explicit child removals: \(explicitChildRemovals)")
            XCTAssertEqual(h.tracker.trackedPathCount, 0)
            // One tracked file beneath each folder; twice that leaves room for
            // bookkeeping, far below the count * count of a scan per folder.
            XCTAssertLessThanOrEqual(h.tracker.descendantSearchSteps, 2 * count)
        }
    }

    func testRemovingManyPresentedSiblingFoldersExaminesOnlyTheirTrackedPaths() async throws {
        // root 1_000_200 bytes, threshold 1_001: big.bin and 200 folders, each
        // holding one 1-byte file that has since grown to 2 bytes.
        let count = 200
        for explicitChildRemovals in [false, true] {
            let store = TreeStore(scanID: ScanID(rawValue: 1), root: directory("root"))
            try await store.insert(file("big.bin", 1_000_000), under: store.rootID)
            for index in 0 ..< count {
                let folder = try await store.insert(directory("s\(index)"), under: store.rootID)
                try await store.insert(file("f", 1), under: folder)
            }
            await store.finishSuccess(unaccountedSpace: nil)
            let coverage = SnapshotChangeCoverage(newDirectories: true)
            let initial = await SizeRelevantInvalidation.tracker(for: store, coverage: coverage)
            let h = try Harness(store: store, tracker: XCTUnwrap(initial))
            var grown: [SnapshotChangeNotice] = []
            var removed: [SnapshotChangeNotice] = []
            for index in 0 ..< count {
                h.set("s\(index)/f", present(2))
                grown.append(notice("s\(index)/f"))
            }
            assertUnchanged(await h.run(grown))
            XCTAssertEqual(h.rootDrift(), Int64(count))
            XCTAssertEqual(h.tracker.trackedPathCount, count)
            for index in 0 ..< count {
                h.set("s\(index)/f", nil)
                removed.append(notice("s\(index)", .removed))
                if explicitChildRemovals { removed.append(notice("s\(index)/f", .removed)) }
            }
            assertUnchanged(await h.run(removed))
            // Each folder leaves with its present 2 bytes, counted once.
            XCTAssertEqual(h.rootDrift(), -Int64(count), "explicit child removals: \(explicitChildRemovals)")
            XCTAssertEqual(h.tracker.trackedPathCount, 0)
            XCTAssertLessThanOrEqual(h.tracker.descendantSearchSteps, 2 * count)
        }
    }

    func testChangeLookupNeverRetainsAnIndexOverItsBudget() async throws {
        // wide/ has ten entries against a budget of eight; a/ and b/ fit one
        // at a time beside the root's three.
        let limit = 8
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: directory("root"))
        await store.setChangeLookupIndexLimit(limit)
        var firstDuplicate: [String: NodeID] = [:]
        for name in ["wide", "a", "b"] {
            let folder = try await store.insert(directory(name), under: store.rootID)
            // Two entries share a comparison name; the first inserted stands for it.
            firstDuplicate[name] = try await store.insert(DiscoveredEntry(
                displayName: "Dup", comparisonName: Array("dup".utf8), kind: .regularFile, reportedBytes: 1
            ), under: folder)
            try await store.insert(DiscoveredEntry(
                displayName: "dup", comparisonName: Array("dup".utf8), kind: .regularFile, reportedBytes: 2
            ), under: folder)
            for index in 0 ..< (name == "wide" ? limit : 3) {
                try await store.insert(file("f\(index)", 1), under: folder)
            }
        }
        await store.finishSuccess(unaccountedSpace: nil)

        for folder in ["wide", "a", "wide", "b", "a", "wide"] {
            for name in ["dup", "f0", "f2", "missing"] {
                let resolved = await store.resolveChangePaths([path("\(folder)/\(name)").components])
                let resolution = try XCTUnwrap(resolved?.first)
                XCTAssertEqual(resolution.resolvesFully, name != "missing", "\(folder)/\(name)")
                XCTAssertEqual(resolution.chain.count, name == "missing" ? 2 : 3, "\(folder)/\(name)")
                if name == "dup" { XCTAssertEqual(resolution.chain.last?.id, firstDuplicate[folder], folder) }
                let retained = await store.changeLookupIndexedEntryCount
                XCTAssertLessThanOrEqual(retained, limit, "\(folder)/\(name)")
            }
        }
        // One batch across every folder resolves the same way.
        let batch = await store.resolveChangePaths(["wide", "a", "b"].map { path("\($0)/f\(limit - 1)").components })
        XCTAssertEqual(batch?.map(\.resolvesFully), [true, false, false])
        let retained = await store.changeLookupIndexedEntryCount
        XCTAssertLessThanOrEqual(retained, limit)
    }

    // MARK: Service

    func testServiceIgnoresIrrelevantChurnAndReportsTheVisibleChange() async throws {
        let probe = NoticeProbe()
        probe.set("/root/docs/a.txt", present(1_000))
        probe.set("/root/big.bin", present(1_000_000))
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(invalidation: probe.source)))
        var iterator = handle.events.makeAsyncIterator()
        while let event = await iterator.next(), !event.isTerminal {}
        await service.snapshotDidBecomeVisible(handle.id)

        probe.send([notice("docs/a.txt"), notice("docs/~tmp", .created), notice("docs/~tmp", .removed)])
        await probe.waitUntilJudged(batches: 1)
        expectEqual(try await service.summary(handle.id).state, .completed)

        probe.set("/root/big.bin", present(1_002_000))
        probe.send([notice("big.bin")])
        guard case let .snapshotInvalidated(invalidation) = await iterator.next() else {
            return XCTFail("expected snapshot invalidation")
        }
        XCTAssertEqual(invalidation.cause, .sizeChanged(path: "/root/big.bin"))
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.state, .stale)
        XCTAssertEqual(summary.root.aggregateBytes, 1_003_000)
    }

    func testSignalSourcesAndAppOperationsKeepTheirCauses() async throws {
        let (signals, continuation) = AsyncStream.makeStream(of: Void.self)
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(
            invalidation: SnapshotInvalidationSource(events: signals, retaining: 0)
        )))
        var iterator = handle.events.makeAsyncIterator()
        while let event = await iterator.next(), !event.isTerminal {}
        continuation.yield(())
        guard case let .snapshotInvalidated(invalidation) = await iterator.next() else {
            return XCTFail("expected snapshot invalidation")
        }
        XCTAssertEqual(invalidation.cause, .unlocatedChange(.unspecified))

        let operated = ScanService()
        let second = try await operated.startScan(ScanRequest(root: token(invalidation: nil)))
        var secondIterator = second.events.makeAsyncIterator()
        while let event = await secondIterator.next(), !event.isTerminal {}
        // Waits for the completed runner's handoff; the app mutates only a
        // presented result.
        await operated.snapshotDidBecomeVisible(second.id)
        await operated.filesystemOperationDidMutate(second.id)
        guard case let .snapshotInvalidated(operation) = await secondIterator.next() else {
            return XCTFail("expected snapshot invalidation")
        }
        XCTAssertEqual(operation.cause, .filesystemOperation)
    }

    private func token(invalidation: SnapshotInvalidationSource?) -> ScanRootToken {
        ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0),
                directory: FakeItem.directory([
                    .file("big.bin", 1_000_000),
                    .folder("docs", [.file("a.txt", 1_000), .file("b.txt", 2_000)]),
                ]),
                metric: .allocatedBytes,
                mediaClass: .localUnknown,
                invalidation: invalidation
            )
        }
    }

    private func expectEqual<Value: Equatable>(
        _ actual: Value,
        _ expected: Value,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    private func assertUnchanged(
        _ outcome: SizeRelevantInvalidation.Outcome,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(outcome, .unchanged, file: file, line: line)
    }
}

private indirect enum FakeItem: Sendable {
    case file(String, UInt64)
    case folder(String, [FakeItem])

    static func directory(_ items: [FakeItem]) -> TraversalDirectory {
        TraversalDirectory { _, _ in
            TraversalEnumeration(entries: items.map { item in
                switch item {
                case let .file(name, bytes):
                    TraversalEntry(record: DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: bytes))
                case let .folder(name, children):
                    TraversalEntry(
                        record: DiscoveredEntry(displayName: name, kind: .directory, reportedBytes: 0),
                        directory: directory(children)
                    )
                }
            })
        }
    }
}

private final class NoticeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<[SnapshotChangeNotice]>.Continuation
    private let notices: AsyncStream<[SnapshotChangeNotice]>
    private var world: [String: SnapshotRestat] = [:]
    private var restatBatches = 0

    init() {
        (notices, continuation) = AsyncStream.makeStream(of: [SnapshotChangeNotice].self)
    }

    deinit { continuation.finish() }

    var source: SnapshotInvalidationSource {
        SnapshotInvalidationSource(
            notices: notices,
            retaining: self,
            coverage: SnapshotChangeCoverage(newDirectories: true),
            activation: .resultPresentation,
            restat: { [weak self] path in self?.restat(path) ?? .failed }
        )
    }

    func set(_ path: String, _ restat: SnapshotRestat?) {
        lock.withLock { world[path] = restat }
    }

    func send(_ batch: [SnapshotChangeNotice]) {
        continuation.yield(batch)
    }

    /// Waits until the rule has re-stat the last path of `batches` batches.
    func waitUntilJudged(batches: Int) async {
        for _ in 0 ..< 2_000 {
            if lock.withLock({ restatBatches >= batches }) {
                // Let the judged batch finish before the caller inspects state.
                try? await Task.sleep(for: .milliseconds(20))
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func restat(_ path: SnapshotChangePath) -> SnapshotRestat {
        lock.withLock {
            if path.displayPath == "/root/docs/~tmp" { restatBatches += 1 }
            return world[path.displayPath] ?? .notFound
        }
    }
}

private extension ScanEvent {
    var isTerminal: Bool {
        switch self {
        case .finished, .cancelled, .failed: true
        case .started, .changed, .snapshotInvalidated: false
        }
    }
}
