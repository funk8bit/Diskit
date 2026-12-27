import DiskitLocalization

public enum LinkPolicy: Hashable, Sendable {
    case doNotFollow
    case followWithinRoot
}

public enum MountPolicy: Hashable, Sendable {
    case stayInRootScope
    case crossMountedVolumes
}

public struct MetadataRequest: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let logicalSize = Self(rawValue: 1 << 0)
    public static let dates = Self(rawValue: 1 << 1)
}

public struct ProgressPolicy: Hashable, Sendable {
    public let emitsChangeNotices: Bool
    public let minimumInterval: Duration
    public let maximumInterval: Duration
    public let changeThreshold: Int

    public init(
        emitsChangeNotices: Bool = true,
        minimumInterval: Duration = .milliseconds(100),
        maximumInterval: Duration = .milliseconds(200),
        changeThreshold: Int = 256
    ) {
        self.emitsChangeNotices = emitsChangeNotices
        self.minimumInterval = max(.milliseconds(20), min(minimumInterval, .seconds(1)))
        self.maximumInterval = max(self.minimumInterval, min(maximumInterval, .seconds(2)))
        self.changeThreshold = max(1, min(changeThreshold, 65_536))
    }
}

public enum ScanMetric: Hashable, Sendable {
    case allocatedBytes
    case providerReportedBytes
}

public enum ScanMediaClass: Hashable, Sendable {
    case localSolidState
    case localUnknown
    case nonLocal

    var defaultConcurrency: Int {
        switch self {
        case .localSolidState: 8
        case .localUnknown: 4
        case .nonLocal: 2
        }
    }
}

public enum EntryIssue: Hashable, Sendable {
    case permissionDenied
    case vanishedOrReplaced
    case unsupportedMetadata
    case mountBoundary
    case externalSymbolicLink
    case cycleOrReference
    case providerSizeOmitted
    case materializationRequired
    case arithmeticOverflow
    case unexpectedTraversalFailure
    case recoverableIO(code: Int32)
    /// The provider's connection (a network share's) was lost, so the item
    /// and anything below it went unread.
    case connectionLost
}

public enum ScanIssueCategory: Int, CaseIterable, Hashable, Sendable {
    case permissionDenied
    case vanishedOrReplaced
    case unsupportedMetadata
    case mountBoundary
    case externalSymbolicLink
    case cycleOrReference
    case providerSizeOmitted
    case materializationRequired
    case arithmeticOverflow
    case unexpectedTraversalFailure
    case recoverableIO
    case connectionLost

    public var isAccessRelated: Bool { self == .permissionDenied }
}

public struct ScanIssueCount: Hashable, Sendable {
    public let category: ScanIssueCategory
    public let count: UInt64

    public init(category: ScanIssueCategory, count: UInt64) {
        self.category = category
        self.count = count
    }
}

public extension EntryIssue {
    var category: ScanIssueCategory {
        switch self {
        case .permissionDenied: .permissionDenied
        case .vanishedOrReplaced: .vanishedOrReplaced
        case .unsupportedMetadata: .unsupportedMetadata
        case .mountBoundary: .mountBoundary
        case .externalSymbolicLink: .externalSymbolicLink
        case .cycleOrReference: .cycleOrReference
        case .providerSizeOmitted: .providerSizeOmitted
        case .materializationRequired: .materializationRequired
        case .arithmeticOverflow: .arithmeticOverflow
        case .unexpectedTraversalFailure: .unexpectedTraversalFailure
        case .recoverableIO: .recoverableIO
        case .connectionLost: .connectionLost
        }
    }
}

public enum ScanStartError: Error, Equatable, Sendable {
    case invalidOrExpiredRootToken
    case unsupportedRootKind
    case authorizationFailure
    case unavailableRoot
    /// The root could not be opened; `detail` is the system's own error.
    case unavailableRootDetail(ProductMessage)
    case unsupportedMetricSource
    case scanAlreadyActive
    case replacementRequired
    case replacementMismatch
}

public enum ScanFatalError: Error, Equatable, Sendable {
    case rootLost
    case adapterInvariant
    case corruptInternalState
    case unrecoverableRootIO
}

