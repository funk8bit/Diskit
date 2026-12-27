import Dispatch
import Foundation

/// Where a scanner awaits its package-only test probe, so a test can hold a
/// suspension that is otherwise too brief to interleave with.
package enum ScanSuspensionPoint: Sendable {
    /// After a traversal's runner takes a folder's result, before it inserts
    /// that result.
    case resultTaken
    /// Before a successful traversal's runner reads its final progress.
    case finalProgress
    /// Before that runner reads its root record.
    case rootRecord
    /// After a runner has sent a change notice, before it goes on.
    case changeNoticeSent
    /// After the service has retained a terminated scan, before it publishes
    /// that scan's terminal event.
    case retained
    /// After a runner has published its terminal event.
    case terminalPublished
    /// After a presentation acknowledgement has read its scan's state.
    case acknowledgement
    /// After a fresh list page's items are built, before its snapshot is cached.
    case listPageBuilt
    /// After a file-type histogram request has read its tree, before it starts
    /// a worker.
    case fileTypeTreeRead
    /// In a file-type histogram worker, before it aggregates.
    case fileTypeWorkerStarted
    /// In a new traversal worker task, before it takes its first folder.
    case traversalWorkerStarted
    /// Before a gathered-coverage query looks up its scan.
    case gatheredCoverage
}

