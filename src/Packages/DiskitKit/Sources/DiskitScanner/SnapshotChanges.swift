import Foundation

/// A changed entry, relative to the scan root, as a platform watch reports it.
public struct SnapshotChangePath: Hashable, Sendable {
    /// Root-relative components in the adapter's comparison bytes, matching
    /// `DiscoveredEntry.comparisonName`. Empty for the scan root itself.
    public let components: [[UInt8]]
    /// The full display path shown on the stale line.
    public let displayPath: String

    public init(components: [[UInt8]], displayPath: String) {
        self.components = components
        self.displayPath = displayPath
    }
}

public enum SnapshotChangeKind: Hashable, Sendable {
    case changed
    case created
    case removed
    /// The old name of a rename whose new name is reported separately.
    case renamedFrom
    /// The new name of a rename whose old name is reported separately.
    case renamedTo
    /// A rename whose other side the platform cannot pair.
    case renamedUnpaired
    /// A new folder whose contents the watch cannot follow, from a source
    /// that covers new folders one at a time.
    case unwatchedDirectory
}

public enum SnapshotChangeUnlocatedReason: Hashable, Sendable {
    /// The platform dropped notices, for example after a buffer overflow.
    case overflow
    /// The watch itself failed or ended.
    case watchFailed
    /// The source reports change without a path.
    case unspecified
}

public enum SnapshotChangeNotice: Hashable, Sendable {
    case located(SnapshotChangePath, SnapshotChangeKind)
    case unlocated(SnapshotChangeUnlocatedReason)
}

/// The entry's present state, measured as the scan measured it.
public enum SnapshotRestat: Hashable, Sendable {
    /// `bytes` uses the scan's metric. For a container it is the container's
    /// own bytes, excluding its children. `sharedStorage` reports a hard link
    /// or a clone whose bytes the scan would attribute to an owner.
    case present(kind: NodeKind, bytes: UInt64, sharedStorage: Bool)
    /// Nothing exists at the path. This is a definite answer.
    case notFound
    /// The entry could not be measured.
    case failed
}

/// What a platform watch covers beyond the entries present at the snapshot.
public struct SnapshotChangeCoverage: Hashable, Sendable {
    /// Whether changes inside a directory created after the snapshot are
    /// reported. A recursive watch covers them; a per-directory watch does not.
    public let newDirectories: Bool
    /// Whether every entry inside a folder moved into place is reported as
    /// created. Then a folder moved away counts as removed with everything
    /// beneath it and one moved into place as new, instead of falling back.
    public let movedDirectories: Bool

    public init(newDirectories: Bool, movedDirectories: Bool = false) {
        self.newDirectories = newDirectories
        self.movedDirectories = movedDirectories
    }
}

public enum SnapshotChangeUncertainty: Hashable, Sendable {
    case renamed
    case restatFailed
    case kindChanged
    case sharedStorage
    case incompleteEntry
    case unwatchedDirectory
}

/// Why a completed snapshot became stale.
public enum SnapshotStaleCause: Hashable, Sendable {
    /// Net change under this path could alter a presented size visibly.
    case sizeChanged(path: String)
    /// A change at this path cannot be measured against the snapshot.
    case uncertainChange(path: String, SnapshotChangeUncertainty)
    case unlocatedChange(SnapshotChangeUnlocatedReason)
    /// The scan root was renamed, replaced or removed.
    case rootChanged(path: String)
    /// More changed paths than the rule tracks.
    case trackingLimit
    /// The app's own identity-revalidated file operation changed the tree.
    case filesystemOperation
}

package struct SizeRelevancePolicy: Hashable, Sendable {
    /// A change is visible at or above `1 / visibleFractionDenominator` of the
    /// root total.
    package var visibleFractionDenominator: UInt64
    package var trackedPathLimit: Int
    package var coverage: SnapshotChangeCoverage

    package init(
        visibleFractionDenominator: UInt64 = 1_000,
        trackedPathLimit: Int = 65_536,
        coverage: SnapshotChangeCoverage
    ) {
        self.visibleFractionDenominator = visibleFractionDenominator
        self.trackedPathLimit = trackedPathLimit
        self.coverage = coverage
    }
}

