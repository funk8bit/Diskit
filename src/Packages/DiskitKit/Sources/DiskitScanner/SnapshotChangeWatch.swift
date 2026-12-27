import Dispatch

/// Follows changes beneath a retained result for as long as it is retained:
/// judges them by the size-relevant rule until the result goes stale, and
/// keeps the changed paths either way, so that a folder rescan can tell
/// whether anything outside its folder changed.
actor SnapshotChangeWatch {
    /// What one platform watch covers: the whole result, or a rescanned folder.
    private struct Area {
        /// The folder's path from the result's root; empty for the whole result.
        let prefix: [[UInt8]]
        let source: SnapshotInvalidationSource
        /// Every changed path so far, with the kinds reported for it.
        var changes: [SnapshotChangePath: Set<SnapshotChangeKind>] = [:]
        /// Set once the changed paths are not all known: everything the area
        /// covers then counts as changed.
        var lost: SnapshotStaleCause?
        var task: Task<Void, Never>?
    }

    /// simplified: counts each path that ever changed, also one that is gone
    /// again, so a result kept for very long reaches it, and once stale then
    /// stays so until a full scan. Drop paths that net out if that matters.
    private static let changedPathLimit = 65_536

    let counters = SnapshotChangeCounters()
    private let report: @Sendable (SnapshotStaleCause) async -> Void
    private var store: TreeStore
    private var tracker: SizeRelevanceTracker?
    private var areas: [Int: Area] = [:]
    private var nextArea = 0
    private var stale = false
    /// A change that no watch could place.
    private var unlocated: SnapshotStaleCause?
    private var stopped = false
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(store: TreeStore, report: @escaping @Sendable (SnapshotStaleCause) async -> Void) {
        self.store = store
        self.report = report
    }

    /// Batches and a folder's replacement take turns: each suspends while it
    /// reads the store.
    func hold() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    func stop() {
        stopped = true
        for area in areas.values { area.task?.cancel() }
        areas.removeAll()
    }

    /// Starts `source`, whose paths are relative to the folder at `prefix`.
    func watch(_ source: SnapshotInvalidationSource, at prefix: [[UInt8]] = []) {
        guard !stopped else { return }
        let id = nextArea
        nextArea += 1
        areas[id] = Area(prefix: prefix, source: source)
        source.beginMonitoring()
        areas[id]?.task = Task {
            // Keep adapter-owned watch handles and buffers alive until event
            // consumption ends. Capturing only the stream permits an optimized
            // build to release the source lifetime and self-cancel its I/O.
            defer { source.retainLifetime() }
            switch source.events {
            case let .signals(events):
                for await _ in events {
                    guard !Task.isCancelled else { return }
                    _ = await receive([.unlocated(.unspecified)], from: id)
                    return
                }
            case let .notices(notices):
                for await batch in notices {
                    guard !Task.isCancelled, await receive(batch, from: id) else { return }
                }
            }
        }
    }

    /// The app's own operation names no path. A running located watch reports
    /// where it was; without one it counts as a change everywhere.
    func operationDidMutate() {
        stale = true
        let located = areas.values.contains {
            guard $0.prefix.isEmpty, $0.lost == nil, case .notices = $0.source.events else { return false }
            return true
        }
        if !located, unlocated == nil { unlocated = .filesystemOperation }
    }

    /// Takes one batch; false once the area has nothing more to tell, which
    /// ends its platform watch.
    private func receive(_ batch: [SnapshotChangeNotice], from id: Int) async -> Bool {
        await hold()
        defer { release() }
        guard !stopped, var area = areas[id] else { return false }
        // A rescanned folder's own watch covers what is inside it.
        let inner = areas.values.map(\.prefix).filter { Self.isInside($0, area.prefix) }
        var fresh: [SnapshotChangeNotice] = []
        fresh.reserveCapacity(batch.count)
        for notice in batch {
            switch notice {
            case let .unlocated(reason):
                area.lost = .unlocatedChange(reason)
                fresh.append(notice)
            case let .located(path, kind):
                let path = area.prefix.isEmpty ? path : SnapshotChangePath(
                    components: area.prefix + path.components, displayPath: path.displayPath)
                if inner.contains(where: { Self.isInside(path.components, $0) }) { continue }
                area.changes[path, default: []].insert(kind)
                fresh.append(.located(path, kind))
            }
        }
        if area.lost == nil, area.changes.count > Self.changedPathLimit { area.lost = .trackingLimit }
        if area.lost != nil { area.changes = [:] }
        areas[id] = area
        if !stale, !fresh.isEmpty {
            let started = DispatchTime.now().uptimeNanoseconds
            let outcome = await judge(fresh, from: area.source, at: area.prefix)
            counters.record(
                notices: fresh.count,
                trackedPaths: tracker?.trackedPathCount ?? 0,
                nanoseconds: DispatchTime.now().uptimeNanoseconds - started
            )
            switch outcome {
            case .unchanged: break
            case .finished: stale = true
            case let .stale(cause):
                guard !stopped, !Task.isCancelled else { return false }
                stale = true
                await report(cause)
            }
        }
        return !stale || area.lost == nil
    }

    private func judge(_ notices: [SnapshotChangeNotice], from source: SnapshotInvalidationSource,
                       at prefix: [[UInt8]]) async -> SizeRelevantInvalidation.Outcome {
        if tracker == nil {
            tracker = await SizeRelevantInvalidation.tracker(for: store, coverage: source.coverage)
        }
        // Moved out while it judges, so its tables are not copied.
        guard var judging = tracker.take() else { return .finished }
        let outcome = await SizeRelevantInvalidation.evaluate(notices, tracker: &judging, store: store) { path in
            source.restat(prefix.isEmpty ? path : SnapshotChangePath(
                components: Array(path.components.dropFirst(prefix.count)), displayPath: path.displayPath))
        }
        tracker = judging
        return outcome
    }

    /// Goes on with `merged`, the result with the folder at `prefix` read
    /// again: forgets what changed inside it, judges every other change
    /// against `merged`, and watches the folder through its own `source`.
    /// Returns why `merged` is stale, or nil. Called while held.
    func replace(folder prefix: [[UInt8]], in merged: TreeStore,
                 source: SnapshotInvalidationSource?) async -> SnapshotStaleCause? {
        store = merged
        tracker = nil
        var cause = unlocated
        for (id, area) in areas.sorted(by: { $0.key < $1.key }) {
            if area.prefix.starts(with: prefix) {
                area.task?.cancel()
                areas[id] = nil
                continue
            }
            let changes = area.changes.filter { !Self.isInside($0.key.components, prefix) }
            areas[id]?.changes = changes
            cause = cause ?? area.lost
            guard cause == nil, !changes.isEmpty else { continue }
            let notices = changes.flatMap { path, kinds in kinds.map { SnapshotChangeNotice.located(path, $0) } }
            if case let .stale(found) = await judge(notices, from: area.source, at: area.prefix) { cause = found }
        }
        stale = cause != nil
        if let source { watch(source, at: prefix) }
        return cause
    }

    private static func isInside(_ path: [[UInt8]], _ folder: [[UInt8]]) -> Bool {
        path.count > folder.count && path.starts(with: folder)
    }
}