extension ScanStartError: ProductMessageError {
    public var productMessage: ProductMessage {
        switch self {
        case .invalidOrExpiredRootToken: ProductMessage(.scan_error_root_token)
        case .unsupportedRootKind: ProductMessage(.scan_error_unsupported_root)
        case .authorizationFailure: ProductMessage(.scan_error_access_denied)
        case .unavailableRoot: ProductMessage(.scan_error_root_unavailable)
        case let .unavailableRootDetail(detail):
            ProductMessage(.scan_error_root_unavailable_detail, messages: ["detail": detail])
        case .unsupportedMetricSource: ProductMessage(.scan_error_metric_unavailable)
        case .scanAlreadyActive: ProductMessage(.scan_error_already_active)
        case .replacementRequired, .replacementMismatch: ProductMessage(.scan_error_replacement)
        }
    }
}

extension ScanFatalError: ProductMessageError {
    public var productMessage: ProductMessage {
        switch self {
        case .rootLost: ProductMessage(.scan_error_root_lost)
        case .unrecoverableRootIO: ProductMessage(.scan_error_root_unreadable)
        case .adapterInvariant, .corruptInternalState: ProductMessage(.error_internal, arguments: ["code": String(describing: self)])
        }
    }
}

public struct ScanRootToken: Sendable {
    private let consumeValue: @Sendable (ScanMetric?) async throws -> ResolvedScanRoot

    public init(consume: @escaping @Sendable () async throws -> ResolvedScanRoot) {
        consumeValue = { _ in try await consume() }
    }

    /// A root whose adapter chooses between metrics by the folder itself.
    /// `consume` takes the metric to use instead: that of the result a folder
    /// is rescanned for. Nil lets the adapter choose.
    package init(consumeInMetric consume: @escaping @Sendable (ScanMetric?) async throws -> ResolvedScanRoot) {
        consumeValue = consume
    }

    func consume(in metric: ScanMetric? = nil) async throws -> ResolvedScanRoot {
        try await consumeValue(metric)
    }
}

public struct ScanRequest: Sendable {
    public let root: ScanRootToken
    public let linkPolicy: LinkPolicy
    public let mountPolicy: MountPolicy
    public let metadata: MetadataRequest
    public let progress: ProgressPolicy
    public let maximumConcurrentDirectories: Int?
    /// Whether the scan measures the durations its `ScanStageTimings` report
    /// (listing, store insertion, event delivery, terminal reconciliation and
    /// cancellation drain) and its terminal event's `elapsed`. A scan that
    /// doesn't reads no clock and makes no hop for them, and reports them as
    /// zero and its drain as nil; its counts are the same either way. On by
    /// default, which keeps the stages of callers that show them, the Windows
    /// MFT path's included; a caller that shows none turns it off.
    public let measuresStageTimings: Bool

    public init(
        root: ScanRootToken,
        linkPolicy: LinkPolicy = .doNotFollow,
        mountPolicy: MountPolicy = .stayInRootScope,
        metadata: MetadataRequest = [],
        progress: ProgressPolicy = ProgressPolicy(),
        maximumConcurrentDirectories: Int? = nil,
        measuresStageTimings: Bool = true
    ) {
        self.root = root
        self.linkPolicy = linkPolicy
        self.mountPolicy = mountPolicy
        self.metadata = metadata
        self.progress = progress
        self.maximumConcurrentDirectories = maximumConcurrentDirectories.map {
            max(1, min($0, 12))
        }
        self.measuresStageTimings = measuresStageTimings
    }
}

public struct TraversalDirectory: Sendable {
    /// One closure either way, so neither form makes a closure per folder
    /// to wrap the other.
    private enum Body: Sendable {
        case whole(@Sendable (LinkPolicy, MountPolicy) async throws -> TraversalEnumeration)
        case blocks(@Sendable (LinkPolicy, MountPolicy, TraversalBlocks) async throws -> TraversalEnumeration)
    }

    private let body: Body

    /// A folder listed whole: its enumeration is its one block.
    public init(
        enumerate: @escaping @Sendable (LinkPolicy, MountPolicy) async throws
            -> TraversalEnumeration
    ) {
        body = .whole(enumerate)
    }

    private init(body: Body) { self.body = body }

    /// A folder whose listing may send blocks of its entries to its
    /// `TraversalBlocks` before it ends; its enumeration is the folder's
    /// last block. A factory, so a trailing closure given to
    /// `TraversalDirectory { }` still means the whole listing.
    public static func listedInBlocks(
        _ enumerate: @escaping @Sendable (LinkPolicy, MountPolicy, TraversalBlocks) async throws
            -> TraversalEnumeration
    ) -> TraversalDirectory {
        TraversalDirectory(body: .blocks(enumerate))
    }