public actor ScanService {
    private struct ScanSlot: Sendable {
        let id: ScanID
        let store: TreeStore
        let channel: ScanEventChannel
        let task: Task<Void, Never>
        let root: ResolvedScanRoot
        let mountPolicy: MountPolicy
        /// The folder of the retained result this scan reads again; nil for a
        /// scan of its own.
        let folder: NodeID?
        /// Nil for a scan that doesn't measure its stages.
        let instrumentation: ScanInstrumentation?
    }

    private struct RetainedSlot: Sendable {
        let id: ScanID
        var store: TreeStore
        let channel: ScanEventChannel
        let root: ResolvedScanRoot
        var mountPolicy: MountPolicy
        var pendingInvalidation: SnapshotInvalidationSource?
        let watch: SnapshotChangeWatch
        var staleCause: SnapshotStaleCause?
        /// The app's own file operation came while a folder was read again.
        var operationDuringRescan = false
    }

    struct CachedTreeSnapshot: Sendable {
        let scan: ScanID
        let snapshot: TreeSnapshot
    }

    private var nextScanValue: UInt64 = 1
    private var active: ScanSlot?
    private var retained: RetainedSlot?
    private var starting = false
    var nextQuerySnapshotValue: UInt64 = 1
    var querySnapshots: [QuerySnapshotID: CachedListSnapshot] = [:]
    var treeSnapshotCache: CachedTreeSnapshot?
    /// Full-arena copies made by `queryTree`, for tests of query memory.
    private(set) var treeSnapshotMaterializationCount: UInt64 = 0
    static let fileTypeCacheLimit = 8
    var nextFileTypeAccessValue: UInt64 = 1
    var fileTypeAggregationCount: UInt64 = 0
    var fileTypeHistograms: [FileTypeCacheKey: CachedFileTypeHistogram] = [:]
    var inFlightFileTypeHistograms:
        [FileTypeCacheKey: InFlightFileTypeHistogram] = [:]

    let suspensionProbe: (@Sendable (ScanSuspensionPoint) async -> Void)?

    public init() {
        suspensionProbe = nil
    }

    /// For tests: awaits `probe` at each `ScanSuspensionPoint`.
    package init(suspensionProbe probe: @escaping @Sendable (ScanSuspensionPoint) async -> Void) {
        suspensionProbe = probe
    }

    deinit {
        let activeSlot = active
        let retainedSlot = retained
        activeSlot?.task.cancel()
        for entry in inFlightFileTypeHistograms.values { entry.task.cancel() }
        Task {
            if let activeSlot { await activeSlot.channel.close() }
            if let retainedSlot {
                await retainedSlot.watch.stop()
                await retainedSlot.channel.close()
            }
        }
    }

    public func startScan(
        _ request: ScanRequest,
        replacing replacement: ScanID? = nil
    ) async throws -> ScanHandle {
        try await startScanImpl(
            request,
            replacing: replacement,
            treeStoreInsertionAttribution: nil
        )
    }

    package func startScan(
        _ request: ScanRequest,
        replacing replacement: ScanID? = nil,
        treeStoreInsertionAttribution:
            TreeStoreInsertionAttribution?
    ) async throws -> ScanHandle {
        try await startScanImpl(
            request,
            replacing: replacement,
            treeStoreInsertionAttribution:
                treeStoreInsertionAttribution
        )
    }

    /// Reads one folder of the retained result `scan` again and puts what it
    /// finds in place of that folder's contents. `request.root` is
    /// the folder's own token. The handle's events are those of an ordinary
    /// scan of the folder, under a scan ID of its own; meanwhile `scan` stays
    /// retained and answers queries as before.
    ///
    /// `.finished` comes once `scan` holds the new contents, at a new
    /// revision: entries still there keep their node IDs, and those gone are
    /// unknown nodes. Read `overview(_:)` then, for the whole result's counts
    /// and whether it is still stale. After `.cancelled` or `.failed`, and when
    /// this throws, `scan` is as it was. Cancelling either ID cancels the
    /// folder's scan.
    ///
    /// The root itself takes a full scan, so naming it throws, as does a
    /// folder of another volume when the request stays in the root's.
    /// simplified: a followed link leads no further than the folder itself, so
    /// one to elsewhere in the result is marked incomplete until a full scan.
    /// Give the adapters the outer root as a link's bounds if that matters.
    public func rescanFolder(
        _ node: NodeID,
        of scan: ScanID,
        _ request: ScanRequest
    ) async throws -> ScanHandle {
        guard active == nil, !starting else { throw ScanStartError.scanAlreadyActive }
        guard let retained, retained.id == scan else { throw ScanStartError.replacementMismatch }
        starting = true
        defer { starting = false }
        _ = try await retained.store.folderPath(node)
        if try await retained.store.record(node).flags.contains(.mountBoundary),
           request.mountPolicy == .stayInRootScope { throw ScanStartError.unsupportedRootKind }
        return try await launch(request, folder: node, treeStoreInsertionAttribution: nil)
    }

    private func startScanImpl(
        _ request: ScanRequest,
        replacing replacement: ScanID?,
        treeStoreInsertionAttribution:
            TreeStoreInsertionAttribution?
    ) async throws -> ScanHandle {
        guard active == nil, !starting else { throw ScanStartError.scanAlreadyActive }
        if let retained {
            guard let replacement else { throw ScanStartError.replacementRequired }
            guard replacement == retained.id else { throw ScanStartError.replacementMismatch }
        } else if replacement != nil {
            throw ScanStartError.replacementMismatch
        }

        starting = true
        defer { starting = false }
        return try await launch(request, folder: nil, treeStoreInsertionAttribution: treeStoreInsertionAttribution)
    }

    /// Starts a checked request, while `starting` is set. A folder's scan
    /// leaves the retained result and its queries as they are.
    private func launch(
        _ request: ScanRequest,
        folder: NodeID?,
        treeStoreInsertionAttribution:
            TreeStoreInsertionAttribution?
    ) async throws -> ScanHandle {
        let root: ResolvedScanRoot
        do {
            root = try await request.root.consume(in: folder == nil ? nil : retained?.root.metric)
        } catch let error as ScanStartError {
            throw error
        } catch {
            throw ScanStartError.invalidOrExpiredRootToken
        }

        guard active == nil else { throw ScanStartError.scanAlreadyActive }
        // Sizes by two metrics never add up.
        if folder != nil, root.metric != retained?.root.metric { throw ScanStartError.unsupportedMetricSource }
        let id = ScanID(rawValue: nextScanValue)
        nextScanValue = nextScanValue &+ 1
        precondition(nextScanValue != 0, "scan identifier space exhausted")
        let store = TreeStore(scanID: id, root: root.record)
        let channel = ScanEventChannel()
        let instrumentation = request.measuresStageTimings ? ScanInstrumentation() : nil
        let initialRevision = await store.revision
        let initialRecord = try await store.record(store.rootID)
        let initialProgress = ScanProgress(
            discoveredNodes: 1,
            completedContainers: 0,
            pendingContainers: 1,
            knownBytes: initialRecord.aggregateBytes,
            issueCount: 0,
            issueCounts: []
        )
        let eventClock = ContinuousClock()
        let eventStartedAt = instrumentation.map { _ in eventClock.now }
        _ = await channel.send(.started(ScanStarted(
            scan: id,
            revision: initialRevision,
            metric: root.metric,
            progress: initialProgress
        )))
        if let instrumentation, let eventStartedAt {
            await instrumentation.recordEventDelivery(
                eventStartedAt.duration(to: eventClock.now)
            )
        }

        if folder == nil {
            if let retained {
                await retained.watch.stop()
                await retained.channel.close()
                self.retained = nil
            }
            discardFileTypeQueries()
            querySnapshots.removeAll(keepingCapacity: true)
            treeSnapshotCache = nil
        }
        let suspensionProbe = suspensionProbe
        let task = Task {
            [weak self, request, root, store, channel, instrumentation,
             treeStoreInsertionAttribution, suspensionProbe] in
            let terminal = await ScanRunner.run(
                scan: id,
                request: request,
                root: root,
                store: store,
                channel: channel,
                instrumentation: instrumentation,
                treeStoreInsertionAttribution:
                    treeStoreInsertionAttribution,
                suspensionProbe: suspensionProbe
            )
            if let self {
                await self.scanDidTerminate(id: id, store: store, terminal: terminal)
            } else {
                _ = await channel.send(terminal)
            }
            await suspensionProbe?(.terminalPublished)
        }
        active = ScanSlot(
            id: id,
            store: store,
            channel: channel,
            task: task,
            root: root,
            mountPolicy: request.mountPolicy,
            folder: folder,
            instrumentation: instrumentation
        )
        return ScanHandle(initialVolumeStatistics: folder == nil && request.mountPolicy == .stayInRootScope && root.metric == .allocatedBytes ? root.reconciliation?.initial : nil,
                          id: id, events: ScanEventStream(channel: channel))
    }

    /// Cancels the scan `id`, or the folder rescan of the result `id`.
    public func cancelScan(_ id: ScanID) async {
        guard let active, isActive(id) else { return }
        await active.instrumentation?.markCancellationRequested()
        _ = await active.store.requestCancellation(.requested)
        active.task.cancel()
    }

    /// Cancels an active scan and returns after it has been retained, so a
    /// following replacement start cannot observe it as still active.
    package func cancelScanAndWait(_ id: ScanID) async {
        guard let active, isActive(id) else { return }
        await cancelScan(id)
        await active.task.value
    }

    private func isActive(_ id: ScanID) -> Bool {
        active?.id == id || (active?.folder != nil && retained?.id == id)
    }

    /// Retains a scan whose runner has committed its terminal state, then
    /// publishes that terminal: a consumer that receives it can start a
    /// replacement at once.
    private func scanDidTerminate(id: ScanID, store: TreeStore, terminal: ScanEvent) async {
        guard let slot = active, slot.id == id else { return }
        if let folder = slot.folder {
            await folderScanDidTerminate(slot, folder: folder, terminal: terminal)
            return
        }
        let shouldMonitor = await store.state == .completed
        let watch = SnapshotChangeWatch(store: store) { [weak self] cause in
            await self?.invalidateRetainedScan(id, cause: cause)
        }
        var pendingInvalidation = shouldMonitor ? slot.root.invalidation : nil
        if let source = pendingInvalidation, source.activation == .scanCompletion {
            pendingInvalidation = nil
            await watch.watch(source)
        }
        let newRetained = RetainedSlot(
            id: id,
            store: store,
            channel: slot.channel,
            root: slot.root,
            mountPolicy: slot.mountPolicy,
            pendingInvalidation: pendingInvalidation,
            watch: watch
        )
        active = nil
        retained = newRetained
        querySnapshots.removeAll(keepingCapacity: true)
        treeSnapshotCache = nil
        await suspensionProbe?(.retained)
        // An invalidation sent before this terminal waits for it in the channel.
        _ = await slot.channel.send(terminal)
    }

    /// Ends a folder's scan: a finished one's contents go into the retained
    /// result, in one step, before its terminal event; any other leaves the
    /// result as it was.
    private func folderScanDidTerminate(_ slot: ScanSlot, folder: NodeID, terminal: ScanEvent) async {
        var terminal = terminal
        if case let .finished(finished) = terminal, let earlier = retained {
            do {
                let path = try await earlier.store.folderPath(folder)
                let old = await earlier.store.contents()
                let new = await slot.store.contents()
                // Off this actor, which goes on answering queries.
                let merged = try await Task.detached(priority: .userInitiated) {
                    try TreeStore(merging: new, into: old, at: folder)
                }.value
                let mountPolicy = earlier.mountPolicy == .stayInRootScope ? slot.mountPolicy : earlier.mountPolicy
                let monitors = await merged.state == .completed
                if monitors {
                    let root = try await merged.record(merged.rootID)
                    await merged.setUnaccountedSpace(await earlier.root.unaccountedSpace(
                        mountPolicy: mountPolicy, completeness: root.completeness, knownBytes: root.aggregateBytes))
                }
                await earlier.watch.hold()
                var cause: SnapshotStaleCause?
                if monitors {
                    cause = await earlier.watch.replace(folder: path, in: merged, source: slot.root.invalidation)
                    if cause != nil { await merged.markStale() }
                }
                retained?.store = merged
                retained?.mountPolicy = mountPolicy
                retained?.staleCause = cause
                let operated = retained?.operationDuringRescan ?? false
                retained?.operationDuringRescan = false
                discardFileTypeQueries()
                querySnapshots.removeAll(keepingCapacity: true)
                treeSnapshotCache = nil
                await earlier.watch.release()
                if operated { await filesystemOperationDidMutate(earlier.id) }
            } catch {
                terminal = .failed(ScanFailed(
                    scan: finished.scan,
                    revision: finished.revision,
                    error: .corruptInternalState,
                    progress: finished.progress,
                    warnings: finished.warnings,
                    elapsed: finished.elapsed,
                    completeness: finished.completeness,
                    stageTimings: finished.stageTimings
                ))
            }
        }
        active = nil
        _ = await slot.channel.send(terminal)
    }

    /// The retained result as a whole.
    public func overview(_ id: ScanID) async throws -> ScanOverview {
        guard let retained, retained.id == id else { throw QueryError.unknownScan }
        return try await retained.store.overview(staleCause: retained.staleCause)
    }

    /// The present sizes of `nodes` in the result `id`, without those that a
    /// folder rescan found gone.
    public func sizes(of nodes: Set<NodeID>, in id: ScanID) async throws -> [NodeID: UInt64] {
        try await store(for: id).sizes(of: nodes)
    }

    /// Establishes the mutation baseline after a completed result has reached
    /// its presentation surface. Presentation-gated sources arm exactly once.
    public func snapshotDidBecomeVisible(_ id: ScanID) async {
        // A query can see the committed state before the runner has retained
        // the scan. Do not lose an acknowledgement made then: let the
        // completed runner finish its handoff before arming monitoring.
        if let slot = active, slot.id == id,
           await slot.store.state == .completed {
            await slot.task.value
        }
        guard let slot = retained,
              slot.id == id,
              slot.pendingInvalidation != nil,
              await slot.store.state == .completed else {
            return
        }
        await suspensionProbe?(.acknowledgement)
        // Another acknowledgement or a replacement can run during the awaits
        // above. Claim the source from the current slot without suspending;
        // scan IDs are never reused, so a matching ID is the same scan.
        guard retained?.id == id, let source = retained?.pendingInvalidation else { return }
        retained?.pendingInvalidation = nil
        await slot.watch.watch(source)
    }

    /// What the size-relevant rule has judged for a retained scan, for
    /// profiling. Nil for any other scan.
    package func snapshotChangeStatistics(_ id: ScanID) -> SnapshotChangeStatistics? {
        guard let retained, retained.id == id else { return nil }
        return retained.watch.counters.value
    }

    /// Explicit invalidation after a frontend-owned, identity-revalidated mutation.
    public func filesystemOperationDidMutate(_ id: ScanID) async {
        guard let watch = retained?.watch, retained?.id == id else { return }
        if active?.folder != nil { retained?.operationDuringRescan = true }
        await watch.operationDidMutate()
        await invalidateRetainedScan(id, cause: .filesystemOperation)
    }

    private func invalidateRetainedScan(_ id: ScanID, cause: SnapshotStaleCause) async {
        guard let retained, retained.id == id else { return }
        guard await retained.store.state == .completed else { return }
        self.retained?.staleCause = cause
        let revision = await retained.store.markStale()
        retainFileTypeQueriesForStaleSnapshot(scan: id, revision: revision)
        treeSnapshotCache = nil
        _ = await retained.channel.send(.snapshotInvalidated(ScanInvalidation(
            scan: id,
            revision: revision,
            cause: cause
        )))
    }

    func store(for id: ScanID) throws -> TreeStore {
        if let active, active.id == id { return active.store }
        if let retained, retained.id == id { return retained.store }
        throw QueryError.unknownScan
    }

    func queryTree(for id: ScanID) async throws -> TreeSnapshot {
        let store = try store(for: id)
        let revision = await store.revision
        if let cached = treeSnapshotCache,
           cached.scan == id,
           cached.snapshot.revision == revision {
            return cached.snapshot
        }
        let snapshot = await store.snapshot()
        treeSnapshotMaterializationCount &+= 1
        // A folder rescan replaced the store meanwhile: nothing of it is kept.
        guard (try? self.store(for: id)) === store else { return snapshot }
        switch snapshot.state {
        case .completed, .stale, .cancelled, .failed:
            treeSnapshotCache = CachedTreeSnapshot(scan: id, snapshot: snapshot)
        case .active, .cancelling:
            break
        }
        return snapshot
    }


    func capabilities(for id: ScanID) throws -> (store: TreeStore, inspection: InspectionResolver?) {
        if let active, active.id == id { return (active.store, active.root.inspection) }
        if let retained, retained.id == id { return (retained.store, retained.root.inspection) }
        throw QueryError.unknownScan
    }
}