/// One snapshot node on a changed path.
package struct SnapshotPathNode: Hashable, Sendable {
    package let id: NodeID
    package let kind: NodeKind
    package let contributedBytes: UInt64
    package let aggregateBytes: UInt64
    package let flags: NodeFlags

    package init(
        id: NodeID,
        kind: NodeKind,
        contributedBytes: UInt64,
        aggregateBytes: UInt64,
        flags: NodeFlags
    ) {
        self.id = id
        self.kind = kind
        self.contributedBytes = contributedBytes
        self.aggregateBytes = aggregateBytes
        self.flags = flags
    }
}

/// The snapshot nodes along a changed path, root first. The chain stops at
/// the first component the snapshot does not contain.
package struct SnapshotPathResolution: Hashable, Sendable {
    package let chain: [SnapshotPathNode]
    package let resolvesFully: Bool

    package init(chain: [SnapshotPathNode], resolvesFully: Bool) {
        self.chain = chain
        self.resolvesFully = resolvesFully
    }
}

/// Decides whether change notices make a completed snapshot stale. It tracks
/// each changed path's present bytes and the net drift of every snapshot node
/// above it. Staleness is advisory; the snapshot itself is never altered.
package struct SizeRelevanceTracker: Sendable {
    private struct Observed: Sendable {
        var bytes: UInt64
        /// Snapshot nodes whose drift includes these bytes.
        let chain: [NodeID]
    }

    private static let uncertainFlags: NodeFlags = [
        .inaccessible, .vanished, .metadataUnavailable, .mountBoundary,
        .nonLocal, .repeatedDirectory, .arithmeticOverflow, .cancelled,
        .dataless, .followedSymbolicLink,
    ]

    package let threshold: UInt64
    private let policy: SizeRelevancePolicy
    private var observed: [[[UInt8]]: Observed] = [:]
    /// The next component of every tracked path strictly beneath each prefix.
    private var trackedChildren: [[[UInt8]]: Set<[UInt8]>] = [:]
    private var removed: Set<NodeID> = []
    private var drift: [NodeID: Int64] = [:]
    /// Paths whose storage is linked or cloned: how far their true
    /// contribution can differ from the snapshot's, and the nodes above them.
    private var sharedPaths: [[[UInt8]]: (bytes: UInt64, chain: [NodeID], path: String)] = [:]
    /// The sum of `sharedPaths` amounts beneath each node.
    private var uncertainty: [NodeID: UInt64] = [:]
    /// The batch being judged: each measured change, and each node whose
    /// drift moved with the first path that moved it. Visibility is judged
    /// once the whole batch is applied, so a swap that nets out stays current.
    private var batchChanges: [(path: String, delta: Int64, chain: [NodeID])] = []
    private var batchNodes: [NodeID: String] = [:]
    private var batchNodeOrder: [NodeID] = []
    /// The batch's notices gathered by path: each path once, in the order
    /// first reported and then parents first, its kinds, and its components
    /// to resolve. Held across batches.
    fileprivate var batchPaths: [(offset: Int, path: SnapshotChangePath)] = []
    fileprivate var batchKinds: [SnapshotChangePath: Set<SnapshotChangeKind>] = [:]
    fileprivate var batchComponents: [[[UInt8]]] = []

    package init(rootBytes: UInt64, policy: SizeRelevancePolicy) {
        let denominator = max(policy.visibleFractionDenominator, 1)
        let fraction = rootBytes / denominator + (rootBytes % denominator == 0 ? 0 : 1)
        threshold = max(1, fraction)
        self.policy = policy
    }

    package var trackedPathCount: Int { observed.count + sharedPaths.count }
    package var driftingNodeCount: Int { drift.count }
    /// Entries examined while finding the tracked paths beneath vanished
    /// paths, so a test can bound that work.
    package private(set) var descendantSearchSteps = 0

    package func drift(of node: NodeID) -> Int64 { drift[node] ?? 0 }
    package func uncertainty(of node: NodeID) -> UInt64 { uncertainty[node] ?? 0 }

    /// Applies every notice about one path. `kinds` holds each kind reported
    /// for the path in the batch; `restat` is its state after the batch.
    package mutating func apply(
        path: SnapshotChangePath,
        kinds: Set<SnapshotChangeKind>,
        resolution: SnapshotPathResolution,
        restat: SnapshotRestat
    ) -> SnapshotStaleCause? {
        let display = path.displayPath
        let components = path.components
        let chain = resolution.chain
        guard !chain.isEmpty else { return .uncertainChange(path: display, .incompleteEntry) }
        if chain.contains(where: { !$0.flags.isDisjoint(with: Self.uncertainFlags) }) {
            return .uncertainChange(path: display, .incompleteEntry)
        }
        if kinds.contains(.unwatchedDirectory) {
            return .uncertainChange(path: display, .unwatchedDirectory)
        }
        let renamedAway = !kinds.isDisjoint(with: [.renamedFrom, .renamedUnpaired])
        let renamedIn = !kinds.isDisjoint(with: [.renamedTo, .renamedUnpaired])

        if components.isEmpty {
            if renamedAway || renamedIn { return .rootChanged(path: display) }
            switch restat {
            case .notFound: return .rootChanged(path: display)
            case let .present(kind, _, _) where !kind.isContainer: return .rootChanged(path: display)
            default: break
            }
        }

        // The deepest snapshot entry still standing for this exact path.
        var target: SnapshotPathNode? = resolution.resolvesFully
            && !chain.contains(where: { removed.contains($0.id) }) ? chain.last : nil
        if !resolution.resolvesFully, let deepest = chain.last, !deepest.kind.isContainer {
            return .uncertainChange(path: display, .kindChanged)
        }
        // A renamed file's bytes leave its old path and arrive as a new entry at
        // the new one, both measured. A renamed folder takes a subtree no
        // notice describes, unless the source reports the contents of folders
        // moved into place: then it leaves as a removal, and whatever stands
        // here now is new.
        // Drift stops at a removed folder: nodes that were beneath it are gone,
        // and what now stands at their paths counts toward the folder's path.
        let cut = chain.firstIndex { removed.contains($0.id) }
        let ids = cut.map { chain[...$0].map(\.id) } ?? chain.map(\.id)
        if renamedAway, target?.kind.isContainer == true || hasObservedDescendants(of: components) {
            guard policy.coverage.movedDirectories else { return .uncertainChange(path: display, .renamed) }
            vacate(components, target: target, chain: ids, path: display)
            target = nil
        }
        // Linked bytes belong to an owner that can move between paths, so no
        // single path's change measures them. Adapters give every folder an
        // identity to detect aliases; a folder owner alone is not shared. A
        // folder reference stands for a subtree measured elsewhere.
        if let target, target.kind.isContainer, target.flags.contains(.storageReference) {
            return .uncertainChange(path: display, .sharedStorage)
        }
        // A linked or cloned file can count for anything between none and all
        // of its allocation, so it is bounded by that instead.
        let sharedTarget = target.map {
            !$0.kind.isContainer && !$0.flags.isDisjoint(with: [.storageOwner, .storageReference])
        } ?? false

        switch restat {
        case .failed:
            return .uncertainChange(path: display, .restatFailed)
        case let .present(kind, bytes, sharedStorage):
            if let target {
                if target.kind.isContainer != kind.isContainer
                    || (!kind.isContainer && target.kind != kind) {
                    return .uncertainChange(path: display, .kindChanged)
                }
            }
            if sharedStorage || sharedTarget || sharedPaths[components] != nil {
                if kind.isContainer { return .uncertainChange(path: display, .sharedStorage) }
                bound(components, target: target, chain: ids, path: display, present: bytes)
                if trackedPathCount > policy.trackedPathLimit { return .trackingLimit }
                return nil
            }
            if kind.isContainer && renamedIn && !components.isEmpty {
                // A directory moved into place brings contents no notice
                // describes, unless the source reports them as created. It
                // replaces any folder that stood here.
                guard policy.coverage.movedDirectories else { return .uncertainChange(path: display, .renamed) }
                if target != nil {
                    vacate(components, target: target, chain: ids, path: display)
                    target = nil
                }
            }
            if kind.isContainer, target == nil, observed[components] == nil,
               !policy.coverage.newDirectories {
                return .uncertainChange(path: display, .unwatchedDirectory)
            }
            let baseline = observed[components]?.bytes ?? target?.contributedBytes ?? 0
            track(components, Observed(bytes: bytes, chain: ids))
            if trackedPathCount > policy.trackedPathLimit { return .trackingLimit }
            applyDrift(Self.difference(bytes, baseline), to: ids, path: display)
            return nil
        case .notFound:
            if sharedTarget || sharedPaths[components] != nil {
                // Its bytes may now be attributed to another link.
                bound(components, target: target, chain: ids, path: display, present: 0)
                if trackedPathCount > policy.trackedPathLimit { return .trackingLimit }
                return nil
            }
            vacate(components, target: target, chain: ids, path: display)
            return nil
        }
    }

    /// Replaces a path's measured drift with a bound: its true contribution
    /// lies between none and the largest allocation seen for it.
    private mutating func bound(
        _ components: [[UInt8]],
        target: SnapshotPathNode?,
        chain ids: [NodeID],
        path: String,
        present bytes: UInt64
    ) {
        let contributed = target?.contributedBytes ?? 0
        var amount = max(contributed, bytes)
        if let old = observed[components] {
            amount = max(amount, old.bytes)
            untrack(components)
            applyDrift(Self.difference(contributed, old.bytes), to: old.chain, path: path)
        }
        if let previous = sharedPaths[components] {
            amount = max(amount, previous.bytes)
            for id in previous.chain {
                let current = uncertainty[id] ?? 0
                let remaining = current - min(current, previous.bytes)
                uncertainty[id] = remaining == 0 ? nil : remaining
            }
        }
        sharedPaths[components] = (amount, ids, path)
        for id in ids {
            let (sum, overflow) = (uncertainty[id] ?? 0).addingReportingOverflow(amount)
            uncertainty[id] = overflow ? .max : sum
            noteBatchNode(id, path: path)
        }
    }

    /// Ends a batch: stale when a node it moved now drifts visibly, or could,
    /// counting the bound on shared storage beneath it. The cause names the
    /// largest change through a visible node, else the largest shared path.
    package mutating func finishBatch() -> SnapshotStaleCause? {
        defer {
            batchChanges.removeAll(keepingCapacity: true)
            batchNodes.removeAll(keepingCapacity: true)
            batchNodeOrder.removeAll(keepingCapacity: true)
        }
        let drifting = Set(batchNodeOrder.filter { (drift[$0] ?? 0).magnitude >= threshold })
        if !drifting.isEmpty {
            let largest = batchChanges
                .filter { $0.chain.contains(where: drifting.contains) }
                .max { $0.delta.magnitude < $1.delta.magnitude }
            if let largest { return .sizeChanged(path: largest.path) }
            let first = batchNodeOrder.first(where: drifting.contains)
            return first.flatMap { batchNodes[$0] }.map { .sizeChanged(path: $0) }
        }
        let possible = Set(batchNodeOrder.filter { node in
            let (sum, overflow) = (drift[node] ?? 0).magnitude.addingReportingOverflow(uncertainty[node] ?? 0)
            return overflow || sum >= threshold
        })
        guard !possible.isEmpty else { return nil }
        let largest = sharedPaths.values
            .filter { $0.chain.contains(where: possible.contains) }
            .max { $0.bytes < $1.bytes }
        let path = largest?.path ?? batchNodeOrder.first(where: possible.contains).flatMap { batchNodes[$0] } ?? ""
        return .uncertainChange(path: path, .sharedStorage)
    }

    /// Everything at a path leaves it. A snapshot folder takes its whole
    /// current subtree, including drift already recorded beneath it; any other
    /// entry takes its own bytes and the tracked paths inside it. Paths inside
    /// no longer count separately.
    private mutating func vacate(
        _ components: [[UInt8]],
        target: SnapshotPathNode?,
        chain ids: [NodeID],
        path: String
    ) {
        if let target, target.kind.isContainer {
            let current = Int64(clamping: target.aggregateBytes) &+ (drift[target.id] ?? 0)
            removed.insert(target.id)
            dropObservedDescendants(of: components, sharedDepth: nil, path: path)
            untrack(components)
            applyDrift(-current, to: ids, path: path)
            return
        }
        var delta = -Int64(clamping: observed[components]?.bytes ?? target?.contributedBytes ?? 0)
        if let target { removed.insert(target.id) }
        untrack(components)
        delta &+= dropObservedDescendants(of: components, sharedDepth: ids.count, path: path)
        applyDrift(delta, to: ids, path: path)
    }

    private static func difference(_ new: UInt64, _ old: UInt64) -> Int64 {
        new >= old ? Int64(clamping: new - old) : -Int64(clamping: old - new)
    }

    private func hasObservedDescendants(of components: [[UInt8]]) -> Bool {
        trackedChildren[components] != nil
    }

    private mutating func track(_ key: [[UInt8]], _ entry: Observed) {
        if observed.updateValue(entry, forKey: key) == nil {
            // Grown one component at a time: only a prefix stored as a new
            // key needs its own copy.
            var prefix: [[UInt8]] = []
            for component in key {
                trackedChildren[prefix, default: []].insert(component)
                prefix.append(component)
            }
        }
    }

    private mutating func untrack(_ key: [[UInt8]]) {
        guard observed.removeValue(forKey: key) != nil else { return }
        // Unlink each prefix that is no longer tracked and leads to no
        // tracked path.
        var prefix = key
        while trackedChildren[prefix] == nil, observed[prefix] == nil, let name = prefix.popLast() {
            trackedChildren[prefix]?.remove(name)
            if trackedChildren[prefix]?.isEmpty == true { trackedChildren[prefix] = nil }
        }
    }

    /// Removes tracked paths beneath a vanished path. With a `sharedDepth`,
    /// their bytes leave the drift of every node below the vanished path's
    /// own chain, and the total is returned for that chain, which the caller
    /// adjusts once. Without one, the caller has already accounted for them.
    @discardableResult
    private mutating func dropObservedDescendants(
        of components: [[UInt8]],
        sharedDepth: Int?,
        path: String
    ) -> Int64 {
        guard hasObservedDescendants(of: components) else { return 0 }
        var descendants: [(key: [[UInt8]], value: Observed)] = []
        var pending = [components]
        while let prefix = pending.popLast() {
            for name in trackedChildren[prefix] ?? [] {
                descendantSearchSteps += 1
                let key = prefix + [name]
                pending.append(key)
                if let entry = observed[key] { descendants.append((key, entry)) }
            }
        }
        var shared: Int64 = 0
        for (key, entry) in descendants {
            untrack(key)
            guard let sharedDepth, entry.bytes > 0 else { continue }
            let amount = Int64(clamping: entry.bytes)
            shared &-= amount
            for id in entry.chain.dropFirst(min(sharedDepth, entry.chain.count)) {
                adjust(id, by: -amount, path: path)
            }
        }
        return shared
    }

    private mutating func applyDrift(_ delta: Int64, to chain: [NodeID], path: String) {
        guard delta != 0 else { return }
        batchChanges.append((path, delta, chain))
        for id in chain { adjust(id, by: delta, path: path) }
    }

    private mutating func adjust(_ id: NodeID, by delta: Int64, path: String) {
        let value = (drift[id] ?? 0) &+ delta
        drift[id] = value == 0 ? nil : value
        noteBatchNode(id, path: path)
    }

    private mutating func noteBatchNode(_ id: NodeID, path: String) {
        if batchNodes[id] == nil {
            batchNodes[id] = path
            batchNodeOrder.append(id)
        }
    }
}