    func enumerate(
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        blocks: TraversalBlocks
    ) async throws -> TraversalEnumeration {
        switch body {
        case let .whole(enumerate): try await enumerate(linkPolicy, mountPolicy)
        case let .blocks(enumerate): try await enumerate(linkPolicy, mountPolicy, blocks)
        }
    }

    /// The whole listing, its blocks gathered into one enumeration in
    /// order, for a caller outside a scan.
    func enumerate(
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy
    ) async throws -> TraversalEnumeration {
        let gathered = GatheredTraversalBlocks()
        let last = try await enumerate(
            linkPolicy: linkPolicy,
            mountPolicy: mountPolicy,
            blocks: TraversalBlocks(receiver: gathered, node: NodeID(rawValue: 0))
        )
        let earlier = gathered.taken()
        guard !earlier.isEmpty else { return last }
        return TraversalEnumeration(
            entries: earlier + last.entries,
            issues: last.issues,
            stageTimings: last.stageTimings,
            measuredBytes: last.measuredBytes
        )
    }
}

/// Takes a folder's blocks for its scan.
protocol TraversalBlockReceiver: AnyObject, Sendable {
    func receive(_ block: TraversalEnumeration, of node: NodeID)
    /// Hands `part` to an idle worker, or returns false.
    func receive(part: @escaping @Sendable () -> TraversalEnumeration, of node: NodeID) -> Bool
}

/// Where a folder listed in blocks sends each full block of its entries
/// while its listing goes on, in listing order: the scan inserts each block
/// as it comes, so a wide folder's entries are counted and inserted while it
/// is still listed, rather than all at once at its end. A block
/// carries entries only; the folder's issues, stage timings and measured
/// bytes come with the listing's own result, its last block. Holds a
/// reference and an id, so passing it allocates nothing.
public struct TraversalBlocks: Sendable {
    let receiver: any TraversalBlockReceiver
    let node: NodeID

    /// Sends one block of the folder's entries, ahead of the listing's end.
    public func deliver(_ block: TraversalEnumeration) {
        receiver.receive(block, of: node)
    }

    /// Offers the next block as `part`, which makes its entries, for an
    /// idle worker to run while the listing goes on, as dfdu's chunk tasks
    /// stat a wide folder's blocks. The scan takes the made block
    /// in its place in listing order, and the folder completes only after
    /// its last part. Returns false, leaving `part` unrun, when no worker is
    /// idle; the listing then makes that block itself and delivers it. Since
    /// each part runs on its own worker, a folder never has as many parts
    /// outstanding as the scan has workers.
    public func deliver(part: @escaping @Sendable () -> TraversalEnumeration) -> Bool {
        receiver.receive(part: part, of: node)
    }
}

public struct TraversalEnumerationFailure: Error, Hashable, Sendable {
    public let issue: EntryIssue

    public init(issue: EntryIssue) { self.issue = issue }
}

/// `traversalIdentity` identifies the directory reached by `directory` and is
/// deliberately separate from the node's allocation `storageIdentity`. This
/// lets a followed symbolic link retain its own kind and allocated bytes while
/// cycle detection applies to the target directory.
public struct TraversalEntry: Sendable {
    public let record: DiscoveredEntry
    public let issues: [EntryIssue]
    public let directory: TraversalDirectory?
    public let traversalIdentity: StorageIdentity?

    public init(
        record: DiscoveredEntry,
        issues: [EntryIssue] = [],
        directory: TraversalDirectory? = nil,
        traversalIdentity: StorageIdentity? = nil
    ) {
        self.record = record
        self.issues = issues
        self.directory = directory
        self.traversalIdentity = traversalIdentity
    }
}

/// Aggregate adapter work for one directory. Keeping only totals avoids
/// retaining per-entry timing samples for very large scans.
public struct TraversalStageTimings: Hashable, Sendable {
    public let directoryEnumeration: Duration
    public let adapterMetadata: Duration

    public init(
        directoryEnumeration: Duration,
        adapterMetadata: Duration
    ) {
        self.directoryEnumeration = max(.zero, directoryEnumeration)
        self.adapterMetadata = max(.zero, adapterMetadata)
    }
}

/// The most entries a pooled listing, or an adapter's pooled pending
/// entries, keep storage for between folders: dfdu's block size.
/// A wider folder's storage is given up
/// once it is emptied, so a wide folder allocates as it did before pooling
/// and no pooled buffer keeps the widest folder's size for the adapter's
/// life.
package let pooledEntryLimit = 4_096