/// Keeps the blocks' entries for `TraversalDirectory.enumerate` outside a
/// scan. Copied entries keep their names: a returned listing
/// empties only a names buffer nothing else shares.
final class GatheredTraversalBlocks: TraversalBlockReceiver, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [TraversalEntry] = []

    func receive(_ block: TraversalEnumeration, of node: NodeID) {
        lock.withLock { entries.append(contentsOf: block.entries) }
        block.listing?.returnToPool()
    }

    /// No other worker lists here, so the listing makes every block itself.
    func receive(part: @escaping @Sendable () -> TraversalEnumeration, of node: NodeID) -> Bool { false }

    func taken() -> [TraversalEntry] { lock.withLock { entries } }
}

private enum WorkResult: Sendable {
    case success(node: NodeID, enumeration: TraversalEnumeration, elapsed: Duration)
    /// A block of a folder still being listed.
    case block(node: NodeID, enumeration: TraversalEnumeration)
    /// A block of a folder still being listed, which another worker makes,
    /// in its place among the folder's blocks.
    case part(node: NodeID, part: TraversalPart)
    case failure(node: NodeID, isRoot: Bool, issue: EntryIssue?, elapsed: Duration)
}

private struct DirectoryWork: Sendable {
    let node: NodeID
    let directory: TraversalDirectory
    let isRoot: Bool
}

/// A worker's next task: a pending folder, or a part of a folder being
/// listed.
private enum TraversalWork: Sendable {
    case folder(DirectoryWork)
    case part(TraversalPart)
}

/// A block of a wide folder whose entries the worker it is handed to makes
/// while the folder's listing goes on. The runner waits for it
/// in its place in the folder's listing order.
private final class TraversalPart: @unchecked Sendable {
    private let lock = NSLock()
    /// The adapter's work, run once by that worker, then released with
    /// whatever it holds open.
    private var work: (@Sendable () -> TraversalEnumeration)?
    private var made: (enumeration: TraversalEnumeration, elapsed: Duration)?
    private var waiter: UnsafeContinuation<(enumeration: TraversalEnumeration, elapsed: Duration), Never>?

    init(_ work: @escaping @Sendable () -> TraversalEnumeration) { self.work = work }

    /// Makes the block, on the one worker the part was handed to.
    func run() -> TraversalEnumeration {
        guard let work = work.take() else { preconditionFailure("a part ran twice") }
        return work()
    }

    /// Hands the made block to the runner, waking it if it waits.
    func finish(_ enumeration: TraversalEnumeration, elapsed: Duration) {
        let waking = lock.withLock {
            () -> UnsafeContinuation<(enumeration: TraversalEnumeration, elapsed: Duration), Never>? in
            guard let waiter = waiter.take() else {
                made = (enumeration, elapsed)
                return nil
            }
            return waiter
        }
        waking?.resume(returning: (enumeration, elapsed))
    }