/// Runs the size-relevant rule over a source's notice batches.
package enum SizeRelevantInvalidation {
    package enum Outcome: Hashable, Sendable {
        case unchanged
        case stale(SnapshotStaleCause)
        /// The snapshot is no longer a completed result to judge.
        case finished
    }

    /// Rule state for a completed store, or nil once it is no longer completed.
    package static func tracker(
        for store: TreeStore,
        coverage: SnapshotChangeCoverage
    ) async -> SizeRelevanceTracker? {
        guard await store.state == .completed,
              let root = try? await store.record(store.rootID) else { return nil }
        return SizeRelevanceTracker(
            rootBytes: root.aggregateBytes,
            policy: SizeRelevancePolicy(coverage: coverage)
        )
    }

    /// Judges one batch. Each path is resolved and re-stat once, after the
    /// whole batch, so short-lived entries net out.
    package static func evaluate(
        _ batch: [SnapshotChangeNotice],
        tracker: inout SizeRelevanceTracker,
        store: TreeStore,
        restat: (SnapshotChangePath) -> SnapshotRestat
    ) async -> Outcome {
        tracker.batchPaths.removeAll(keepingCapacity: true)
        tracker.batchKinds.removeAll(keepingCapacity: true)
        tracker.batchComponents.removeAll(keepingCapacity: true)
        for notice in batch {
            switch notice {
            case let .unlocated(reason):
                return .stale(.unlocatedChange(reason))
            case let .located(path, kind):
                let pathCount = tracker.batchKinds.count
                tracker.batchKinds[path, default: []].insert(kind)
                if tracker.batchKinds.count > pathCount {
                    tracker.batchPaths.append((tracker.batchPaths.count, path))
                }
            }
        }
        guard !tracker.batchPaths.isEmpty else { return .unchanged }
        // Parents first: a folder that left a path is gone before what now
        // stands beneath that path is measured.
        tracker.batchPaths.sort {
            ($0.path.components.count, $0.offset) < ($1.path.components.count, $1.offset)
        }
        for (_, path) in tracker.batchPaths { tracker.batchComponents.append(path.components) }
        guard let resolutions = await store.resolveChangePaths(tracker.batchComponents) else {
            return .finished
        }
        for ((_, path), resolution) in zip(tracker.batchPaths, resolutions) {
            if let cause = tracker.apply(
                path: path,
                kinds: tracker.batchKinds[path] ?? [],
                resolution: resolution,
                restat: restat(path)
            ) {
                return .stale(cause)
            }
        }
        return tracker.finishBatch().map { .stale($0) } ?? .unchanged
    }
}

/// Cumulative work of the size-relevant rule for one retained scan.
package struct SnapshotChangeStatistics: Hashable, Sendable {
    package var batches = 0
    package var notices = 0
    package var trackedPaths = 0
    package var judgingNanoseconds: UInt64 = 0

    package init() {}
}

final class SnapshotChangeCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var current = SnapshotChangeStatistics()

    var value: SnapshotChangeStatistics { lock.withLock { current } }

    func record(notices: Int, trackedPaths: Int, nanoseconds: UInt64) {
        lock.withLock {
            current.batches += 1
            current.notices += notices
            current.trackedPaths = trackedPaths
            current.judgingNanoseconds &+= nanoseconds
        }
    }
}