/// Where a lent `TraversalListing` goes back: the adapter's pool that lent
/// it.
package protocol TraversalListingPool: AnyObject, Sendable {
    /// Takes back an emptied listing, for a later folder.
    func checkIn(_ listing: TraversalListing)
}

/// One folder's entries and the packed names they share, which an adapter's
/// pool lends with the folder's enumeration instead of a new exactly sized
/// array and names buffer per folder. The scanner reads the
/// entries until the store has copied the folder's children, names into its
/// arena, then returns the listing; nothing keeps an entry or its name past
/// that. A listing dropped instead, on cancellation or a failed insertion, is
/// simply released: it holds no descriptor or other resource, and its pool
/// makes another when it next needs one.
package final class TraversalListing: @unchecked Sendable {
    private var names = PackedNameScratch()
    package private(set) var entries: [TraversalEntry] = []
    /// The pool it was lent from, held only while lent, so a pooled listing
    /// and its pool make no cycle.
    private var pool: (any TraversalListingPool)?

    package init() {}

    /// Lends this listing from `pool` with a folder's names, taken from the
    /// adapter's scratch `folderNames` in exchange for this listing's emptied
    /// buffer, which the scratch fills with a later folder's names. Returns
    /// the names, for the folder's entries to share.
    package func lend(
        from pool: any TraversalListingPool,
        names folderNames: inout PackedNameScratch
    ) -> [UInt8] {
        self.pool = pool
        swap(&names, &folderNames)
        return names.buffer
    }

    /// Makes room for a folder's `count` entries at once, as the exactly
    /// sized array before pooling did, rather than growing by doubling.
    /// simplified: exact, so a listing reallocates whenever a folder is wider
    /// than any it has held since its storage was last given up; a run of
    /// ever wider folders reallocates for each. Upgrade path: reserve
    /// geometrically, at most `pooledEntryLimit`.
    package func reserveCapacity(_ count: Int) { entries.reserveCapacity(count) }

    package func append(_ entry: TraversalEntry) { entries.append(entry) }

    /// Empties the listing, keeping both capacities, and gives it back to its
    /// pool. The entries go first: they share the names buffer, which is then
    /// unique again, so emptying it keeps it in place. A listing that held
    /// more than `pooledEntryLimit` entries gives up both buffers instead.
    package func returnToPool() {
        let keeps = entries.count <= pooledEntryLimit
        entries.removeAll(keepingCapacity: keeps)
        names.removeAll(keepingCapacity: keeps)
        pool.take()?.checkIn(self)
    }
}

public struct TraversalEnumeration: Sendable {
    /// The folder's entries: those of the lent `listing`, or held here.
    public var entries: [TraversalEntry] { listing?.entries ?? heldEntries }
    public let issues: [EntryIssue]
    public let stageTimings: TraversalStageTimings?
    /// The listed folder's own bytes, measured on the handle that lists it,
    /// in place of the value its entry was reported with; nil keeps that
    /// value. An NTFS folder's index allocation is known only once the
    /// folder is open.
    public let measuredBytes: UInt64?
    private let heldEntries: [TraversalEntry]
    /// The adapter's pooled listing, lent with this enumeration.
    /// The scanner returns it once the store has copied the children.
    package let listing: TraversalListing?

    public init(
        entries: [TraversalEntry],
        issues: [EntryIssue] = [],
        stageTimings: TraversalStageTimings? = nil,
        measuredBytes: UInt64? = nil
    ) {
        heldEntries = entries
        listing = nil
        self.issues = issues
        self.stageTimings = stageTimings
        self.measuredBytes = measuredBytes
    }

    /// The entries of a lent `listing`; none when it is nil.
    package init(
        lending listing: TraversalListing?,
        issues: [EntryIssue],
        stageTimings: TraversalStageTimings?
    ) {
        heldEntries = []
        self.listing = listing
        self.issues = issues
        self.stageTimings = stageTimings
        measuredBytes = nil
    }
}

public struct VolumeStatistics: Hashable, Sendable {
    public let identity: [UInt8]
    public let capacityBytes: UInt64
    public let usedBytes: UInt64

    public init(identity: [UInt8], capacityBytes: UInt64, usedBytes: UInt64) {
        self.identity = identity
        self.capacityBytes = capacityBytes
        self.usedBytes = usedBytes
    }
}