    /// The made block, once its worker has made it.
    func finished() async -> (enumeration: TraversalEnumeration, elapsed: Duration) {
        await withUnsafeContinuation { continuation in
            let ready = lock.withLock {
                () -> (enumeration: TraversalEnumeration, elapsed: Duration)? in
                guard let made = made.take() else {
                    waiter = continuation
                    return nil
                }
                return made
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// The traversal's pending folders, in order, and the results its workers
/// deliver, shared by the runner and its workers. A worker delivers each
/// result and takes the next pending folder itself, so it need not wait for
/// the runner to take that result. Workers take no folder while
/// more than `limit` results wait, so at most twice `limit` results wait for
/// a slow runner. A worker that can take no folder waits for the runner to
/// hand it one rather than ending, so a traversal starts at most `limit`
/// worker tasks, not one whenever work returns to an empty slot.
private final class TraversalQueue: TraversalBlockReceiver, @unchecked Sendable {
    /// The runner's next step for free capacity.
    enum Assignment {
        /// Hand this pending folder to this waiting worker.
        case resume(UnsafeContinuation<TraversalWork?, Never>, TraversalWork)
        /// Start this many new workers.
        case start(Int)
    }

    private let lock = NSLock()
    private let limit: Int
    private var pending: [DirectoryWork?]
    private var nextPending = 0
    private var results: [WorkResult] = []
    /// Workers started and not waiting for a folder.
    private var running = 0
    /// Workers waiting for a folder or a part: resumed with one, or with nil
    /// once the traversal ends.
    private var idle: [UnsafeContinuation<TraversalWork?, Never>] = []
    /// Set once a folder's part found no worker idle: from then on every
    /// free slot gets a worker, which waits for the next part when no
    /// folder is pending.
    private var startsPartWorkers = false
    /// The runner, waiting for a result or for no worker to run. Taken
    /// under the lock, so it is resumed once.
    private var waiter: UnsafeContinuation<Void, Never>?

    init(root: DirectoryWork, limit: Int) {
        pending = [root]
        self.limit = limit
    }

    /// The runner queues inserted child folders, in order.
    func append(_ works: [DirectoryWork?]) {
        guard !works.isEmpty else { return }
        lock.withLock { pending.append(contentsOf: works) }
    }

    /// The runner hands the next pending folder to a waiting worker or, with
    /// none waiting, reserves a new worker for each free slot with a pending
    /// folder. Neither while more than `limit` results wait.
    func assign() -> Assignment {
        lock.withLock {
            if !idle.isEmpty, let work = nextWorkLocked() {
                running += 1
                return .resume(idle.removeLast(), .folder(work))
            }
            let free = limit - running - idle.count
            let count = startsPartWorkers ? free
                : results.count <= limit ? min(free, pending.count - nextPending) : 0
            running += count
            return .start(count)
        }
    }

    /// A worker delivers its last result, if any, and takes the next pending
    /// folder. When none is pending, or more than `limit` results wait, it
    /// waits until the runner hands it one, a listing hands it a part, or
    /// the traversal ends (nil). After its first folder, a cancelled worker
    /// ends (nil) instead.
    func take(delivering result: WorkResult?, cancelled: Bool) async -> TraversalWork? {
        let delivered = result != nil
        let (work, ends, waking) = lock.withLock {
            () -> (DirectoryWork?, Bool, UnsafeContinuation<Void, Never>?) in
            if let result { results.append(result) }
            let waking = delivered ? waiter.take() : nil
            guard !delivered || !cancelled else {
                running -= 1
                return (nil, true, waking)
            }
            return (nextWorkLocked(), false, waking)
        }
        waking?.resume()
        if let work { return .folder(work) }
        if ends { return nil }
        return await withUnsafeContinuation { worker in
            // Checked again under the lock: the runner may have queued or
            // made room for a folder since.
            let (ready, waking) = lock.withLock {
                () -> (DirectoryWork?, UnsafeContinuation<Void, Never>?) in
                if let work = nextWorkLocked() { return (work, nil) }
                running -= 1
                idle.append(worker)
                // The runner waits only while a worker runs: with none
                // left, it ends the traversal or hands out more work.
                return (nil, running == 0 ? waiter.take() : nil)
            }
            waking?.resume()
            if let ready { worker.resume(returning: .folder(ready)) }
        }
    }

    /// A worker delivers a block of the folder it lists, ahead of that
    /// folder's result, and goes on listing. Blocks wait with
    /// the results, so while more than `limit` wait no worker takes a
    /// folder; the listing worker itself is not held back.
    func receive(_ block: TraversalEnumeration, of node: NodeID) {
        let waking = lock.withLock { () -> UnsafeContinuation<Void, Never>? in
            results.append(.block(node: node, enumeration: block))
            return waiter.take()
        }
        waking?.resume()
    }

    /// A listing worker hands a part of its folder to an idle worker, and
    /// queues the part as a result in its place among the folder's blocks.
    /// With no worker idle it refuses, and the next assignment
    /// starts a worker in every free slot for later parts. Only an idle
    /// worker takes one, never a busy one: the runner waits for each part
    /// in order, so a part waiting behind a busy worker would hold up every
    /// result after it.
    func receive(part work: @escaping @Sendable () -> TraversalEnumeration, of node: NodeID) -> Bool {
        let part = TraversalPart(work)
        let (worker, waking) = lock.withLock {
            () -> (UnsafeContinuation<TraversalWork?, Never>?, UnsafeContinuation<Void, Never>?) in
            guard let worker = idle.popLast() else {
                startsPartWorkers = true
                return (nil, nil)
            }
            running += 1
            results.append(.part(node: node, part: part))
            return (worker, waiter.take())
        }
        guard let worker else { return false }
        waking?.resume()
        worker.resume(returning: .part(part))
        return true
    }

    /// Takes the next pending folder, unless more than `limit` results wait.
    /// Called with the lock held.
    private func nextWorkLocked() -> DirectoryWork? {
        guard results.count <= limit, nextPending < pending.count else { return nil }
        // Release each consumed slot, so a directory's adapter state (an
        // open handle or descriptor) ends with its enumeration rather
        // than with the traversal.
        guard let work = pending[nextPending].take() else {
            preconditionFailure("pending work consumed twice")
        }
        nextPending += 1
        if nextPending >= 256, nextPending * 2 >= pending.count {
            pending.removeFirst(nextPending)
            nextPending = 0
        }
        return work
    }

    /// The runner takes the next result in delivery order, waiting for one
    /// while a worker runs; nil once none waits and no worker runs, when it
    /// ends the waiting workers.
    func nextResult() async -> WorkResult? {
        while true {
            var finished = false
            var ending: [UnsafeContinuation<TraversalWork?, Never>] = []
            let next: WorkResult? = lock.withLock {
                if !results.isEmpty { return results.removeFirst() }
                finished = running == 0
                if finished { swap(&ending, &idle) }
                return nil
            }
            if let next { return next }
            if finished {
                for worker in ending { worker.resume(returning: nil) }
                return nil
            }
            await withUnsafeContinuation { continuation in
                let waits = lock.withLock {
                    guard results.isEmpty, running > 0 else { return false }
                    waiter = continuation
                    return true
                }
                if !waits { continuation.resume() }
            }
        }
    }
}

private enum ScanRunner {
    static func run(
        scan: ScanID,
        request: ScanRequest,
        root: ResolvedScanRoot,
        store: TreeStore,
        channel: ScanEventChannel,
        instrumentation: ScanInstrumentation?,
        treeStoreInsertionAttribution:
            TreeStoreInsertionAttribution?,
        suspensionProbe: (@Sendable (ScanSuspensionPoint) async -> Void)?
    ) async -> ScanEvent {
        let clock = ContinuousClock()
        // Stage durations and the scan's elapsed time are read only for a
        // scan that measures them; its listings are timed here only where
        // the adapter leaves that to the scanner.
        let measuresStages = request.measuresStageTimings
        let timesListings = measuresStages && root.scannerTimesListings
        let startedAt = measuresStages ? clock.now : nil
        var discovered: UInt64 = 1
        var completedContainers: UInt64 = 0
        var containerCount: UInt64 = 1
        var issueCount: UInt64 = 0
        var issueCounts: [ScanIssueCategory: UInt64] = [:]
        var warnings: [EntryIssue] = []
        var warningSet: Set<EntryIssue> = []
        var parentByContainer: [NodeID: NodeID] = [:]
        var unfinishedChildren: [NodeID: Int] = [:]
        var containerReasons: [NodeID: IncompletenessReasons] = [:]
        // For a later folder rescan: the issues of each entry that
        // has any, and the folder each followed link leads to.
        var issuesByNode: [NodeID: [EntryIssue]] = [:]
        var followedTargets: [NodeID: StorageIdentity] = [:]
        var fatal: ScanFatalError?
        var directoryEnumerationDuration: Duration = .zero
        var adapterMetadataDuration: Duration = .zero
        var storeInsertionDuration: Duration = .zero
        var terminalReconciliationDuration: Duration = .zero
        var enumeratedDirectories: UInt64 = 0
        var insertedNodes: UInt64 = 0
        var replayAttribution = ScannerReplayAttribution()
        var visitedTraversalIdentities: Set<StorageIdentity> = []
        if let identity = root.traversalIdentity {
            visitedTraversalIdentities.insert(identity)
        }
        var emitter = ChangeEmitter(
            scan: scan,
            store: store,
            channel: channel,
            policy: request.progress,
            instrumentation: instrumentation
        )

        func noteChanges(_ count: Int) async {
            guard request.progress.emitsChangeNotices else { return }
            if await emitter.noteChanges(count, readProgress: progress) {
                await suspensionProbe?(.changeNoticeSent)
            }
        }

        func addWarnings(_ issues: [EntryIssue]) {
            issueCount &+= UInt64(issues.count)
            for issue in issues {
                issueCounts[issue.category, default: 0] &+= 1
                if warningSet.insert(issue).inserted { warnings.append(issue) }
            }
        }

        func addImportIssues(_ importValue: ScannerTreeImport) {
            issueCount &+= importValue.issueCount
            for item in importValue.issueCounts {
                issueCounts[item.category, default: 0] &+= item.count
            }
            for warning in importValue.warnings
                where warningSet.insert(warning).inserted {
                warnings.append(warning)
            }
        }

        func presentedIssueCounts() -> [ScanIssueCount] {
            ScanIssueCategory.allCases.compactMap { category in
                guard let count = issueCounts[category], count > 0 else { return nil }
                return ScanIssueCount(category: category, count: count)
            }
        }

        do {
            replayAttribution.storeCallCount &+= 1
            try await store.beginContainer(store.rootID)
            await noteChanges(1)
        } catch {
            fatal = .corruptInternalState
        }

        func progress() async -> ScanProgress {
            replayAttribution.storeCallCount &+= 1
            let rootRecord = try? await store.record(store.rootID)
            return ScanProgress(
                discoveredNodes: discovered,
                completedContainers: completedContainers,
                pendingContainers: containerCount &- completedContainers,
                knownBytes: rootRecord?.aggregateBytes ?? 0,
                issueCount: issueCount,
                issueCounts: presentedIssueCounts()
            )
        }

        func reasons(for issues: [EntryIssue]) -> IncompletenessReasons {
            var result: IncompletenessReasons = []
            if !issues.isEmpty { result.insert(.unknownDescendants) }
            if issues.contains(.arithmeticOverflow) { result.insert(.arithmeticOverflow) }
            if issues.contains(.providerSizeOmitted) { result.insert(.unknownBytes) }
            return result
        }

        // The folder and each ancestor it finishes complete in one store
        // call, then make one note. One chain is held for the scan and
        // emptied after each use.
        var chain: [(id: NodeID, reasons: IncompletenessReasons)] = []
        func completeCascade(from initial: NodeID) async throws {
            defer { chain.removeAll(keepingCapacity: true) }
            var current: NodeID? = initial
            while let node = current {
                chain.append((node, containerReasons[node] ?? []))
                guard let parent = parentByContainer[node] else { break }
                let remaining = max(0, (unfinishedChildren[parent] ?? 1) - 1)
                unfinishedChildren[parent] = remaining
                current = remaining == 0 ? parent : nil
            }
            replayAttribution.storeCallCount &+= 1
            try await store.complete(chain)
            completedContainers &+= UInt64(chain.count)
            await noteChanges(chain.count)
        }

        var usedTreeImport = false
        if fatal == nil, let source = root.treeImportSource {
            let importStartedAt = measuresStages ? clock.now : nil
            do {
                if let importValue = try await source.load(
                    linkPolicy: request.linkPolicy,
                    mountPolicy: request.mountPolicy
                ) {
                    if let importStartedAt {
                        directoryEnumerationDuration +=
                            importStartedAt.duration(to: clock.now)
                    }
                    usedTreeImport = true
                    addImportIssues(importValue)
                    let insertionStartedAt = measuresStages ? clock.now : nil
                    replayAttribution.storeCallCount &+= 1
                    let result = try await store.importCompleteTree(
                        importValue,
                        attribution: treeStoreInsertionAttribution
                    )
                    if let insertionStartedAt {
                        storeInsertionDuration +=
                            insertionStartedAt.duration(to: clock.now)
                    }
                    switch result {
                    case let .completed(importedNodeCount):
                        for (offset, node) in importValue.nodes.enumerated() where !node.issues.isEmpty {
                            issuesByNode[NodeID(rawValue: UInt32(offset + 1))] = node.issues
                        }
                        discovered &+= UInt64(importedNodeCount)
                        insertedNodes &+= UInt64(importedNodeCount)
                        enumeratedDirectories =
                            importValue.traversedContainerCount
                        containerCount = importValue.traversedContainerCount
                        completedContainers =
                            importValue.traversedContainerCount
                        await noteChanges(1)
                    case .cancelled:
                        replayAttribution.storeCallCount &+= 1
                        _ = await store.requestCancellation(.requested)
                    }
                }
            } catch is CancellationError {
                usedTreeImport = true
                replayAttribution.storeCallCount &+= 1
                _ = await store.requestCancellation(.requested)
            } catch {
                usedTreeImport = true
                fatal = .adapterInvariant
            }
        }

        if fatal == nil, !usedTreeImport {
            await withDiscardingTaskGroup { group in
                let limit = request.maximumConcurrentDirectories
                    ?? root.defaultConcurrentDirectories
                    ?? root.mediaClass.defaultConcurrency
                let queue = TraversalQueue(
                    root: DirectoryWork(
                        node: store.rootID,
                        directory: root.directory,
                        isRoot: true
                    ),
                    limit: limit
                )

                @Sendable func enumerate(_ work: DirectoryWork) async -> WorkResult {
                    let workerClock = ContinuousClock()
                    let enumerationStartedAt = timesListings ? workerClock.now : nil
                    // The listing's time, when the scanner times it; else zero.
                    func elapsed() -> Duration {
                        enumerationStartedAt.map { $0.duration(to: workerClock.now) } ?? .zero
                    }
                    if Task.isCancelled {
                        return .failure(
                            node: work.node,
                            isRoot: work.isRoot,
                            issue: nil,
                            elapsed: .zero
                        )
                    }
                    do {
                        let result = try await work.directory.enumerate(
                            linkPolicy: request.linkPolicy,
                            mountPolicy: request.mountPolicy,
                            blocks: TraversalBlocks(receiver: queue, node: work.node)
                        )
                        return .success(
                            node: work.node,
                            enumeration: result,
                            elapsed: elapsed()
                        )
                    } catch let error as TraversalEnumerationFailure {
                        return .failure(
                            node: work.node,
                            isRoot: work.isRoot,
                            issue: error.issue,
                            elapsed: elapsed()
                        )
                    } catch {
                        return .failure(
                            node: work.node,
                            isRoot: work.isRoot,
                            issue: .unexpectedTraversalFailure,
                            elapsed: elapsed()
                        )
                    }
                }

                // Makes a part handed to this worker, timed as a listing is;
                // the runner takes it from the part.
                @Sendable func make(_ part: TraversalPart) {
                    let workerClock = ContinuousClock()
                    let startedAt = timesListings ? workerClock.now : nil
                    let enumeration = part.run()
                    part.finish(
                        enumeration,
                        elapsed: startedAt.map { $0.duration(to: workerClock.now) } ?? .zero
                    )
                }

                // Hand pending work to each waiting worker, then start a
                // worker in each free slot with pending work left. A worker
                // then takes folders, waiting while none is pending or too
                // many results wait, until the traversal ends or it is
                // cancelled.
                func scheduleAvailable() {
                    guard !Task.isCancelled else { return }
                    while true {
                        switch queue.assign() {
                        case let .resume(worker, work):
                            worker.resume(returning: work)
                        case let .start(count):
                            for _ in 0 ..< count {
                                group.addTask {
                                    await suspensionProbe?(.traversalWorkerStarted)
                                    var result: WorkResult?
                                    while let work = await queue.take(
                                        delivering: result.take(),
                                        cancelled: Task.isCancelled
                                    ) {
                                        switch work {
                                        case let .folder(folder): result = await enumerate(folder)
                                        case let .part(part): make(part)
                                        }
                                    }
                                }
                            }
                            return
                        }
                    }
                }

                // One folder's children at a time, held for the traversal
                // and emptied after each use: the store's entries,
                // each child's folder to traverse and reasons, and the
                // folders to queue.
                var storeChildren: [TreeStore.InitialChild] = []
                var childTraversals: [(directory: TraversalDirectory?, reasons: IncompletenessReasons)] = []
                var childWork: [DirectoryWork?] = []
                // The few children with issues, and the followed links, by
                // their places among the children, until these have IDs.
                var childIssues: [(offset: Int, issues: [EntryIssue])] = []
                var childLinks: [(offset: Int, target: StorageIdentity)] = []
                // The folders that sent a block and whose listing has not
                // ended; empty while every folder is listed whole,
                // so other folders make no lookup for them.
                var foldersListedInBlocks: Set<NodeID> = []

                // Inserts one listed block of a folder's entries, queues its
                // child folders and notes the change; returns how many child
                // folders it queued. A folder listed whole is one block. Not
                // forced inline: copied into both result cases, this async
                // function made the per-entry loop about 5% more instructions
                // on Linux ordinary trees.
                func insertListed(
                    _ enumeration: TraversalEnumeration,
                    under node: NodeID,
                    measuredBytes: UInt64?
                ) async throws -> Int {
                    addWarnings(enumeration.issues)
                    if !enumeration.issues.isEmpty { issuesByNode[node, default: []] += enumeration.issues }
                    childIssues.removeAll(keepingCapacity: true)
                    childLinks.removeAll(keepingCapacity: true)
                    containerReasons[node, default: []].formUnion(reasons(for: enumeration.issues))
                    for entry in enumeration.entries {
                        if Task.isCancelled { break }
                        addWarnings(entry.issues)
                        if !entry.issues.isEmpty { childIssues.append((storeChildren.count, entry.issues)) }
                        let traversalIdentity = entry.traversalIdentity
                            ?? (entry.directory == nil ? nil : entry.record.storageIdentity)
                        let repeatedTraversal = traversalIdentity.map {
                            !visitedTraversalIdentities.insert($0).inserted
                        } ?? false
                        if let traversalIdentity, entry.record.kind == .symbolicLink {
                            childLinks.append((storeChildren.count, traversalIdentity))
                        }
                        let discoveredRecord: DiscoveredEntry
                        if repeatedTraversal {
                            // The name, packed or not, is kept
                            // as it is.
                            discoveredRecord = DiscoveredEntry(
                                name: entry.record.name,
                                kind: entry.record.kind,
                                reportedBytes: entry.record.reportedBytes,
                                storageIdentity: entry.record.storageIdentity,
                                flags: entry.record.flags.union(.repeatedDirectory),
                                inspectionIdentity: entry.record.inspectionIdentity
                            )
                        } else {
                            discoveredRecord = entry.record
                        }
                        let entryReasons = reasons(for: entry.issues)
                        let traverses = entry.directory != nil &&
                            !discoveredRecord.flags.contains(
                                .repeatedDirectory
                            )
                        storeChildren.append(TreeStore.InitialChild(
                            entry: discoveredRecord,
                            lifecycle: traverses
                                ? .enumerating
                                : .complete(entryReasons)
                        ))
                        childTraversals.append((
                            directory: traverses
                                ? entry.directory
                                : nil,
                            reasons: entryReasons
                        ))
                    }
                    let insertionStartedAt = measuresStages ? clock.now : nil
                    replayAttribution.insertionBatchCount &+= 1
                    if storeChildren.isEmpty {
                        replayAttribution.emptyInsertionBatchCount &+= 1
                    }
                    replayAttribution.maximumInsertionBatchSize = max(
                        replayAttribution.maximumInsertionBatchSize,
                        UInt64(storeChildren.count)
                    )
                    replayAttribution.storeCallCount &+= 1
                    let childIDs = try await store.insertInitialChildren(
                        storeChildren,
                        under: node,
                        measuredBytes: measuredBytes,
                        attribution:
                            treeStoreInsertionAttribution
                    )
                    storeChildren.removeAll(keepingCapacity: true)
                    for (offset, issues) in childIssues where offset < childIDs.count {
                        issuesByNode[NodeID(rawValue: UInt32(childIDs.lowerBound + offset))] = issues
                    }
                    for (offset, target) in childLinks where offset < childIDs.count {
                        followedTargets[NodeID(rawValue: UInt32(childIDs.lowerBound + offset))] = target
                    }
                    if let insertionStartedAt {
                        storeInsertionDuration +=
                            insertionStartedAt.duration(to: clock.now)
                    }
                    // The store has copied the children's names, and
                    // nothing here keeps an entry, so a lent listing
                    // goes back to its pool.
                    enumeration.listing?.returnToPool()
                    insertedNodes &+= UInt64(childIDs.count)
                    discovered &+= UInt64(childIDs.count)
                    var childContainerCount = 0
                    for (traversal, rawID) in
                        zip(childTraversals, childIDs) {
                        if let directory = traversal.directory {
                            let child = NodeID(rawValue: UInt32(rawID))
                            containerReasons[child] = traversal.reasons
                            containerCount &+= 1
                            childContainerCount += 1
                            parentByContainer[child] = node
                            childWork.append(DirectoryWork(
                                node: child,
                                directory: directory,
                                isRoot: false
                            ))
                        } else {
                            continue
                        }
                    }
                    childTraversals.removeAll(keepingCapacity: true)
                    queue.append(childWork)
                    childWork.removeAll(keepingCapacity: true)
                    await noteChanges(childIDs.count * 2)
                    return childContainerCount
                }

                // Counts a listing's time, or a part's.
                func addListingTimings(_ enumeration: TraversalEnumeration, elapsed: Duration) {
                    if timesListings {
                        // The adapter reports only the metadata time
                        // it split out of the listing timed here.
                        let metadata = enumeration.stageTimings?.adapterMetadata ?? .zero
                        directoryEnumerationDuration += max(.zero, elapsed - metadata)
                        adapterMetadataDuration += metadata
                    } else if measuresStages, let timings = enumeration.stageTimings {
                        directoryEnumerationDuration += timings.directoryEnumeration
                        adapterMetadataDuration += timings.adapterMetadata
                    }
                }

                scheduleAvailable()
                while let result = await queue.nextResult() {
                    if Task.isCancelled {
                        group.cancelAll()
                        continue
                    }
                    // Taking a result makes room for a worker that waits
                    // while too many results wait. The result's own children are
                    // queued after their insertion gives them ids.
                    scheduleAvailable()
                    await suspensionProbe?(.resultTaken)
                    do {
                        switch result {
                        case let .failure(node, isRoot, reportedIssue, elapsed):
                            enumeratedDirectories &+= 1
                            directoryEnumerationDuration += elapsed
                            let issue = reportedIssue ?? .unexpectedTraversalFailure
                            addWarnings([issue])
                            issuesByNode[node, default: []].append(issue)
                            if isRoot {
                                fatal = issue == .vanishedOrReplaced
                                    ? .rootLost : .unrecoverableRootIO
                                group.cancelAll()
                            } else {
                                containerReasons[node, default: []].formUnion(reasons(for: [issue]))
                                if !foldersListedInBlocks.isEmpty,
                                   foldersListedInBlocks.remove(node) != nil,
                                   let open = unfinishedChildren[node] {
                                    // A folder that sent blocks completes
                                    // once its queued child folders do.
                                    unfinishedChildren[node] = open - 1
                                    if open == 1 { try await completeCascade(from: node) }
                                } else {
                                    try await completeCascade(from: node)
                                }
                            }
                        case let .success(node, enumeration, elapsed):
                            enumeratedDirectories &+= 1
                            addListingTimings(enumeration, elapsed: elapsed)
                            let childContainerCount = try await insertListed(
                                enumeration,
                                under: node,
                                measuredBytes: enumeration.measuredBytes
                            )
                            // A folder that sent blocks counts its child
                            // folders not yet complete, and one for its
                            // listing, which has now ended.
                            var remaining = childContainerCount
                            if !foldersListedInBlocks.isEmpty,
                               foldersListedInBlocks.remove(node) != nil {
                                remaining += (unfinishedChildren[node] ?? 1) - 1
                            }
                            unfinishedChildren[node] = remaining
                            if remaining == 0 {
                                try await completeCascade(from: node)
                            }
                        case let .block(node, enumeration):
                            let childContainerCount = try await insertListed(
                                enumeration,
                                under: node,
                                measuredBytes: nil
                            )
                            // One more than the block's child folders, for
                            // the listing still running, keeps the folder
                            // from completing before its last block.
                            unfinishedChildren[node] =
                                (unfinishedChildren[node] ?? 1) + childContainerCount
                            foldersListedInBlocks.insert(node)
                        case let .part(node, part):
                            // Inserted as a block, in its place among the
                            // folder's blocks, once its worker has made it;
                            // its time counts as a listing's.
                            let (enumeration, elapsed) = await part.finished()
                            addListingTimings(enumeration, elapsed: elapsed)
                            let childContainerCount = try await insertListed(
                                enumeration,
                                under: node,
                                measuredBytes: nil
                            )
                            unfinishedChildren[node] =
                                (unfinishedChildren[node] ?? 1) + childContainerCount
                            foldersListedInBlocks.insert(node)
                        }
                    } catch {
                        fatal = .corruptInternalState
                        group.cancelAll()
                        // A failed insertion leaves its folder's children.
                        storeChildren.removeAll(keepingCapacity: true)
                        childTraversals.removeAll(keepingCapacity: true)
                    }
                    scheduleAvailable()
                }
            }
        }

        replayAttribution.storeCallCount &+= 1
        let storeIsCancelling = await isCancelling(store)
        let cancelled = Task.isCancelled || storeIsCancelling
        let outcome: TreeStore.TraversalOutcome
        var reconciliationStartedAt: ContinuousClock.Instant?
        if cancelled {
            outcome = .cancellation(.requested)
        } else if let fatal {
            outcome = .failure(fatal)
        } else {
            await suspensionProbe?(.finalProgress)
            let finalProgress = await progress()
            await suspensionProbe?(.rootRecord)
            replayAttribution.storeCallCount &+= 1
            let rootRecord = try? await store.record(store.rootID)
            reconciliationStartedAt = measuresStages ? clock.now : nil
            let unaccountedSpace = await root.unaccountedSpace(
                mountPolicy: request.mountPolicy,
                completeness: rootRecord?.completeness,
                knownBytes: finalProgress.knownBytes
            )
            outcome = .success(unaccountedSpace: unaccountedSpace)
        }
        // A cancellation accepted at any suspension since the decision above
        // wins here; the event below follows the state the store committed.
        replayAttribution.storeCallCount &+= 1
        let (state, revision) = await store.finishTraversal(
            outcome, issues: issuesByNode, followedTargets: followedTargets)
        if let reconciliationStartedAt {
            terminalReconciliationDuration = reconciliationStartedAt.duration(to: clock.now)
        }
        let finalProgress = await progress()
        replayAttribution.storeCallCount &+= 1
        let rootRecord = try? await store.record(store.rootID)
        // A scan that doesn't measure its stages makes no hop for them.
        var measured: ScanInstrumentation.Measurements?
        if let instrumentation {
            measured = await instrumentation.measurements(terminalAt: clock.now)
        }
        let stageTimings = ScanInstrumentation.snapshot(
            directoryEnumeration: directoryEnumerationDuration,
            adapterMetadata: adapterMetadataDuration,
            storeInsertion: storeInsertionDuration,
            terminalReconciliation: terminalReconciliationDuration,
            enumeratedDirectories: enumeratedDirectories,
            insertedNodes: insertedNodes,
            replayAttribution: replayAttribution,
            progressAttribution: emitter.attribution(),
            measured: measured
        )
        let elapsed = startedAt.map { $0.duration(to: clock.now) } ?? .zero
        switch state {
        case let .cancelled(reason):
            return .cancelled(ScanCancelled(
                scan: scan,
                revision: revision,
                reason: reason,
                progress: finalProgress,
                warnings: warnings,
                elapsed: elapsed,
                completeness: rootRecord?.completeness ?? .incomplete(
                    knownBytes: finalProgress.knownBytes,
                    reasonSummary: .cancelled
                ),
                stageTimings: stageTimings
            ))
        case let .failed(error):
            return .failed(ScanFailed(
                scan: scan,
                revision: revision,
                error: error,
                progress: finalProgress,
                warnings: warnings,
                elapsed: elapsed,
                completeness: rootRecord?.completeness ?? .incomplete(
                    knownBytes: finalProgress.knownBytes,
                    reasonSummary: .unknownDescendants
                ),
                stageTimings: stageTimings
            ))
        case .completed, .stale:
            return .finished(ScanFinished(
                scan: scan,
                revision: revision,
                progress: finalProgress,
                warnings: warnings,
                elapsed: elapsed,
                completeness: rootRecord?.completeness ?? .complete,
                stageTimings: stageTimings
            ))
        case .active, .cancelling:
            preconditionFailure("TreeStore.finishTraversal left scan \(scan) in non-terminal state \(state)")
        }
    }

    private static func isCancelling(_ store: TreeStore) async -> Bool {
        switch await store.state {
        case .active, .completed, .stale: false
        case .cancelling, .cancelled: true
        case .failed: false
        }
    }
}

/// Throttles the runner's change notices. The runner owns it, so a notice it
/// throttles costs no hop.
private struct ChangeEmitter {
    let scan: ScanID
    let store: TreeStore
    let channel: ScanEventChannel
    let policy: ProgressPolicy
    /// Nil for a scan that doesn't measure its stages.
    let instrumentation: ScanInstrumentation?
    let clock = ContinuousClock()
    /// The last notice's instant, first the scan's start: read only for a
    /// scan that emits notices, the only one that notes changes.
    var lastEmission: ContinuousClock.Instant?
    var pendingChanges = 0
    var adaptiveThreshold: Int
    var progressNoteCount: UInt64 = 0
    var progressChangeCount: UInt64 = 0
    var progressEmissionCount: UInt64 = 0
    var coalescedProgressEmissionCount: UInt64 = 0
    var maximumAdaptiveProgressThreshold: UInt64
    var storeCallCount: UInt64 = 0

    init(
        scan: ScanID,
        store: TreeStore,
        channel: ScanEventChannel,
        policy: ProgressPolicy,
        instrumentation: ScanInstrumentation?
    ) {
        self.scan = scan
        self.store = store
        self.channel = channel
        self.policy = policy
        self.instrumentation = instrumentation
        lastEmission = policy.emitsChangeNotices ? clock.now : nil
        adaptiveThreshold = policy.changeThreshold
        maximumAdaptiveProgressThreshold = UInt64(max(0, policy.changeThreshold))
    }

    /// Notes `count` changes and sends a notice when the policy allows one,
    /// reading progress, a store hop, only then. Returns whether it sent one.
    mutating func noteChanges(
        _ count: Int,
        readProgress: () async -> ScanProgress
    ) async -> Bool {
        progressNoteCount &+= 1
        progressChangeCount &+= UInt64(max(0, count))
        pendingChanges += count
        let now = clock.now
        let elapsed = lastEmission.map { $0.duration(to: now) } ?? .zero
        guard elapsed >= policy.maximumInterval
                || (elapsed >= policy.minimumInterval && pendingChanges >= adaptiveThreshold) else {
            return false
        }
        let progress = await readProgress()
        storeCallCount &+= 1
        let revision = await store.revision
        let deliveryStartedAt = instrumentation.map { _ in clock.now }
        let coalesced = await channel.send(.changed(ScanChangeNotice(
            scan: scan,
            revision: revision,
            progress: progress
        )))
        if let instrumentation, let deliveryStartedAt {
            await instrumentation.recordEventDelivery(
                deliveryStartedAt.duration(to: clock.now)
            )
        }
        progressEmissionCount &+= 1
        if coalesced {
            coalescedProgressEmissionCount &+= 1
        }
        pendingChanges = 0
        lastEmission = now
        if coalesced {
            adaptiveThreshold = min(65_536, adaptiveThreshold * 2)
        } else if adaptiveThreshold > policy.changeThreshold {
            adaptiveThreshold = max(policy.changeThreshold, adaptiveThreshold / 2)
        }
        maximumAdaptiveProgressThreshold = max(
            maximumAdaptiveProgressThreshold,
            UInt64(max(0, adaptiveThreshold))
        )
        return true
    }

    func attribution() -> ScannerReplayAttribution {
        var result = ScannerReplayAttribution()
        result.progressNoteCount = progressNoteCount
        result.progressChangeCount = progressChangeCount
        result.progressEmissionCount = progressEmissionCount
        result.coalescedProgressEmissionCount =
            coalescedProgressEmissionCount
        result.maximumAdaptiveProgressThreshold =
            maximumAdaptiveProgressThreshold
        result.storeCallCount = storeCallCount
        return result
    }
}

/// A scan's event delivery time and cancellation request, for a scan that
/// measures its stages only.
private actor ScanInstrumentation {
    struct Measurements: Sendable {
        let eventDelivery: Duration
        let cancellationDrain: Duration?
    }

    private let clock = ContinuousClock()
    private var eventDelivery: Duration = .zero
    private var cancellationRequestedAt: ContinuousClock.Instant?

    func recordEventDelivery(_ duration: Duration) {
        eventDelivery += max(.zero, duration)
    }

    func markCancellationRequested() {
        if cancellationRequestedAt == nil { cancellationRequestedAt = clock.now }
    }

    /// The event delivery time and, once cancellation was requested, the
    /// drain until `terminalAt`.
    func measurements(terminalAt: ContinuousClock.Instant) -> Measurements {
        Measurements(
            eventDelivery: eventDelivery,
            cancellationDrain: cancellationRequestedAt.map { $0.duration(to: terminalAt) }
        )
    }

    /// The scan's stages; `measured` is nil for a scan that doesn't measure
    /// them, which reports no event delivery time and no drain. The delivered
    /// events, the started event and each change notice, are counted either
    /// way, without a hop.
    static func snapshot(
        directoryEnumeration: Duration,
        adapterMetadata: Duration,
        storeInsertion: Duration,
        terminalReconciliation: Duration,
        enumeratedDirectories: UInt64,
        insertedNodes: UInt64,
        replayAttribution: ScannerReplayAttribution,
        progressAttribution: ScannerReplayAttribution,
        measured: Measurements?
    ) -> ScanStageTimings {
        var combinedAttribution = replayAttribution
        combinedAttribution.progressNoteCount =
            progressAttribution.progressNoteCount
        combinedAttribution.progressChangeCount =
            progressAttribution.progressChangeCount
        combinedAttribution.progressEmissionCount =
            progressAttribution.progressEmissionCount
        combinedAttribution.coalescedProgressEmissionCount =
            progressAttribution.coalescedProgressEmissionCount
        combinedAttribution.maximumAdaptiveProgressThreshold =
            progressAttribution.maximumAdaptiveProgressThreshold
        combinedAttribution.storeCallCount &+=
            progressAttribution.storeCallCount
        return ScanStageTimings(
            directoryEnumeration: directoryEnumeration,
            adapterMetadata: adapterMetadata,
            storeInsertion: storeInsertion,
            eventDelivery: measured?.eventDelivery ?? .zero,
            terminalReconciliation: terminalReconciliation,
            cancellationDrain: measured?.cancellationDrain,
            enumeratedDirectories: enumeratedDirectories,
            insertedNodes: insertedNodes,
            deliveredEventsBeforeTerminal: 1 &+ progressAttribution.progressEmissionCount,
            replayAttribution: combinedAttribution
        )
    }
}

private extension ResolvedScanRoot {
    /// The volume's used bytes a complete result does not account for,
    /// measured now. An allocated total above the used bytes stays a completed
    /// scan: shared blocks or filesystem accounting can cause it, and the
    /// capacity presentation notes it as allocation overlap.
    func unaccountedSpace(
        mountPolicy: MountPolicy, completeness: AggregateCompleteness?, knownBytes: UInt64
    ) async -> UnaccountedSpaceRecord? {
        guard mountPolicy == .stayInRootScope, completeness == .complete,
              let source = reconciliation,
              let completed = await source.completionSample(),
              completed.identity == source.initial.identity,
              completed.capacityBytes == source.initial.capacityBytes,
              knownBytes < completed.usedBytes else { return nil }
        return UnaccountedSpaceRecord(
            bytes: completed.usedBytes - knownBytes,
            volumeUsedBytes: completed.usedBytes,
            volumeCapacityBytes: completed.capacityBytes
        )
    }
}