public struct VolumeReconciliationSource: Sendable {
    public let initial: VolumeStatistics
    private let sampleValue: @Sendable () async -> VolumeStatistics?

    public init(
        initial: VolumeStatistics,
        sample: @escaping @Sendable () async -> VolumeStatistics?
    ) {
        self.initial = initial
        sampleValue = sample
    }

    func completionSample() async -> VolumeStatistics? { await sampleValue() }
}

public enum SnapshotInvalidationActivation: Sendable {
    case scanCompletion
    case resultPresentation
}

private final class SnapshotInvalidationLifetimeBox<Value: Sendable>:
    @unchecked Sendable
{
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

public struct SnapshotInvalidationSource: Sendable {
    enum Events: Sendable {
        /// Each element means "something changed"; the first one invalidates.
        case signals(AsyncStream<Void>)
        /// Located notices, judged by the size-relevant rule. A source must not
        /// drop notices silently; it reports a loss as an overflow.
        case notices(AsyncStream<[SnapshotChangeNotice]>)
    }

    let events: Events
    let activation: SnapshotInvalidationActivation
    let coverage: SnapshotChangeCoverage
    private let restatValue: @Sendable (SnapshotChangePath) -> SnapshotRestat
    private let lifetimeValue: any Sendable
    private let beginMonitoringValue: @Sendable () -> Void

    /// A source whose every event invalidates the completed snapshot.
    public init<Lifetime: Sendable>(
        events: AsyncStream<Void>,
        retaining lifetime: Lifetime,
        activation: SnapshotInvalidationActivation = .scanCompletion,
        beginMonitoring: @escaping @Sendable () -> Void = {}
    ) {
        self.events = .signals(events)
        self.activation = activation
        coverage = SnapshotChangeCoverage(newDirectories: false)
        restatValue = { _ in .failed }
        lifetimeValue = SnapshotInvalidationLifetimeBox(lifetime)
        beginMonitoringValue = beginMonitoring
    }

    /// A source whose notices invalidate only when a changed entry could alter
    /// a presented size visibly. `restat` measures one path as the scan did;
    /// it runs off the service actor and may block briefly.
    public init<Lifetime: Sendable>(
        notices: AsyncStream<[SnapshotChangeNotice]>,
        retaining lifetime: Lifetime,
        coverage: SnapshotChangeCoverage,
        activation: SnapshotInvalidationActivation = .scanCompletion,
        restat: @escaping @Sendable (SnapshotChangePath) -> SnapshotRestat,
        beginMonitoring: @escaping @Sendable () -> Void = {}
    ) {
        events = .notices(notices)
        self.activation = activation
        self.coverage = coverage
        restatValue = restat
        lifetimeValue = SnapshotInvalidationLifetimeBox(lifetime)
        beginMonitoringValue = beginMonitoring
    }

    func beginMonitoring() { beginMonitoringValue() }
    func restat(_ path: SnapshotChangePath) -> SnapshotRestat { restatValue(path) }
    func retainLifetime() { withExtendedLifetime(lifetimeValue) {} }
}

public struct AdapterInspectionTarget: Sendable {
    private let validateValue: @Sendable () async throws -> Void

    public init(validate: @escaping @Sendable () async throws -> Void) {
        validateValue = validate
    }

    func validate() async throws { try await validateValue() }
}

public struct InspectionResolver: Sendable {
    private let resolveValue: @Sendable (
        [[UInt8]], AdapterInspectionIdentity
    ) async throws -> AdapterInspectionTarget

    public init(
        resolve: @escaping @Sendable (
            [[UInt8]], AdapterInspectionIdentity
        ) async throws -> AdapterInspectionTarget
    ) {
        resolveValue = resolve
    }

    func resolve(
        path: [[UInt8]],
        identity: AdapterInspectionIdentity
    ) async throws -> AdapterInspectionTarget {
        try await resolveValue(path, identity)
    }
}

/// Package-internal input for adapters that already own a complete,
/// validated namespace graph. The scanner still owns arena construction,
/// accounting, lifecycle, queries, and terminal event behavior.
package struct ScannerTreeImportNode: Sendable {
    package let parent: UInt32
    package let entry: DiscoveredEntry
    package let reasons: IncompletenessReasons
    package let issues: [EntryIssue]

    package init(
        parent: UInt32,
        entry: DiscoveredEntry,
        issues: [EntryIssue] = []
    ) {
        self.parent = parent
        self.entry = entry
        self.issues = issues
        var reasons: IncompletenessReasons = []
        if !issues.isEmpty { reasons.insert(.unknownDescendants) }
        if issues.contains(.arithmeticOverflow) {
            reasons.insert(.arithmeticOverflow)
        }
        if issues.contains(.providerSizeOmitted) {
            reasons.insert(.unknownBytes)
        }
        self.reasons = reasons
    }
}

package struct ScannerTreeImport: Sendable {
    package let nodes: [ScannerTreeImportNode]
    package let traversedContainerCount: UInt64
    package let issueCount: UInt64
    package let issueCounts: [ScanIssueCount]
    package let warnings: [EntryIssue]

    package init(
        nodes: [ScannerTreeImportNode],
        traversedContainerCount: UInt64,
        issueCount: UInt64,
        issueCounts: [ScanIssueCount],
        warnings: [EntryIssue]
    ) {
        self.nodes = nodes
        self.traversedContainerCount = traversedContainerCount
        self.issueCount = issueCount
        self.issueCounts = issueCounts
        self.warnings = warnings
    }
}

package struct ScannerTreeImportSource: Sendable {
    private let loadValue: @Sendable (
        LinkPolicy,
        MountPolicy
    ) async throws -> ScannerTreeImport?

    package init(
        load: @escaping @Sendable (
            LinkPolicy,
            MountPolicy
        ) async throws -> ScannerTreeImport?
    ) {
        loadValue = load
    }

    package func load(
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy
    ) async throws -> ScannerTreeImport? {
        try await loadValue(linkPolicy, mountPolicy)
    }
}

public struct ResolvedScanRoot: Sendable {
    public let record: DiscoveredEntry
    public let directory: TraversalDirectory
    public let metric: ScanMetric
    public let mediaClass: ScanMediaClass
    /// The adapter's own default for `ScanRequest.maximumConcurrentDirectories`
    /// on this root, when its platform measured one; nil takes the media
    /// class's default.
    public let defaultConcurrentDirectories: Int?
    public let reconciliation: VolumeReconciliationSource?
    public let invalidation: SnapshotInvalidationSource?
    public let inspection: InspectionResolver?
    public let traversalIdentity: StorageIdentity?
    package let treeImportSource: ScannerTreeImportSource?
    /// Whether the scanner times this root's listings, for a scan that
    /// measures its stages: set by the macOS and Linux adapters, whose
    /// listings report only the metadata time they split out, with a zero
    /// enumeration time. Any other adapter's listing reports its own timings,
    /// or none, and the scanner reads no clock around it. Either way a
    /// listing is timed once.
    package var scannerTimesListings = false

    public init(
        record: DiscoveredEntry,
        directory: TraversalDirectory,
        metric: ScanMetric,
        mediaClass: ScanMediaClass,
        defaultConcurrentDirectories: Int? = nil,
        reconciliation: VolumeReconciliationSource? = nil,
        invalidation: SnapshotInvalidationSource? = nil,
        inspection: InspectionResolver? = nil,
        traversalIdentity: StorageIdentity? = nil
    ) {
        self.record = record
        self.directory = directory
        self.metric = metric
        self.mediaClass = mediaClass
        self.defaultConcurrentDirectories = defaultConcurrentDirectories.map {
            max(1, min($0, 12))
        }
        self.reconciliation = reconciliation
        self.invalidation = invalidation
        self.inspection = inspection
        self.traversalIdentity = traversalIdentity
        treeImportSource = nil
    }

    package init(
        record: DiscoveredEntry,
        directory: TraversalDirectory,
        metric: ScanMetric,
        mediaClass: ScanMediaClass,
        reconciliation: VolumeReconciliationSource? = nil,
        invalidation: SnapshotInvalidationSource? = nil,
        inspection: InspectionResolver? = nil,
        traversalIdentity: StorageIdentity? = nil,
        treeImportSource: ScannerTreeImportSource
    ) {
        self.record = record
        self.directory = directory
        self.metric = metric
        self.mediaClass = mediaClass
        defaultConcurrentDirectories = nil
        self.reconciliation = reconciliation
        self.invalidation = invalidation
        self.inspection = inspection
        self.traversalIdentity = traversalIdentity
        self.treeImportSource = treeImportSource
    }
}

public struct ScanProgress: Hashable, Sendable {
    public let discoveredNodes: UInt64
    public let completedContainers: UInt64
    public let pendingContainers: UInt64
    public let knownBytes: UInt64
    public let issueCount: UInt64
    public let issueCounts: [ScanIssueCount]

    public init(
        discoveredNodes: UInt64,
        completedContainers: UInt64,
        pendingContainers: UInt64,
        knownBytes: UInt64,
        issueCount: UInt64,
        issueCounts: [ScanIssueCount] = []
    ) {
        self.discoveredNodes = discoveredNodes
        self.completedContainers = completedContainers
        self.pendingContainers = pendingContainers
        self.knownBytes = knownBytes
        self.issueCount = issueCount
        self.issueCounts = issueCounts
    }
}

public struct ScanStarted: Hashable, Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let metric: ScanMetric
    public let progress: ScanProgress
}

public struct ScanChangeNotice: Hashable, Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let progress: ScanProgress
}

/// Bounded scan-pipeline totals captured before terminal event publication.
/// Presentation projection/mapping/publication are measured independently by
/// the presentation query boundary because they occur after scan completion.
public struct ScanStageTimings: Hashable, Sendable {
    public let directoryEnumeration: Duration
    public let adapterMetadata: Duration
    public let storeInsertion: Duration
    public let eventDelivery: Duration
    public let terminalReconciliation: Duration
    public let cancellationDrain: Duration?
    public let enumeratedDirectories: UInt64
    public let insertedNodes: UInt64
    public let deliveredEventsBeforeTerminal: UInt64
    package let replayAttribution: ScannerReplayAttribution

    public init(
        directoryEnumeration: Duration,
        adapterMetadata: Duration,
        storeInsertion: Duration,
        eventDelivery: Duration,
        terminalReconciliation: Duration,
        cancellationDrain: Duration?,
        enumeratedDirectories: UInt64,
        insertedNodes: UInt64,
        deliveredEventsBeforeTerminal: UInt64
    ) {
        self.directoryEnumeration = max(.zero, directoryEnumeration)
        self.adapterMetadata = max(.zero, adapterMetadata)
        self.storeInsertion = max(.zero, storeInsertion)
        self.eventDelivery = max(.zero, eventDelivery)
        self.terminalReconciliation = max(.zero, terminalReconciliation)
        self.cancellationDrain = cancellationDrain.map { max(.zero, $0) }
        self.enumeratedDirectories = enumeratedDirectories
        self.insertedNodes = insertedNodes
        self.deliveredEventsBeforeTerminal = deliveredEventsBeforeTerminal
        replayAttribution = ScannerReplayAttribution()
    }

    package init(
        directoryEnumeration: Duration,
        adapterMetadata: Duration,
        storeInsertion: Duration,
        eventDelivery: Duration,
        terminalReconciliation: Duration,
        cancellationDrain: Duration?,
        enumeratedDirectories: UInt64,
        insertedNodes: UInt64,
        deliveredEventsBeforeTerminal: UInt64,
        replayAttribution: ScannerReplayAttribution
    ) {
        self.directoryEnumeration = max(.zero, directoryEnumeration)
        self.adapterMetadata = max(.zero, adapterMetadata)
        self.storeInsertion = max(.zero, storeInsertion)
        self.eventDelivery = max(.zero, eventDelivery)
        self.terminalReconciliation = max(.zero, terminalReconciliation)
        self.cancellationDrain = cancellationDrain.map { max(.zero, $0) }
        self.enumeratedDirectories = enumeratedDirectories
        self.insertedNodes = insertedNodes
        self.deliveredEventsBeforeTerminal = deliveredEventsBeforeTerminal
        self.replayAttribution = replayAttribution
    }
}

package struct ScannerReplayAttribution: Hashable, Sendable {
    package var insertionBatchCount: UInt64 = 0
    package var emptyInsertionBatchCount: UInt64 = 0
    package var maximumInsertionBatchSize: UInt64 = 0
    package var progressNoteCount: UInt64 = 0
    package var progressChangeCount: UInt64 = 0
    package var progressEmissionCount: UInt64 = 0
    package var coalescedProgressEmissionCount: UInt64 = 0
    package var maximumAdaptiveProgressThreshold: UInt64 = 0
    /// Calls the scan's runner and change emitter made to its tree store, each
    /// an actor hop.
    package var storeCallCount: UInt64 = 0

    package init() {}
}

public struct ScanFinished: Hashable, Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let progress: ScanProgress
    public let warnings: [EntryIssue]
    /// The scan's duration; zero for a scan that doesn't measure its stages
    /// (`ScanRequest.measuresStageTimings`).
    public let elapsed: Duration
    public let completeness: AggregateCompleteness
    public let stageTimings: ScanStageTimings
}

public struct ScanCancelled: Hashable, Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let reason: CancellationReason
    public let progress: ScanProgress
    public let warnings: [EntryIssue]
    /// The scan's duration; zero for a scan that doesn't measure its stages
    /// (`ScanRequest.measuresStageTimings`).
    public let elapsed: Duration
    public let completeness: AggregateCompleteness
    public let stageTimings: ScanStageTimings
}

public struct ScanFailed: Hashable, Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let error: ScanFatalError
    public let progress: ScanProgress
    public let warnings: [EntryIssue]
    /// The scan's duration; zero for a scan that doesn't measure its stages
    /// (`ScanRequest.measuresStageTimings`).
    public let elapsed: Duration
    public let completeness: AggregateCompleteness
    public let stageTimings: ScanStageTimings
}

public struct ScanInvalidation: Hashable, Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let cause: SnapshotStaleCause

    public init(
        scan: ScanID,
        revision: Revision,
        cause: SnapshotStaleCause = .unlocatedChange(.unspecified)
    ) {
        self.scan = scan
        self.revision = revision
        self.cause = cause
    }
}

public enum ScanEvent: Hashable, Sendable {
    case started(ScanStarted)
    case changed(ScanChangeNotice)
    case finished(ScanFinished)
    case cancelled(ScanCancelled)
    case failed(ScanFailed)
    case snapshotInvalidated(ScanInvalidation)
}

public struct ScanEventStream: AsyncSequence, Sendable {
    public typealias Element = ScanEvent

    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let channel: ScanEventChannel

        public mutating func next() async -> ScanEvent? {
            await channel.next()
        }
    }

    fileprivate let channel: ScanEventChannel

    init(channel: ScanEventChannel) {
        self.channel = channel
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(channel: channel)
    }
}

public struct ScanHandle: Sendable {
    public let initialVolumeStatistics: VolumeStatistics?
    public let id: ScanID
    public let events: ScanEventStream
}

actor ScanEventChannel {
    private var buffered: [ScanEvent] = []
    private var waiter: CheckedContinuation<ScanEvent?, Never>?
    private var finished = false
    /// The service retains a scan, so can invalidate it, before publishing
    /// its terminal; such an invalidation is held here until that terminal.
    private var heldInvalidations: [ScanEvent] = []
    private var terminalSent = false

    /// Returns true when an older changed notice was coalesced.
    func send(_ event: ScanEvent) -> Bool {
        guard !finished else { return false }
        if case .snapshotInvalidated = event, !terminalSent {
            heldInvalidations.append(event)
            return false
        }
        defer {
            // Runs after the terminal is handed over or buffered below.
            if event.isTraversalTerminal {
                terminalSent = true
                buffered.append(contentsOf: heldInvalidations)
                heldInvalidations.removeAll()
            }
        }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: event)
            return false
        }
        // Only the trailing run of changed notices coalesces: keep its first
        // and latest. Any other event bounds the run, so nothing is reordered
        // around a terminal event or an invalidation.
        let last = buffered.count - 1
        if event.isCoalescibleNotice, last >= 1,
           buffered[last].isCoalescibleNotice,
           buffered[last - 1].isCoalescibleNotice {
            buffered[last] = event
            return true
        }
        buffered.append(event)
        return false
    }

    func close() {
        finished = true
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: nil)
        }
    }

    /// Returns nil when the consuming task is cancelled, so a consumer that
    /// stops listening is not held by a scan that may never send again.
    func next() async -> ScanEvent? {
        if !buffered.isEmpty { return buffered.removeFirst() }
        if finished { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // The handler may already have run; it found no waiter.
                guard !Task.isCancelled else { return continuation.resume(returning: nil) }
                precondition(waiter == nil, "ScanEventStream supports one consumer")
                waiter = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter() }
        }
    }

    private func cancelWaiter() {
        guard let waiter else { return }
        self.waiter = nil
        waiter.resume(returning: nil)
    }
}


private extension ScanEvent {
    var isCoalescibleNotice: Bool {
        switch self {
        case .changed: true
        case .started, .finished, .cancelled, .failed, .snapshotInvalidated: false
        }
    }

    var isTraversalTerminal: Bool {
        switch self {
        case .finished, .cancelled, .failed: true
        case .started, .changed, .snapshotInvalidated: false
        }
    }
}
