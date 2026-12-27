import CDiskitWindows
import Dispatch
import DiskitLocalization
import DiskitScanner
import Synchronization
import WinSDK

/// Namespace for the native Windows filesystem adapter.
public enum DiskitWindowsAdapterModule {}

public enum WindowsAdapterError: Error, Equatable, Sendable {
    case invalidRoot
    case unsupportedRootKind
    case authorizationDenied
    case rootUnavailable
    case unsupportedMetricSource
    case rootReplaced
    case adapterInvariant
    case io(operation: String, code: Int32)
}

/// People read the scanner's text for the same failure, or the system's text
/// for an I/O code; the operation name stays in the Swift description only.
extension WindowsAdapterError: ProductMessageError {
    public var productMessage: ProductMessage {
        switch self {
        case .invalidRoot: ScanStartError.invalidOrExpiredRootToken.productMessage
        case .unsupportedRootKind: ScanStartError.unsupportedRootKind.productMessage
        case .authorizationDenied: ScanStartError.authorizationFailure.productMessage
        case .rootUnavailable: ScanStartError.unavailableRoot.productMessage
        case .unsupportedMetricSource: ScanStartError.unsupportedMetricSource.productMessage
        case .rootReplaced: ScanFatalError.rootLost.productMessage
        case .adapterInvariant: ScanFatalError.adapterInvariant.productMessage
        case let .io(_, code): WindowsSystemError(code: DWORD(bitPattern: code)).productMessage
        }
    }
}

let fileDirectoryFile: ULONG = 0x0000_0001
let fileNonDirectoryFile: ULONG = 0x0000_0040
let fileSynchronousIONonalert: ULONG = 0x0000_0020
let fileOpenReparsePoint: ULONG = 0x0020_0000
let fileOpenForBackupIntent: ULONG = 0x0000_4000

private enum WindowsRelativeOpenPurpose {
    case entry
    case reparseFollow
    case folderReopen
    case other
}

/// What a link's reparse data allows a follow to do.
private enum WindowsLinkTarget {
    case unreadable
    case refused
    case permitted(WindowsReparseTarget.Target)
}

/// A link met while following names a target off local storage.
private struct WindowsReparseRefused: Error {}

/// For tests: stands in for the host in a link or mount-point entry's
/// classification and follow, so mount crossings and their failures run
/// without creating or changing host mounts.
struct WindowsReparseFollowSeam: Sendable {
    enum Step: Sendable {
        case readReparse
        /// The open that reaches the followed target, once every hop has
        /// passed its checks.
        case open
        case resolvePath
        case inspect
    }

    /// The Win32 error this entry's step reports; nil lets it succeed.
    var fault: @Sendable (WindowsRawComponent, Step) -> Int32? = { _, _ in nil }
    /// The volume this entry's followed target stands for: the target counts
    /// as the root of a volume with this filesystem name and drive type. Nil
    /// leaves the target as the host has it.
    var mountedVolume: @Sendable (WindowsRawComponent) -> (fileSystemName: String, driveType: UINT)? = { _ in nil }
    /// The reparse data a link of this name reports instead of its own, for
    /// an entry or a hop met while following; nil reads the host's.
    var reparseData: @Sendable (WindowsRawComponent) -> [UInt8]? = { _ in nil }
    /// The `GetDriveTypeW` result an uppercase drive letter reports instead
    /// of the host's; nil asks the host.
    var driveType: @Sendable (UInt16) -> UINT? = { _ in nil }
}

/// For tests: makes a scan root on a local folder read as an SMB share, so
/// the network scan and a lost connection run without a server.
struct WindowsNetworkSeam: Sendable {
    enum Step: Sendable {
        /// A directory's listing; the name is nil for the scan root.
        case enumerate
        /// An entry's open, before anything reads it.
        case open
    }

    /// The Win32 error this step reports; nil lets it run.
    var fault: @Sendable (WindowsRawComponent?, Step) -> Int32? = { _, _ in nil }
    /// Called before each entry's open, as a server would see it.
    var willOpen: @Sendable (WindowsRawComponent) -> Void = { _ in }
}

/// One network scan's connection: once any of its reads reports the share
/// lost, the rest of the scan reads nothing more from it, so a disconnected
/// share ends the scan instead of timing out once per remaining entry.
final class WindowsNetworkConnection: Sendable {
    private let lost = Atomic<Bool>(false)

    var isLost: Bool { lost.load(ordering: .relaxed) }

    /// The issue a failed read reports. A lost connection is reported as
    /// such, so people are told to reconnect and rescan, and stops further
    /// reads.
    func issue(for code: Int32) -> EntryIssue? {
        guard WindowsVolumeCapability.isNetworkLoss(code: code) else { return nil }
        lost.store(true, ordering: .relaxed)
        return .connectionLost
    }
}

final class WindowsHandleLease: @unchecked Sendable {
    let value: HANDLE
    /// Where a reopened folder's close is counted, with attribution on.
    private let closes: WindowsScannerAttribution?
    init(_ value: HANDLE, closes: WindowsScannerAttribution? = nil) {
        self.value = value
        self.closes = closes
    }
    deinit {
        guard let closes else {
            CloseHandle(value)
            return
        }
        var sample = WindowsScannerAttributionSnapshot()
        sample.folderHandleCloseCount = 1
        sample.clockReadCount = 2
        let startedAt = DispatchTime.now().uptimeNanoseconds
        CloseHandle(value)
        sample.folderHandleCloseNanoseconds = DispatchTime.now().uptimeNanoseconds - startedAt
        closes.record(sample)
    }
}

struct WindowsHandleMetadata: Sendable {
    let identity: WindowsFileIdentity
    let allocation: UInt64?
    let linkCount: UInt32
    let isDirectory: Bool
    let isDeletePending: Bool
}

private final class WindowsDirectoryHandle: @unchecked Sendable {
    /// Where the directory's handle comes from. A directory found during
    /// enumeration waits with no handle of its own: it keeps its parent's
    /// lease and its name, and opens (and revalidates its identity) only when
    /// its own enumeration starts. The root, followed links and mount points
    /// arrive already open.
    enum Source {
        case open(WindowsHandleLease)
        case deferred(parent: WindowsHandleLease, name: WindowsRawComponent)
    }

    let source: Source
    let identity: WindowsFileIdentity
    let containmentRoot: WindowsCanonicalPath
    let fileSystem: WindowsFileSystemKind
    /// The scan's record of what it followed, shared by all its directories.
    let lineage: WindowsFollowedLineage
    /// A network scan's connection, shared by all its directories; nil on a
    /// local volume.
    let connection: WindowsNetworkConnection?
    /// The scan's adapter, shared by all its directories.
    let scan: WindowsScanTraversal
    /// An NTFS folder whose entry took its allocation from its parent's
    /// listing, which gives a folder none: its reopen measures it.
    let measuresOnOpen: Bool

    init(
        source: Source,
        identity: WindowsFileIdentity,
        containmentRoot: WindowsCanonicalPath,
        fileSystem: WindowsFileSystemKind,
        lineage: WindowsFollowedLineage,
        connection: WindowsNetworkConnection?,
        scan: WindowsScanTraversal,
        measuresOnOpen: Bool = false
    ) {
        self.source = source
        self.identity = identity
        self.containmentRoot = containmentRoot
        self.fileSystem = fileSystem
        self.lineage = lineage
        self.connection = connection
        self.scan = scan
        self.measuresOnOpen = measuresOnOpen
    }

    convenience init(
        lease: WindowsHandleLease,
        identity: WindowsFileIdentity,
        containmentRoot: WindowsCanonicalPath,
        fileSystem: WindowsFileSystemKind,
        lineage: WindowsFollowedLineage,
        connection: WindowsNetworkConnection?,
        scan: WindowsScanTraversal
    ) {
        self.init(source: .open(lease), identity: identity, containmentRoot: containmentRoot,
                  fileSystem: fileSystem, lineage: lineage, connection: connection, scan: scan)
    }

    /// The open lease. Only an enumerating directory, which has opened its
    /// handle, is asked for it.
    var lease: WindowsHandleLease {
        guard case let .open(lease) = source else {
            preconditionFailure("a deferred directory was used before it was opened")
        }
        return lease
    }
}

/// A scan's adapter, held by each of its directories, so a folder's
/// `TraversalDirectory` closure captures only its handle: Swift uses a lone
/// class reference as a closure's context, so no context object is made for
/// each folder (as on macOS and Linux).
private final class WindowsScanTraversal: Sendable {
    let adapter: WindowsMetadataAdapter

    init(adapter: WindowsMetadataAdapter) {
        self.adapter = adapter
    }
}

private actor WindowsRootTokenUse {
    private var consumed = false

    func consume(_ operation: @Sendable () throws -> ResolvedScanRoot) throws -> ResolvedScanRoot {
        guard !consumed else { throw ScanStartError.invalidOrExpiredRootToken }
        consumed = true
        return try operation()
    }
}

/// The adapter's metadata permits. Release is synchronous, so a wide
/// folder's block inspected on another worker, which runs synchronously,
/// gives back the permit its listing took for it.
private final class WindowsMetadataPermitPool: Sendable {
    private struct State {
        var available: Int
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state: Mutex<State>

    init(limit: Int) {
        state = Mutex(State(available: max(1, limit)))
    }

    func acquire() async {
        let granted = state.withLock { state in
            guard state.available > 0 else { return false }
            state.available -= 1
            return true
        }
        if granted { return }
        await withCheckedContinuation { continuation in
            // Checked again under the lock: a permit may have come back.
            let granted = state.withLock { state in
                guard state.available > 0 else {
                    state.waiters.append(continuation)
                    return false
                }
                state.available -= 1
                return true
            }
            if granted { continuation.resume() }
        }
    }

    func release() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiters.isEmpty else {
                state.available += 1
                return nil
            }
            return state.waiters.removeFirst()
        }
        waiter?.resume()
    }
}

/// The next entry of a block for its lanes to take.
private final class WindowsSharedPosition: Sendable {
    private let next = Atomic<Int>(0)

    func take() -> Int { next.add(1, ordering: .relaxed).oldValue }
}

/// A folder's listing, read a block at a time: its query buffer,
/// whether the next query restarts the listing, and the records a query
/// returned past the last block's end, which start the next block.
private struct WindowsDirectoryReader {
    var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    var restarts = true
    var ended = false
    var carried: [WindowsDirectoryRecord] = []

    /// Whether the listing has no records left to read.
    var isFinished: Bool { ended && carried.isEmpty }
}

public struct WindowsMetadataAdapter: Sendable {
    private static let metadataPipelineMinimumEntryCount = 64

    private let beforeEntryOpen: (@Sendable (WindowsRawComponent) -> Void)?
    private let scannerAttribution: WindowsScannerAttribution?
    private let streamBufferStrategy: WindowsStreamBufferStrategy
    private let metadataPipelineStrategy: WindowsMetadataPipelineStrategy
    private let metadataPermitPool: WindowsMetadataPermitPool?
    private let mediaClassificationStrategy: WindowsMediaClassificationStrategy
    private let reparseFollowSeam: WindowsReparseFollowSeam?
    private let networkSeam: WindowsNetworkSeam?
    /// For tests: the by-name query reports failure for the names it accepts.
    private let byNameFault: (@Sendable (WindowsRawComponent) -> Bool)?

    public init() {
        beforeEntryOpen = nil
        scannerAttribution = nil
        streamBufferStrategy = .directoryScratch
        metadataPipelineStrategy = .bounded(width: 8)
        metadataPermitPool = WindowsMetadataPermitPool(limit: 8)
        mediaClassificationStrategy = .automatic
        reparseFollowSeam = nil
        networkSeam = nil
        byNameFault = nil
    }

    init(beforeEntryOpen: @escaping @Sendable (WindowsRawComponent) -> Void) {
        self.beforeEntryOpen = beforeEntryOpen
        scannerAttribution = nil
        streamBufferStrategy = .directoryScratch
        metadataPipelineStrategy = .bounded(width: 8)
        metadataPermitPool = WindowsMetadataPermitPool(limit: 8)
        mediaClassificationStrategy = .automatic
        reparseFollowSeam = nil
        networkSeam = nil
        byNameFault = nil
    }

    init(
        reparseFollowSeam: WindowsReparseFollowSeam,
        scannerAttribution: WindowsScannerAttribution? = nil
    ) {
        beforeEntryOpen = nil
        self.scannerAttribution = scannerAttribution
        streamBufferStrategy = .directoryScratch
        metadataPipelineStrategy = .bounded(width: 8)
        metadataPermitPool = WindowsMetadataPermitPool(limit: 8)
        mediaClassificationStrategy = .automatic
        self.reparseFollowSeam = reparseFollowSeam
        networkSeam = nil
        byNameFault = nil
    }

    init(networkSeam: WindowsNetworkSeam) {
        beforeEntryOpen = nil
        scannerAttribution = nil
        streamBufferStrategy = .directoryScratch
        metadataPipelineStrategy = .bounded(width: 8)
        metadataPermitPool = WindowsMetadataPermitPool(limit: 8)
        mediaClassificationStrategy = .automatic
        reparseFollowSeam = nil
        self.networkSeam = networkSeam
        byNameFault = nil
    }

    package init(
        scannerAttribution: WindowsScannerAttribution,
        streamBufferStrategy: WindowsStreamBufferStrategy =
            .directoryScratch,
        metadataPipelineStrategy: WindowsMetadataPipelineStrategy =
            .bounded(width: 8),
        mediaClassificationStrategy: WindowsMediaClassificationStrategy =
            .automatic,
        metadataPermits: Int? = nil,
        byNameFault: (@Sendable (WindowsRawComponent) -> Bool)? = nil
    ) {
        beforeEntryOpen = nil
        self.scannerAttribution = scannerAttribution
        self.streamBufferStrategy = streamBufferStrategy
        self.metadataPipelineStrategy = metadataPipelineStrategy
        metadataPermitPool = metadataPipelineStrategy.boundedWidth.map {
            WindowsMetadataPermitPool(limit: metadataPermits ?? $0)
        }
        self.mediaClassificationStrategy = mediaClassificationStrategy
        reparseFollowSeam = nil
        networkSeam = nil
        self.byNameFault = byNameFault
    }

    public func scanRootToken(atPath path: String) -> ScanRootToken {
        let use = WindowsRootTokenUse()
        return ScanRootToken { [self] in
            do {
                return try await use.consume { try resolvePortableRoot(atPath: path) }
            } catch let error as ScanStartError {
                throw error
            } catch let error as WindowsAdapterError {
                throw scanStartError(error)
            } catch {
                throw ScanStartError.unavailableRootDetail(ProductMessage(error: error))
            }
        }
    }

    private func resolvePortableRoot(atPath path: String) throws -> ResolvedScanRoot {
        var sample = scannerAttribution.map { _ in WindowsScannerAttributionSnapshot() }
        sample?.rootCount = 1
        defer { if let sample { scannerAttribution?.record(sample) } }
        let (handle, reparseKind) = try openClassifiedRoot(path)
        do {
            let volume = try validateSupportedVolume(handle: handle, path: path)
            switch volume.mediaClass {
            case .localSolidState:
                sample?.solidStateRootCount = 1
            case .localUnknown:
                sample?.unknownMediaRootCount = 1
            case .nonLocal:
                break
            }
            let metadata = try WindowsScannerAttributionSnapshot.with(&sample) {
                try inspect(
                    handle,
                    fileSystem: volume.fileSystem,
                    folderCountsStreams: reparseKind != .ordinary,
                    attribution: $0
                )
            }
            guard metadata.isDirectory else { throw WindowsAdapterError.unsupportedRootKind }
            guard !metadata.isDeletePending else { throw WindowsAdapterError.rootUnavailable }
            let containmentRoot = try canonicalPath(handle)
            let lease = WindowsHandleLease(handle)
            let lineage = WindowsFollowedLineage()
            // A share follows the shared non-local contract (macOS, Linux):
            // reported sizes, and no volume reconciliation or change
            // monitoring, which describe local storage.
            let network = volume.fileSystem == .network
            let directory = WindowsDirectoryHandle(
                lease: lease,
                identity: metadata.identity,
                containmentRoot: containmentRoot,
                fileSystem: volume.fileSystem,
                lineage: lineage,
                connection: network ? WindowsNetworkConnection() : nil,
                scan: WindowsScanTraversal(adapter: self)
            )
            let displayName = rootDisplayName(path)
            let identity = network && !metadata.identity.hasFileID
                ? nil : StorageIdentity.hardLink(metadata.identity.storageKey)
            var root = ResolvedScanRoot(
                record: DiscoveredEntry(
                    name: DiscoveredName(display: displayName),
                    kind: .directory,
                    reportedBytes: metadata.allocation,
                    storageIdentity: identity,
                    flags: network ? .nonLocal : [],
                    inspectionIdentity: metadata.identity.inspectionIdentity
                ),
                directory: Self.traversalDirectory(directory),
                metric: network ? .providerReportedBytes : .allocatedBytes,
                mediaClass: volume.mediaClass,
                // Measured fastest on NTFS solid state: more
                // folders list while the 8 metadata permits stay busy; 16
                // and more permits were slower. simplified: one host's
                // measurement (8 cores); a core-count formula needs others.
                // A share lists 8 folders at once: faster than 2
                // and 4 on the measured share, and 12 was no faster.
                // simplified: one share on a local network; a slower link
                // or a loaded server may want another width.
                defaultConcurrentDirectories: volume.mediaClass == .localSolidState ? 12 : network ? 8 : nil,
                reconciliation: network ? nil : WindowsVolumeStatistics.reconciliationSource(
                    root: containmentRoot
                ),
                invalidation: network ? nil : snapshotChangeSource(atPath: path, fileSystem: volume.fileSystem),
                inspection: inspectionResolver(
                    atPath: path,
                    expectedRoot: metadata.identity,
                    fileSystem: volume.fileSystem,
                    followed: lineage
                ),
                traversalIdentity: identity
            )
            // A listing reports only the metadata time attribution splits
            // out; the scanner times it (as on macOS
            // and Linux).
            root.scannerTimesListings = true
            return root
        } catch {
            CloseHandle(handle)
            throw error
        }
    }

    /// A folder's listing, for the scanner. The closure captures only the
    /// handle, which carries the scan's adapter, so it makes no context
    /// object (as on macOS and Linux). A wide folder sends
    /// its entries in blocks while its listing goes on.
    private static func traversalDirectory(_ unopened: WindowsDirectoryHandle) -> TraversalDirectory {
        TraversalDirectory.listedInBlocks { linkPolicy, mountPolicy, blocks in
            try await unopened.scan.adapter.listing(
                unopened,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                blocks: blocks
            )
        }
    }

    /// The folder's listing, read `pooledEntryLimit` records at a time, so a
    /// wide folder's inspection starts on its first block rather than after
    /// its whole listing. Each full block with more of the listing
    /// to come goes, under a permit the listing takes for it, to an idle
    /// worker to inspect, or is inspected here when none is idle, and is sent
    /// ahead of the listing's end in listing order; the last block is the
    /// listing's own result. A listing that fails after sending blocks ends
    /// with those blocks and its issue, as one that never sent any ends with
    /// its issue alone.
    private func listing(
        _ unopened: WindowsDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        blocks: TraversalBlocks
    ) async throws -> TraversalEnumeration {
        // With attribution on, the listing counts into a sample in its frame,
        // recorded once at its end; without it, none is made.
        var sample = scannerAttribution.map { _ in WindowsScannerAttributionSnapshot() }
        sample?.directoryCount = 1
        defer { if let sample { scannerAttribution?.record(sample) } }
        // The listing is not timed here: the scanner times it, for a scan
        // that measures its stages, so its enumeration time is zero. Its
        // metadata time is split out only for attribution (as
        // on macOS and Linux).
        var metadataDuration: Duration = .zero
        var portableEntries: [TraversalEntry] = []
        var directoryIssues: [EntryIssue] = []
        var measuredBytes: UInt64?
        do {
            if let connection = unopened.connection {
                // A lost share is read no further.
                if connection.isLost { throw TraversalEnumerationFailure(issue: .connectionLost) }
                var name: WindowsRawComponent?
                if case let .deferred(_, deferredName) = unopened.source { name = deferredName }
                if let code = networkSeam?.fault(name, .enumerate) {
                    throw WindowsAdapterError.io(operation: "enumerate directory", code: code)
                }
            }
            var rejectedNames = 0
            let directory = try WindowsScannerAttributionSnapshot.with(&sample) { attribution in
                let directory: WindowsDirectoryHandle
                (directory, measuredBytes) = try openDeferred(unopened, attribution: attribution)
                return directory
            }
            var reader = WindowsDirectoryReader()
            while true {
                // One buffer holds a block's names, both forms, and its
                // entries share it.
                // simplified: the scratch grows by doubling, so a block
                // allocates about log2 of its names' bytes times. Upgrade
                // path: lend pooled scratch per block, as the Linux adapter
                // does.
                var scratch = PackedNameScratch()
                var listedSpans: [NameSpan] = []
                let records = try WindowsScannerAttributionSnapshot.with(&sample) { attribution in
                    try enumerateRecords(
                        directory,
                        reader: &reader,
                        limit: pooledEntryLimit,
                        attribution: attribution,
                        rejectedNames: &rejectedNames,
                        names: &scratch,
                        spans: &listedSpans
                    )
                }
                let names = scratch.buffer
                let spans = listedSpans
                if reader.isFinished {
                    portableEntries = try await inspectHere(
                        records,
                        names: names,
                        spans: spans,
                        parent: directory,
                        linkPolicy: linkPolicy,
                        mountPolicy: mountPolicy,
                        attribution: &sample,
                        metadataDuration: &metadataDuration
                    )
                    break
                }
                // The part holds the permit taken for it, so metadata work
                // in flight stays within the adapter's permits.
                if let metadataPermitPool {
                    await metadataPermitPool.acquire()
                    if blocks.deliver(part: { [self] in
                        defer { metadataPermitPool.release() }
                        return inspectPart(
                            records,
                            names: names,
                            spans: spans,
                            parent: directory,
                            linkPolicy: linkPolicy,
                            mountPolicy: mountPolicy
                        )
                    }) { continue }
                    metadataPermitPool.release()
                }
                blocks.deliver(TraversalEnumeration(entries: try await inspectHere(
                    records,
                    names: names,
                    spans: spans,
                    parent: directory,
                    linkPolicy: linkPolicy,
                    mountPolicy: mountPolicy,
                    attribution: &sample,
                    metadataDuration: &metadataDuration
                )))
            }
            // An entry whose name can't be a path component is left out
            // and reported; its siblings are kept.
            directoryIssues += Array(repeating: EntryIssue.unsupportedMetadata, count: rejectedNames)
        } catch let error as WindowsAdapterError {
            // A share lost while listing fails the directory, which ends
            // the scan as failed when it is the scan root.
            if let issue = networkIssue(error, unopened.connection) {
                throw TraversalEnumerationFailure(issue: issue)
            }
            directoryIssues.append(portableIssue(error))
        } catch let failure as TraversalEnumerationFailure {
            throw failure
        } catch {
            throw ScanFatalError.adapterInvariant
        }
        return TraversalEnumeration(
            entries: portableEntries,
            issues: directoryIssues,
            stageTimings: TraversalStageTimings(directoryEnumeration: .zero, adapterMetadata: metadataDuration),
            measuredBytes: measuredBytes
        )
    }

    /// Inspects a block on the listing's worker, in listing order: below 64
    /// entries serially under one permit, otherwise in lanes. With
    /// attribution on, its time adds to `metadataDuration`.
    private func inspectHere(
        _ records: [WindowsDirectoryRecord],
        names: [UInt8],
        spans: [NameSpan],
        parent: WindowsDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        attribution sample: inout WindowsScannerAttributionSnapshot?,
        metadataDuration: inout Duration
    ) async throws -> [TraversalEntry] {
        let clock = ContinuousClock()
        if let width = metadataPipelineStrategy.boundedWidth,
           records.count >= Self.metadataPipelineMinimumEntryCount,
           let metadataPermitPool {
            let metadataStarted = sample.map { _ in clock.now }
            let entries = try await inspectEntriesWithPipeline(
                records,
                names: names,
                spans: spans,
                parent: parent,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                attribution: &sample,
                width: min(width, records.count),
                permitPool: metadataPermitPool
            )
            if let metadataStarted { metadataDuration += metadataStarted.duration(to: clock.now) }
            return entries
        }
        let streamScratch = WindowsScannerAttributionSnapshot.with(&sample) {
            makeStreamScratch(attribution: $0)
        }
        // One permit covers the block's whole sequence.
        let metadataStarted = sample.map { _ in clock.now }
        if let metadataPermitPool, !records.isEmpty {
            await metadataPermitPool.acquire()
        }
        let entries = WindowsScannerAttributionSnapshot.with(&sample) { attribution in
            inspectSerially(
                records,
                names: names,
                spans: spans,
                parent: parent,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                attribution: attribution,
                streamScratch: streamScratch
            )
        }
        if let metadataPermitPool, !records.isEmpty {
            metadataPermitPool.release()
        }
        if let metadataStarted { metadataDuration += metadataStarted.duration(to: clock.now) }
        return entries
    }

    /// A full block of a wide folder, inspected serially by the idle worker
    /// it was handed to. With attribution on, it counts into a
    /// sample of its own and reports its metadata time.
    private func inspectPart(
        _ records: [WindowsDirectoryRecord],
        names: [UInt8],
        spans: [NameSpan],
        parent: WindowsDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy
    ) -> TraversalEnumeration {
        var sample = scannerAttribution.map { _ in WindowsScannerAttributionSnapshot() }
        defer { if let sample { scannerAttribution?.record(sample) } }
        let clock = ContinuousClock()
        let metadataStarted = sample.map { _ in clock.now }
        let entries = WindowsScannerAttributionSnapshot.with(&sample) { attribution in
            inspectSerially(
                records,
                names: names,
                spans: spans,
                parent: parent,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                attribution: attribution,
                streamScratch: makeStreamScratch(attribution: attribution)
            )
        }
        return TraversalEnumeration(
            entries: entries,
            stageTimings: metadataStarted.map {
                TraversalStageTimings(directoryEnumeration: .zero, adapterMetadata: $0.duration(to: clock.now))
            }
        )
    }

    /// Inspects records in listing order on this thread, until its task is
    /// cancelled.
    private func inspectSerially(
        _ records: [WindowsDirectoryRecord],
        names: [UInt8],
        spans: [NameSpan],
        parent: WindowsDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?,
        streamScratch: WindowsStreamBufferScratch?
    ) -> [TraversalEntry] {
        var entries: [TraversalEntry] = []
        entries.reserveCapacity(records.count)
        for (raw, span) in zip(records, spans) {
            if Task.isCancelled { break }
            entries.append(inspectEntry(
                raw,
                name: DiscoveredName(packed: names, span: span),
                parent: parent,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                attribution: attribution,
                streamScratch: streamScratch
            ))
        }
        return entries
    }

    private func makeStreamScratch(
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) -> WindowsStreamBufferScratch? {
        guard streamBufferStrategy == .directoryScratch else { return nil }
        attribution?.pointee.streamBufferAllocationCount &+= 1
        attribution?.pointee.streamBufferAllocationBytes &+= 4_096
        return WindowsStreamBufferScratch()
    }

    private func inspectEntriesWithPipeline(
        _ records: [WindowsDirectoryRecord],
        names: [UInt8],
        spans: [NameSpan],
        parent: WindowsDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        attribution: inout WindowsScannerAttributionSnapshot?,
        width: Int,
        permitPool: WindowsMetadataPermitPool
    ) async throws -> [TraversalEntry] {
        attribution?.metadataPipelineDirectoryCount &+= 1
        attribution?.metadataPipelineEntryCount &+=
            UInt64(records.count)
        attribution?.metadataPipelineWorkerCount &+= UInt64(width)
        if let maximum = attribution?.metadataPipelineMaximumWidth {
            attribution?.metadataPipelineMaximumWidth = max(maximum, UInt64(width))
        }
        let position = WindowsSharedPosition()
        let batches = await withTaskGroup(
            of: [(index: Int, value: TraversalEntry)].self,
            returning: [[(index: Int, value: TraversalEntry)]].self
        ) { group in
            for _ in 0 ..< width {
                group.addTask { [self] in
                    var laneSample = scannerAttribution.map { _ in WindowsScannerAttributionSnapshot() }
                    defer { if let laneSample { scannerAttribution?.record(laneSample) } }
                    let streamScratch = WindowsScannerAttributionSnapshot.with(&laneSample) {
                        makeStreamScratch(attribution: $0)
                    }
                    var entries: [(index: Int, value: TraversalEntry)] = []
                    entries.reserveCapacity((records.count + width - 1) / width)
                    // One permit covers the lane's run. Each lane takes the
                    // next entry from a shared position, not a fixed stride,
                    // so a lane that meets slow entries leaves the rest to
                    // the others.
                    await permitPool.acquire()
                    WindowsScannerAttributionSnapshot.with(&laneSample) { attribution in
                        while true {
                            let index = position.take()
                            guard index < records.count else { break }
                            let entry = inspectEntry(
                                records[index],
                                name: DiscoveredName(packed: names, span: spans[index]),
                                parent: parent,
                                linkPolicy: linkPolicy,
                                mountPolicy: mountPolicy,
                                attribution: attribution,
                                streamScratch: streamScratch
                            )
                            entries.append((index: index, value: entry))
                        }
                    }
                    permitPool.release()
                    return entries
                }
            }
            var values: [[(index: Int, value: TraversalEntry)]] = []
            values.reserveCapacity(width)
            for await value in group {
                values.append(value)
            }
            return values
        }
        return try WindowsMetadataPipelineOrder.restore(
            batches: batches,
            expectedCount: records.count
        )
    }

    /// Read-only inspection walks through the links and mount points the
    /// scan followed (`followed`), with the scan's checks; Gather walks
    /// through none.
    func inspectionResolver(
        atPath rootPath: String,
        expectedRoot: WindowsFileIdentity,
        fileSystem: WindowsFileSystemKind,
        followed: WindowsFollowedLineage
    ) -> InspectionResolver {
        InspectionResolver { [self] path, expected in
            let resolved = try walk(
                rootPath: rootPath,
                expectedRoot: expectedRoot,
                fileSystem: fileSystem,
                path: path,
                expected: expected,
                followed: followed
            ).state
            return AdapterInspectionTarget { [self] in
                let current = try walk(
                    rootPath: rootPath,
                    expectedRoot: expectedRoot,
                    fileSystem: fileSystem,
                    path: path,
                    expected: expected,
                    followed: followed
                ).state
                guard WindowsInspectionCheck.continues(resolved, as: current) else {
                    throw WindowsAdapterError.rootReplaced
                }
            }
        }
    }

    private func inspectEntry(
        _ record: WindowsDirectoryRecord,
        name: DiscoveredName,
        parent: WindowsDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?,
        streamScratch: WindowsStreamBufferScratch?
    ) -> TraversalEntry {
        attribution?.pointee.processedEntryCount &+= 1
        let enumeratedDirectory = record.attributes & UInt32(FILE_ATTRIBUTE_DIRECTORY) != 0
        let isReparse = record.attributes & UInt32(FILE_ATTRIBUTE_REPARSE_POINT) != 0
        var kind: NodeKind = enumeratedDirectory ? .directory : .regularFile
        var issues: [EntryIssue] = []
        let network = parent.fileSystem == .network
        var flags: NodeFlags = network ? .nonLocal : []
        var allocation: UInt64?
        var storage: StorageIdentity?
        var inspectionIdentity: AdapterInspectionIdentity?
        var childDirectory: WindowsDirectoryHandle?
        let classificationStartedAt = attribution.map {
            $0.pointee.clockReadCount &+= 1
            return DispatchTime.now().uptimeNanoseconds
        }
        var reparseKind = WindowsEntryClassifier.reparseKind(
            attributes: record.attributes,
            tag: record.reparseTag
        )
        if let classificationStartedAt, let attribution {
            attribution.pointee.clockReadCount &+= 1
            attribution.pointee.reparseWorkNanoseconds &+=
                DispatchTime.now().uptimeNanoseconds - classificationStartedAt
        }

        if isReparse { attribution?.pointee.reparseEntryCount &+= 1 }
        // Without the reparse attribute the kind is ordinary, or a placeholder
        // listed by its recall or offline attribute alone.
        switch reparseKind {
        case .symbolicLink, .junction:
            kind = .symbolicLink
        case .volumeMount:
            kind = .directory
            flags.insert(.mountBoundary)
            if mountPolicy == .stayInRootScope { issues.append(.mountBoundary) }
        case .cloudOrHSM:
            flags.insert(.dataless)
            let placeholder = WindowsEntryClassifier.placeholder(
                isDirectory: enumeratedDirectory,
                listedAllocation: network ? record.logicalSize : record.allocationSize
            )
            allocation = placeholder.allocation
            issues += placeholder.issues
        case .unsupportedNameSurrogate:
            kind = .other
            issues.append(.unsupportedMetadata)
        case .metadataOnly, .ordinary:
            break
        }
        if Task.isCancelled {
            return traversalEntry(
                name: name,
                kind: kind,
                allocation: nil,
                storage: nil,
                flags: flags,
                inspectionIdentity: nil,
                issues: [],
                childDirectory: nil,
                attribution: attribution
            )
        }
        if !WindowsEntryClassifier.permitsMetadataOpen(reparseKind) {
            attribution?.pointee.metadataOpenSkippedCount &+= 1
            return traversalEntry(
                name: name,
                kind: kind,
                allocation: allocation,
                storage: nil,
                flags: flags,
                inspectionIdentity: nil,
                issues: issues,
                childDirectory: nil,
                attribution: attribution
            )
        }

        if parent.connection?.isLost == true {
            // A lost share is read no further.
            return traversalEntry(
                name: name,
                kind: kind,
                allocation: nil,
                storage: nil,
                flags: flags,
                inspectionIdentity: nil,
                issues: issues + [.connectionLost],
                childDirectory: nil,
                attribution: attribution
            )
        }

        do {
            beforeEntryOpen?(record.name)
            var opened: HANDLE?
            // Closed here; a traversable directory reopens itself later.
            defer { if let opened { closeHandle(opened, attribution: attribution) } }
            let metadata: WindowsHandleMetadata
            if let byName = measureByName(
                record,
                reparseKind: reparseKind,
                parent: parent,
                attribution: attribution
            ) {
                metadata = byName
            } else {
                if network {
                    networkSeam?.willOpen(record.name)
                    if let code = networkSeam?.fault(record.name, .open) {
                        throw WindowsAdapterError.io(operation: "open relative entry", code: code)
                    }
                }
                let handle = try openRelative(
                    parent: parent.lease.value,
                    component: record.name,
                    isDirectory: enumeratedDirectory,
                    attribution: attribution,
                    purpose: .entry
                )
                opened = handle
                metadata = try inspect(
                    handle,
                    fileSystem: parent.fileSystem,
                    folderCountsStreams: reparseKind != .ordinary,
                    attribution: attribution,
                    streamScratch: streamScratch,
                    // Files only: a folder's stat allocation leaves out its index,
                    // which the standard query counts. One relative component
                    // opened without following a reparse point stays on the
                    // parent's volume; NTFS file IDs fit the stat query's 64 bits.
                    statVolumeSerialNumber: !enumeratedDirectory && record.fileIDHigh == 0
                        ? parent.identity.volumeSerialNumber : nil
                )
            }
            let enumeratedIdentity = WindowsFileIdentity(
                volumeSerialNumber: parent.identity.volumeSerialNumber,
                fileIDHigh: record.fileIDHigh,
                fileIDLow: record.fileIDLow
            )
            // simplified: a server may list and open an item with file IDs
            // from different sources, or keep none, so on a share only the
            // kind and deletion state are checked here, and an item replaced
            // between listing and open is measured as found. Comparing where
            // both IDs are nonzero would catch that on servers that keep IDs.
            guard WindowsIdentityValidator.accepts(
                enumerated: network ? metadata.identity : enumeratedIdentity,
                opened: metadata.identity,
                enumeratedDirectory: enumeratedDirectory,
                openedDirectory: metadata.isDirectory,
                deletePending: metadata.isDeletePending
            ) else {
                throw WindowsAdapterError.rootReplaced
            }
            // A share's all-zero file ID names nothing: such an item has no
            // inspection or storage identity, so it is never deduplicated
            // and Gather can't bind to it.
            let identified = !network || metadata.identity.hasFileID
            inspectionIdentity = identified ? metadata.identity.inspectionIdentity : nil
            allocation = metadata.allocation
            if identified, WindowsStorageIdentityPolicy.requiresStableIdentity(
                enumeratedDirectory: enumeratedDirectory,
                linkCount: metadata.linkCount
            ) {
                storage = .hardLink(metadata.identity.storageKey)
            }

            if reparseKind == .symbolicLink || reparseKind == .junction {
                // Junctions and volume mounts share a tag, so every such
                // entry is classified whatever the policies; one that can't
                // be classified or followed reports why.
                // A reparse point is never measured by name, so it is open.
                guard let opened else { throw WindowsAdapterError.adapterInvariant }
                let mustClassifyMount = record.reparseTag == UInt32(IO_REPARSE_TAG_MOUNT_POINT)
                if mustClassifyMount || linkPolicy == .followWithinRoot {
                    // The target is read before anything follows it: a link
                    // to a server or device is reported, never opened. So is
                    // every further link the follow meets. A link on a share
                    // names a path on the server, never one here, so it is
                    // reported unfollowed.
                    switch network ? .refused : linkTarget(opened, name: record.name) {
                    case .unreadable:
                        issues.append(.unsupportedMetadata)
                    case .refused:
                        issues.append(.externalSymbolicLink)
                    case let .permitted(target):
                        attribution?.pointee.reparseFollowAttemptCount &+= 1
                        let followStartedAt = attribution.map {
                            $0.pointee.clockReadCount &+= 1
                            return DispatchTime.now().uptimeNanoseconds
                        }
                        do {
                            let followed = try openLinkTarget(
                                target,
                                from: parent.lease.value,
                                isDirectory: enumeratedDirectory,
                                attribution: attribution
                            )
                            let followedLease = WindowsHandleLease(followed)
                            try seamFault(record.name, .open, operation: "open relative entry")
                            try seamFault(record.name, .resolvePath, operation: "resolve normalized handle path")
                            let followedPath = try canonicalPath(followed)
                            if mustClassifyMount && (followedPath.isVolumeRoot ||
                                reparseFollowSeam?.mountedVolume(record.name) != nil) {
                                reparseKind = .volumeMount
                                kind = .directory
                                if mountPolicy == .stayInRootScope {
                                    flags.insert(.mountBoundary)
                                    issues.append(.mountBoundary)
                                } else {
                                    // A crossed volume is read with its own
                                    // filesystem's queries, and only where a
                                    // scan could start on it.
                                    let fileSystem = try mountedVolumeFileSystem(
                                        followed,
                                        root: followedPath,
                                        name: record.name
                                    )
                                    try seamFault(record.name, .inspect, operation: "query file identity")
                                    let followedMetadata = try inspect(
                                        followed,
                                        fileSystem: fileSystem,
                                        attribution: attribution,
                                        streamScratch: streamScratch
                                    )
                                    if followedMetadata.isDirectory {
                                        parent.lineage.record(link: metadata.identity, .init(
                                            target: followedMetadata.identity, crossesMount: true))
                                        childDirectory = WindowsDirectoryHandle(
                                            lease: followedLease,
                                            identity: followedMetadata.identity,
                                            containmentRoot: followedPath,
                                            fileSystem: fileSystem,
                                            lineage: parent.lineage,
                                            connection: parent.connection,
                                            scan: parent.scan
                                        )
                                    }
                                }
                            } else if linkPolicy == .followWithinRoot, enumeratedDirectory {
                                // The directory-only open succeeded, so the
                                // target is a directory. One outside the
                                // root, perhaps on another volume, is
                                // reported without being inspected.
                                if parent.containmentRoot.contains(followedPath) {
                                    try seamFault(record.name, .inspect, operation: "query file identity")
                                    let followedMetadata = try inspect(
                                        followed,
                                        fileSystem: parent.fileSystem,
                                        attribution: attribution,
                                        streamScratch: streamScratch
                                    )
                                    if followedMetadata.isDirectory {
                                        flags.insert(.followedSymbolicLink)
                                        parent.lineage.record(link: metadata.identity, .init(
                                            target: followedMetadata.identity, crossesMount: false))
                                        childDirectory = WindowsDirectoryHandle(
                                            lease: followedLease,
                                            identity: followedMetadata.identity,
                                            containmentRoot: parent.containmentRoot,
                                            fileSystem: parent.fileSystem,
                                            lineage: parent.lineage,
                                            connection: parent.connection,
                                            scan: parent.scan
                                        )
                                    }
                                } else {
                                    issues.append(.externalSymbolicLink)
                                }
                            }
                            attribution?.pointee.reparseFollowSuccessCount &+= 1
                        } catch is WindowsReparseRefused {
                            attribution?.pointee.reparseFollowFailureCount &+= 1
                            issues.append(.externalSymbolicLink)
                        } catch let error as WindowsAdapterError {
                            attribution?.pointee.reparseFollowFailureCount &+= 1
                            issues.append(portableIssue(error))
                        } catch {
                            attribution?.pointee.reparseFollowFailureCount &+= 1
                            issues.append(.unsupportedMetadata)
                        }
                        if let followStartedAt, let attribution {
                            attribution.pointee.clockReadCount &+= 1
                            attribution.pointee.reparseWorkNanoseconds &+=
                                DispatchTime.now().uptimeNanoseconds - followStartedAt
                        }
                    }
                }
            } else if kind == .directory,
                      !flags.contains(.mountBoundary),
                      reparseKind != .cloudOrHSM,
                      reparseKind != .unsupportedNameSurrogate {
                // The entry's handle closes now; the directory reopens from
                // its parent when it is enumerated.
                childDirectory = WindowsDirectoryHandle(
                    source: .deferred(parent: parent.lease, name: record.name.detached),
                    identity: metadata.identity,
                    containmentRoot: parent.containmentRoot,
                    fileSystem: parent.fileSystem,
                    lineage: parent.lineage,
                    connection: parent.connection,
                    scan: parent.scan,
                    // Not opened here: an NTFS folder measured from its
                    // listing record.
                    measuresOnOpen: opened == nil && parent.fileSystem == .ntfs
                )
            }
        } catch let error as WindowsAdapterError {
            attribution?.pointee.entryMetadataFailureCount &+= 1
            issues.append(networkIssue(error, parent.connection) ?? portableIssue(error))
        } catch {
            attribution?.pointee.entryMetadataFailureCount &+= 1
            issues.append(.unsupportedMetadata)
        }

        return traversalEntry(
            name: name,
            kind: kind,
            allocation: allocation,
            storage: storage,
            flags: flags,
            inspectionIdentity: inspectionIdentity,
            issues: issues,
            childDirectory: childDirectory,
            attribution: attribution
        )
    }

    /// Opens a deferred directory from its parent, requiring the identity
    /// recorded when it was discovered, with the folder's allocation measured
    /// on its handle where its entry took none from its listing.
    /// Already-open directories pass through.
    private func openDeferred(
        _ directory: WindowsDirectoryHandle,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) throws -> (WindowsDirectoryHandle, measuredBytes: UInt64?) {
        guard case let .deferred(parent, name) = directory.source else { return (directory, nil) }
        let lease = WindowsHandleLease(try openRelative(
            parent: parent.value,
            component: name,
            isDirectory: true,
            attribution: attribution,
            purpose: .folderReopen
        ), closes: scannerAttribution)
        // The directory-only open refuses a non-directory, and a
        // delete-pending object refuses new opens, so only the file ID is
        // left to compare. A share's IDs are not compared, as at discovery.
        // On NTFS one query gives the ID and the folder's allocation, its
        // index included, in place of the identity query; the reopened
        // component stays on its parent's volume, so the recorded serial
        // stands. Elsewhere, or if that query fails, the identity query
        // checks the ID and the allocation measured at discovery stands.
        var measuredBytes: UInt64?
        if directory.fileSystem == .ntfs, directory.identity.fileIDHigh == 0,
           let measured = queryFolderMeasure(lease.value, attribution: attribution) {
            guard measured.fileID == directory.identity.fileIDLow else {
                throw WindowsAdapterError.rootReplaced
            }
            if directory.measuresOnOpen { measuredBytes = measured.allocation }
        } else {
            guard try directory.fileSystem == .network
                || queryIdentity(lease.value, fileSystem: directory.fileSystem, attribution: attribution)
                == directory.identity else {
                throw WindowsAdapterError.rootReplaced
            }
        }
        return (WindowsDirectoryHandle(
            lease: lease,
            identity: directory.identity,
            containmentRoot: directory.containmentRoot,
            fileSystem: directory.fileSystem,
            lineage: directory.lineage,
            connection: directory.connection,
            scan: directory.scan
        ), measuredBytes)
    }

    private func closeHandle(
        _ handle: HANDLE,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) {
        guard let attribution else {
            CloseHandle(handle)
            return
        }
        attribution.pointee.handleCloseCount &+= 1
        attribution.pointee.clockReadCount &+= 2
        let startedAt = DispatchTime.now().uptimeNanoseconds
        CloseHandle(handle)
        attribution.pointee.handleCloseNanoseconds &+=
            DispatchTime.now().uptimeNanoseconds - startedAt
    }

    private func traversalEntry(
        name: DiscoveredName,
        kind: NodeKind,
        allocation: UInt64?,
        storage: StorageIdentity?,
        flags: NodeFlags,
        inspectionIdentity: AdapterInspectionIdentity?,
        issues: [EntryIssue],
        childDirectory: WindowsDirectoryHandle?,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) -> TraversalEntry {
        let startedAt = attribution.map {
            $0.pointee.constructedEntryCount &+= 1
            $0.pointee.clockReadCount &+= 1
            return DispatchTime.now().uptimeNanoseconds
        }
        let entry = TraversalEntry(
            record: DiscoveredEntry(
                name: name,
                kind: kind,
                reportedBytes: allocation,
                storageIdentity: storage,
                flags: flags,
                inspectionIdentity: inspectionIdentity
            ),
            issues: issues,
            directory: childDirectory.map(Self.traversalDirectory),
            traversalIdentity: childDirectory.flatMap {
                $0.fileSystem == .network && !$0.identity.hasFileID ? nil : .hardLink($0.identity.storageKey)
            }
        )
        if let startedAt, let attribution {
            attribution.pointee.clockReadCount &+= 1
            attribution.pointee.entryConstructionNanoseconds &+=
                DispatchTime.now().uptimeNanoseconds - startedAt
        }
        return entry
    }

    func openRoot(_ path: String) throws -> HANDLE {
        try openClassifiedRoot(path).handle
    }

    // A root opens for attributes first: list access on a file is read-data
    // access, and a cloud provider recalls a placeholder file opened for it.
    // Only a directory is reopened, as the same object, for listing.
    private func openClassifiedRoot(_ path: String) throws -> (handle: HANDLE, reparseKind: WindowsReparseKind) {
        let flags = DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        let share = DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        let probe = path.withWindowsWideString {
            CreateFileW(
                $0,
                DWORD(FILE_READ_ATTRIBUTES | SYNCHRONIZE),
                share,
                nil,
                DWORD(OPEN_EXISTING),
                flags,
                nil
            )
        }
        guard probe != INVALID_HANDLE_VALUE, let probe else { throw rootError(GetLastError()) }
        defer { CloseHandle(probe) }
        guard let tag = WindowsAttributeTag.query(probe) else { throw rootError(GetLastError()) }
        guard tag.FileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 else {
            throw WindowsAdapterError.unsupportedRootKind
        }
        // An empty name relative to the probe reopens its object; ReOpenFile
        // cannot, because it reopens only non-directories.
        var name = UNICODE_STRING(Length: 0, MaximumLength: 0, Buffer: nil)
        return try withUnsafeMutablePointer(to: &name) { namePointer in
            var attributes = OBJECT_ATTRIBUTES(
                Length: ULONG(MemoryLayout<OBJECT_ATTRIBUTES>.size),
                RootDirectory: probe,
                ObjectName: namePointer,
                Attributes: 0,
                SecurityDescriptor: nil,
                SecurityQualityOfService: nil
            )
            var statusBlock = IO_STATUS_BLOCK()
            var opened: HANDLE?
            let status = NtCreateFile(
                &opened,
                ACCESS_MASK(FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE),
                &attributes,
                &statusBlock,
                nil,
                0,
                ULONG(share),
                ULONG(FILE_OPEN),
                fileDirectoryFile | fileSynchronousIONonalert | fileOpenReparsePoint
                    | fileOpenForBackupIntent,
                nil,
                0
            )
            guard status >= 0, let opened else {
                throw rootError(RtlNtStatusToDosError(status))
            }
            return (opened, WindowsEntryClassifier.reparseKind(attributes: tag.FileAttributes, tag: tag.ReparseTag))
        }
    }

    private func openRelative(
        parent: HANDLE,
        component: WindowsRawComponent,
        isDirectory: Bool,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>? = nil,
        purpose: WindowsRelativeOpenPurpose = .other
    ) throws -> HANDLE {
        let startedAt = attribution.map {
            $0.pointee.relativeOpenCallCount &+= 1
            switch purpose {
            case .entry:
                $0.pointee.entryRelativeOpenCallCount &+= 1
            case .reparseFollow:
                $0.pointee.reparseFollowOpenCallCount &+= 1
            case .folderReopen:
                $0.pointee.folderReopenCallCount &+= 1
            case .other:
                break
            }
            $0.pointee.clockReadCount &+= 1
            return DispatchTime.now().uptimeNanoseconds
        }
        do {
            let handle = try openRelativeUnattributed(
                parent: parent,
                component: component,
                isDirectory: isDirectory
            )
            if let startedAt, let attribution {
                attribution.pointee.relativeOpenSuccessCount &+= 1
                attribution.pointee.clockReadCount &+= 1
                let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
                attribution.pointee.relativeOpenNanoseconds &+= elapsed
                if purpose == .folderReopen { attribution.pointee.folderReopenNanoseconds &+= elapsed }
            }
            return handle
        } catch {
            if let startedAt, let attribution {
                attribution.pointee.relativeOpenFailureCount &+= 1
                attribution.pointee.clockReadCount &+= 1
                let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
                attribution.pointee.relativeOpenNanoseconds &+= elapsed
                if purpose == .folderReopen { attribution.pointee.folderReopenNanoseconds &+= elapsed }
            }
            throw error
        }
    }

    private func openRelativeUnattributed(
        parent: HANDLE,
        component: WindowsRawComponent,
        isDirectory: Bool
    ) throws -> HANDLE {
        // NtCreateFile reads the name and never writes through Buffer.
        return try component.withUTF16Units { buffer in
            var name = UNICODE_STRING(
                Length: USHORT(component.byteCount),
                MaximumLength: USHORT(component.byteCount),
                Buffer: UnsafeMutablePointer(mutating: buffer.baseAddress)
            )
            return try withUnsafeMutablePointer(to: &name) { namePointer in
                var attributes = OBJECT_ATTRIBUTES(
                    Length: ULONG(MemoryLayout<OBJECT_ATTRIBUTES>.size),
                    RootDirectory: parent,
                    ObjectName: namePointer,
                    Attributes: 0,
                    SecurityDescriptor: nil,
                    SecurityQualityOfService: nil
                )
                var statusBlock = IO_STATUS_BLOCK()
                var opened: HANDLE?
                let options = (isDirectory ? fileDirectoryFile : fileNonDirectoryFile)
                    | fileSynchronousIONonalert | fileOpenReparsePoint
                let status = NtCreateFile(
                    &opened,
                    ACCESS_MASK((isDirectory ? FILE_LIST_DIRECTORY : 0) | FILE_READ_ATTRIBUTES | SYNCHRONIZE),
                    &attributes,
                    &statusBlock,
                    nil,
                    0,
                    ULONG(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                    ULONG(FILE_OPEN),
                    options,
                    nil,
                    0
                )
                guard status >= 0, let opened else {
                    throw WindowsAdapterError.io(
                        operation: "open relative entry",
                        code: WindowsErrorMapper.code(RtlNtStatusToDosError(status))
                    )
                }
                return opened
            }
        }
    }

    /// What an open handle reports. On NTFS a file's allocation is every
    /// stream's and a folder's is its index's, as where it is listed,
    /// plus its named streams when `folderCountsStreams`, for a
    /// reparse point.
    func inspect(
        _ handle: HANDLE,
        fileSystem: WindowsFileSystemKind,
        folderCountsStreams: Bool = false,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>? = nil,
        streamScratch: WindowsStreamBufferScratch? = nil,
        statVolumeSerialNumber: UInt64? = nil
    ) throws -> WindowsHandleMetadata {
        if fileSystem == .ntfs, let statVolumeSerialNumber,
           let stat = queryStat(handle, attribution: attribution) {
            // One query in place of the identity and standard queries.
            // It has no delete-pending flag: a delete-pending
            // object refuses new opens, so on this just-opened handle the
            // flag could only report a deletion that began after the open.
            guard stat.allocationSize >= 0 else { throw WindowsAdapterError.adapterInvariant }
            return WindowsHandleMetadata(
                identity: WindowsFileIdentity(
                    volumeSerialNumber: statVolumeSerialNumber,
                    fileIDHigh: 0,
                    fileIDLow: UInt64(bitPattern: stat.fileID)
                ),
                allocation: try streamAllocation(
                    handle,
                    fallback: UInt64(stat.allocationSize),
                    attribution: attribution,
                    streamScratch: streamScratch
                ),
                linkCount: UInt32(stat.numberOfLinks),
                isDirectory: stat.fileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0,
                isDeletePending: false
            )
        }
        let identity = try queryIdentity(handle, fileSystem: fileSystem, attribution: attribution)

        let standardStartedAt = attribution.map {
            $0.pointee.standardQueryCallCount &+= 1
            $0.pointee.clockReadCount &+= 1
            return DispatchTime.now().uptimeNanoseconds
        }
        var standard = FILE_STANDARD_INFO()
        guard GetFileInformationByHandleEx(
            handle, FileStandardInfo, &standard, DWORD(MemoryLayout.size(ofValue: standard))
        ) else {
            finishStandardQuery(
                startedAt: standardStartedAt,
                attribution: attribution,
                succeeded: false
            )
            throw WindowsAdapterError.io(operation: "query standard metadata", code: WindowsErrorMapper.code(GetLastError()))
        }
        guard standard.AllocationSize.QuadPart >= 0 else {
            finishStandardQuery(
                startedAt: standardStartedAt,
                attribution: attribution,
                succeeded: false
            )
            throw WindowsAdapterError.adapterInvariant
        }
        finishStandardQuery(
            startedAt: standardStartedAt,
            attribution: attribution,
            succeeded: true
        )
        let fallback = UInt64(standard.AllocationSize.QuadPart)
        // A share reports what the server says a file holds, its logical
        // size; a folder adds nothing of its own, as on macOS and Linux.
        guard fileSystem != .network || standard.EndOfFile.QuadPart >= 0 else {
            throw WindowsAdapterError.adapterInvariant
        }
        var allocation = fallback
        if fileSystem == .network {
            allocation = standard.Directory != 0 ? 0 : UInt64(standard.EndOfFile.QuadPart)
        } else if fileSystem == .ntfs, standard.Directory == 0 || folderCountsStreams {
            let streams = try streamAllocation(
                handle,
                // A folder has no unnamed data stream: its named streams add
                // to its index, which the standard query gives.
                fallback: standard.Directory == 0 ? fallback : 0,
                attribution: attribution,
                streamScratch: streamScratch
            )
            if standard.Directory == 0 {
                allocation = streams
            } else {
                let (sum, overflow) = fallback.addingReportingOverflow(streams)
                guard !overflow else { throw WindowsAdapterError.adapterInvariant }
                allocation = sum
            }
        }
        return WindowsHandleMetadata(
            identity: identity,
            allocation: allocation,
            linkCount: standard.NumberOfLinks,
            isDirectory: standard.Directory != 0,
            isDeletePending: standard.DeletePending != 0
        )
    }

    /// An NTFS entry that is no reparse point, measured by one query of its
    /// name without a handle of its own (a small compressed or sparse file
    /// is then opened for its allocation), or, for a folder, from
    /// its listing record with no query; or nil, so the caller
    /// opens it as before: elsewhere, for any other entry, and when the query
    /// fails. A file's allocation is its unnamed data stream's, without named
    /// streams; a folder's is what its listing gives,
    /// which its reopen for listing replaces with its index's.
    /// The query reports no deletion in progress: a delete-pending object
    /// fails it.
    /// On a share, a folder that is no reparse point and lists a file ID is
    /// taken from its listing too; files keep the open, which
    /// alone reports the link count.
    private func measureByName(
        _ record: WindowsDirectoryRecord,
        reparseKind: WindowsReparseKind,
        parent: WindowsDirectoryHandle,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) -> WindowsHandleMetadata? {
        if parent.fileSystem == .network {
            // A share's listed ID is the one an open reports, and the
            // folder is on its parent's share, so the serial is the
            // parent's; a folder holds no bytes of its own there. The
            // by-name query is not supported on a share, and the open cost
            // the server three requests (open, query, close). A folder
            // deleted, or replaced by a file, since is refused when its
            // listing opens it.
            guard reparseKind == .ordinary,
                  record.attributes & UInt32(FILE_ATTRIBUTE_DIRECTORY) != 0,
                  record.fileIDLow != 0 else { return nil }
            return WindowsHandleMetadata(
                identity: WindowsFileIdentity(
                    volumeSerialNumber: parent.identity.volumeSerialNumber,
                    fileIDHigh: 0,
                    fileIDLow: record.fileIDLow
                ),
                allocation: 0,
                linkCount: 1,
                isDirectory: true,
                isDeletePending: false
            )
        }
        guard parent.fileSystem == .ntfs else { return nil }
        // NTFS file IDs fit the stat query's 64 bits.
        guard reparseKind == .ordinary, record.fileIDHigh == 0 else {
            attribution?.pointee.byNameFallbackCount &+= 1
            return nil
        }
        // A folder is not queried: its listing record holds its ID and kind,
        // and its allocation is the listing's, since a queried folder counts
        // its index only while the index is cached (0 or 4,096 for one
        // unchanged folder in successive scans). Its own open for listing
        // checks that ID, so a folder replaced since is refused there,
        // and measures its index.
        if record.attributes & UInt32(FILE_ATTRIBUTE_DIRECTORY) != 0 {
            return WindowsHandleMetadata(
                identity: WindowsFileIdentity(
                    volumeSerialNumber: parent.identity.volumeSerialNumber,
                    fileIDHigh: 0,
                    fileIDLow: record.fileIDLow
                ),
                allocation: record.allocationSize,
                linkCount: 1,
                isDirectory: true,
                isDeletePending: false
            )
        }
        let startedAt = attribution.map {
            $0.pointee.byNameQueryCallCount &+= 1
            $0.pointee.clockReadCount &+= 1
            return DispatchTime.now().uptimeNanoseconds
        }
        var stat = DUFileStatInformation()
        let answered = byNameFault?(record.name) != true && record.name.withUTF16Units {
            du_windows_query_stat_by_name(
                parent.lease.value, $0.baseAddress, ULONG(record.name.byteCount), &stat
            ) >= 0
        }
        // Windows can answer this query with eight bytes of the file's
        // contents as its allocation when a compressed file is small enough
        // to be kept in its MFT record, at most 4,096 bytes. A sparse file's
        // allocation is stored in the same field.
        let needsHandle = answered && stat.endOfFile < 4_096
            && (record.attributes | UInt32(stat.fileAttributes))
                & UInt32(FILE_ATTRIBUTE_COMPRESSED | FILE_ATTRIBUTE_SPARSE_FILE) != 0
        let succeeded = answered && (needsHandle || stat.allocationSize >= 0)
        if let startedAt, let attribution {
            if succeeded {
                attribution.pointee.byNameQuerySuccessCount &+= 1
            } else {
                attribution.pointee.byNameQueryFailureCount &+= 1
                attribution.pointee.byNameFallbackCount &+= 1
            }
            attribution.pointee.clockReadCount &+= 1
            attribution.pointee.byNameQueryNanoseconds &+=
                DispatchTime.now().uptimeNanoseconds - startedAt
        }
        guard succeeded else { return nil }
        if needsHandle {
            // The same query on an open handle gives the right allocation.
            guard let handle = try? openRelative(
                parent: parent.lease.value,
                component: record.name,
                isDirectory: false,
                attribution: attribution,
                purpose: .entry
            ) else { return nil }
            defer { closeHandle(handle, attribution: attribution) }
            guard let opened = queryStat(handle, attribution: attribution),
                  opened.allocationSize >= 0 else { return nil }
            stat = opened
        }
        // Listed as no reparse point, the entry is on its folder's volume;
        // an object put in its place since fails the caller's identity check.
        return WindowsHandleMetadata(
            identity: WindowsFileIdentity(
                volumeSerialNumber: parent.identity.volumeSerialNumber,
                fileIDHigh: 0,
                fileIDLow: UInt64(bitPattern: stat.fileID)
            ),
            allocation: UInt64(stat.allocationSize),
            linkCount: UInt32(stat.numberOfLinks),
            isDirectory: stat.fileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0,
            isDeletePending: false
        )
    }

    /// The handle's `FileStatInformation`, or nil when the query fails, so
    /// the caller falls back to the identity and standard queries, which
    /// report any real failure as before.
    private func queryStat(
        _ handle: HANDLE,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) -> DUFileStatInformation? {
        let startedAt = attribution.map {
            $0.pointee.statQueryCallCount &+= 1
            $0.pointee.clockReadCount &+= 1
            return DispatchTime.now().uptimeNanoseconds
        }
        var stat = DUFileStatInformation()
        let succeeded = du_windows_query_stat(handle, &stat) >= 0
        if let startedAt, let attribution {
            if succeeded {
                attribution.pointee.statQuerySuccessCount &+= 1
            } else {
                attribution.pointee.statQueryFailureCount &+= 1
            }
            attribution.pointee.clockReadCount &+= 1
            attribution.pointee.statQueryNanoseconds &+=
                DispatchTime.now().uptimeNanoseconds - startedAt
        }
        return succeeded ? stat : nil
    }

    /// The handle's file ID and the allocation its standard query reports,
    /// by one `FileAllInformation` query, or nil when it fails. On an NTFS
    /// folder that allocation is its index's: `FileStatInformation` reports
    /// 0 for a folder whose index is not loaded (6,792 of 183,101 folders
    /// under C:\Windows), as the by-name query does.
    private func queryFolderMeasure(
        _ handle: HANDLE,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) -> (fileID: UInt64, allocation: UInt64)? {
        let startedAt = attribution.map {
            $0.pointee.folderMeasureQueryCallCount &+= 1
            $0.pointee.clockReadCount &+= 1
            return DispatchTime.now().uptimeNanoseconds
        }
        var fileID: Int64 = 0
        var allocation: Int64 = 0
        let succeeded = du_windows_query_id_and_allocation(handle, &fileID, &allocation) >= 0
            && allocation >= 0
        if let startedAt, let attribution {
            if succeeded {
                attribution.pointee.folderMeasureQuerySuccessCount &+= 1
            } else {
                attribution.pointee.folderMeasureQueryFailureCount &+= 1
            }
            attribution.pointee.clockReadCount &+= 1
            attribution.pointee.folderMeasureQueryNanoseconds &+=
                DispatchTime.now().uptimeNanoseconds - startedAt
        }
        return succeeded ? (UInt64(bitPattern: fileID), UInt64(allocation)) : nil
    }

    func queryIdentity(
        _ handle: HANDLE,
        fileSystem: WindowsFileSystemKind,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) throws -> WindowsFileIdentity {
        let identity: WindowsFileIdentity
        let identityStartedAt = attribution.map {
            $0.pointee.identityQueryCallCount &+= 1
            if fileSystem != .ntfs {
                $0.pointee.legacyIdentityQueryCount &+= 1
            }
            $0.pointee.clockReadCount &+= 1
            return DispatchTime.now().uptimeNanoseconds
        }
        switch fileSystem {
        case .ntfs:
            var id = FILE_ID_INFO()
            guard GetFileInformationByHandleEx(
                handle,
                FileIdInfo,
                &id,
                DWORD(MemoryLayout.size(ofValue: id))
            ) else {
                finishIdentityQuery(
                    startedAt: identityStartedAt,
                    attribution: attribution,
                    succeeded: false
                )
                throw WindowsAdapterError.io(
                    operation: "query file identity",
                    code: WindowsErrorMapper.code(GetLastError())
                )
            }
            do {
                identity = try withUnsafeBytes(of: &id.FileId.Identifier) {
                    try WindowsFileIdentity.ntfs(
                        volumeSerialNumber: UInt64(id.VolumeSerialNumber),
                        identifierBytes: UnsafeRawBufferPointer(rebasing: $0.prefix(16))
                    )
                }
            } catch {
                finishIdentityQuery(
                    startedAt: identityStartedAt,
                    attribution: attribution,
                    succeeded: false
                )
                throw WindowsAdapterError.adapterInvariant
            }
        case .exFAT, .fat32, .network:
            var legacy = BY_HANDLE_FILE_INFORMATION()
            guard GetFileInformationByHandle(handle, &legacy) else {
                finishIdentityQuery(
                    startedAt: identityStartedAt,
                    attribution: attribution,
                    succeeded: false
                )
                throw WindowsAdapterError.io(
                    operation: "query FAT-family file identity",
                    code: WindowsErrorMapper.code(GetLastError())
                )
            }
            identity = WindowsFileIdentity.legacy(
                volumeSerialNumber: legacy.dwVolumeSerialNumber,
                fileIndexHigh: legacy.nFileIndexHigh,
                fileIndexLow: legacy.nFileIndexLow
            )
        }
        finishIdentityQuery(
            startedAt: identityStartedAt,
            attribution: attribution,
            succeeded: true
        )
        return identity
    }

    private func finishIdentityQuery(
        startedAt: UInt64?,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?,
        succeeded: Bool
    ) {
        guard let startedAt, let attribution else { return }
        if succeeded {
            attribution.pointee.identityQuerySuccessCount &+= 1
        } else {
            attribution.pointee.identityQueryFailureCount &+= 1
        }
        attribution.pointee.clockReadCount &+= 1
        attribution.pointee.identityQueryNanoseconds &+=
            DispatchTime.now().uptimeNanoseconds - startedAt
    }

    private func finishStandardQuery(
        startedAt: UInt64?,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?,
        succeeded: Bool
    ) {
        guard let startedAt, let attribution else { return }
        if succeeded {
            attribution.pointee.standardQuerySuccessCount &+= 1
        } else {
            attribution.pointee.standardQueryFailureCount &+= 1
        }
        attribution.pointee.clockReadCount &+= 1
        attribution.pointee.standardQueryNanoseconds &+=
            DispatchTime.now().uptimeNanoseconds - startedAt
    }

    /// The handle's normalized path on its volume GUID; a share has none, so
    /// its object is named by server and share (`\\?\UNC\server\share\…`),
    /// whether it was reached through a drive letter or a UNC path.
    func canonicalPath(_ handle: HANDLE) throws -> WindowsCanonicalPath {
        do {
            return try WindowsCanonicalPath(utf16: finalPath(handle, volumeName: DWORD(VOLUME_NAME_GUID)))
        } catch {
            guard let share = try? finalPath(handle, volumeName: DWORD(VOLUME_NAME_DOS)),
                  share.starts(with: Array("\\\\?\\UNC\\".utf16)) else { throw error }
            return try WindowsCanonicalPath(utf16: share)
        }
    }

    private func finalPath(_ handle: HANDLE, volumeName: DWORD) throws -> [UInt16] {
        var capacity = 512
        while capacity <= 32_768 {
            var buffer = [WCHAR](repeating: 0, count: capacity)
            let length = buffer.withUnsafeMutableBufferPointer {
                GetFinalPathNameByHandleW(
                    handle,
                    $0.baseAddress,
                    DWORD($0.count),
                    DWORD(FILE_NAME_NORMALIZED) | volumeName
                )
            }
            guard length != 0 else {
                throw WindowsAdapterError.io(
                    operation: "resolve normalized handle path",
                    code: WindowsErrorMapper.code(GetLastError())
                )
            }
            if Int(length) < capacity {
                return Array(buffer.prefix(Int(length)))
            }
            capacity = Int(length) + 1
        }
        throw WindowsAdapterError.adapterInvariant
    }

    private func streamAllocation(
        _ handle: HANDLE,
        fallback: UInt64,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?,
        streamScratch: WindowsStreamBufferScratch?
    ) throws -> UInt64 {
        if let streamScratch {
            if streamScratch.useCount > 0 {
                attribution?.pointee.streamBufferReuseCount &+= 1
            }
            streamScratch.useCount &+= 1
            return try queryStreamAllocation(
                handle,
                fallback: fallback,
                buffer: &streamScratch.buffer,
                attribution: attribution
            )
        }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        attribution?.pointee.streamBufferAllocationCount &+= 1
        attribution?.pointee.streamBufferAllocationBytes &+= 4_096
        return try queryStreamAllocation(
            handle,
            fallback: fallback,
            buffer: &buffer,
            attribution: attribution
        )
    }

    private func queryStreamAllocation(
        _ handle: HANDLE,
        fallback: UInt64,
        buffer: inout [UInt8],
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) throws -> UInt64 {
        while buffer.count <= 8 * 1_024 * 1_024 {
            attribution?.pointee.streamMaximumBufferBytes = max(
                attribution?.pointee.streamMaximumBufferBytes ?? 0,
                UInt64(buffer.count)
            )
            let queryStartedAt = attribution.map {
                $0.pointee.streamQueryCallCount &+= 1
                $0.pointee.clockReadCount &+= 1
                return DispatchTime.now().uptimeNanoseconds
            }
            if GetFileInformationByHandleEx(handle, FileStreamInfo, &buffer, DWORD(buffer.count)) {
                finishStreamQuery(
                    startedAt: queryStartedAt,
                    attribution: attribution
                )
                attribution?.pointee.streamQuerySuccessCount &+= 1
                let parseStartedAt = attribution.map {
                    $0.pointee.clockReadCount &+= 1
                    return DispatchTime.now().uptimeNanoseconds
                }
                do {
                    let allocation = try WindowsBufferParser.streamAllocation(
                        buffer,
                        fallback: fallback
                    )
                    finishStreamParse(
                        startedAt: parseStartedAt,
                        attribution: attribution
                    )
                    return allocation
                } catch {
                    attribution?.pointee.streamParseFailureCount &+= 1
                    finishStreamParse(
                        startedAt: parseStartedAt,
                        attribution: attribution
                    )
                    throw error
                }
            }
            finishStreamQuery(
                startedAt: queryStartedAt,
                attribution: attribution
            )
            let code = GetLastError()
            if code == DWORD(ERROR_HANDLE_EOF) {
                attribution?.pointee.streamQueryEndFallbackCount &+= 1
                return fallback
            }
            guard code == DWORD(ERROR_MORE_DATA) || code == DWORD(ERROR_INSUFFICIENT_BUFFER) else {
                attribution?.pointee.streamQueryFailureCount &+= 1
                throw WindowsAdapterError.io(operation: "query stream allocation", code: WindowsErrorMapper.code(code))
            }
            attribution?.pointee.streamQueryRetryCount &+= 1
            attribution?.pointee.streamBufferGrowthCount &+= 1
            attribution?.pointee.streamBufferAllocationCount &+= 1
            attribution?.pointee.streamBufferAllocationBytes &+=
                UInt64(buffer.count * 2)
            // Unzeroed, as the reused scratch is: a successful query writes
            // the records the parser reads.
            buffer = [UInt8](unzeroedCount: buffer.count * 2)
        }
        throw WindowsAdapterError.adapterInvariant
    }

    private func finishStreamQuery(
        startedAt: UInt64?,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) {
        guard let startedAt, let attribution else { return }
        attribution.pointee.clockReadCount &+= 1
        attribution.pointee.streamQueryNanoseconds &+=
            DispatchTime.now().uptimeNanoseconds - startedAt
    }

    private func finishStreamParse(
        startedAt: UInt64?,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) {
        guard let startedAt, let attribution else { return }
        attribution.pointee.clockReadCount &+= 1
        attribution.pointee.streamParseNanoseconds &+=
            DispatchTime.now().uptimeNanoseconds - startedAt
    }

    /// The listing's next block of at most `limit` records, their names
    /// packed into `names` at `spans`, one span per record. Each call's names
    /// are copied out as it is parsed, so no record holds the listing buffer
    /// and every call reuses it. Records a query returns past
    /// `limit` wait in `reader` for the next block, so every block but the
    /// last holds exactly `limit`.
    private func enumerateRecords(
        _ directory: WindowsDirectoryHandle,
        reader: inout WindowsDirectoryReader,
        limit: Int,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?,
        rejectedNames: inout Int,
        names: inout PackedNameScratch,
        spans: inout [NameSpan]
    ) throws -> [WindowsDirectoryRecord] {
        var result: [WindowsDirectoryRecord] = []
        // Points each record at its name's copy, once all are copied.
        func placed() -> [WindowsDirectoryRecord] {
            let packed = names.buffer
            for index in result.indices {
                let span = spans[index]
                result[index].name = WindowsRawComponent(copied: packed[
                    span.comparisonStart ..< span.comparisonStart + Int(span.comparisonCount)
                ])
            }
            return result
        }
        // Keeps records past `limit` for the next block, with their names,
        // then copies out the names of the records from `start` on.
        func pack(from start: Int) {
            if result.count > limit {
                reader.carried = Array(result[limit...])
                result.removeSubrange(limit...)
            }
            spans.reserveCapacity(result.capacity)
            for index in start ..< result.count {
                spans.append(result[index].name.withUTF16Units { names.append(utf16: $0) })
                result[index].name = WindowsRawComponent(copied: [])
            }
        }
        if !reader.carried.isEmpty {
            swap(&result, &reader.carried)
            pack(from: 0)
        }
        if reader.restarts {
            attribution?.pointee.directoryBufferAllocationCount &+= 1
        }
        while result.count < limit, !reader.ended {
            if Task.isCancelled {
                reader.ended = true
                break
            }
            // A call that writes nothing then parses as it did into a new
            // zeroed buffer: the parser reads only the first record header,
            // at most 104 bytes (FileIdBothDirectoryInfo's), before a zero
            // NextEntryOffset ends it.
            reader.buffer.replaceSubrange(0 ..< 104, with: repeatElement(0, count: 104))
            let infoClass: FILE_INFO_BY_HANDLE_CLASS
            switch directory.fileSystem {
            case .ntfs:
                infoClass = reader.restarts
                    ? FileIdExtdDirectoryRestartInfo
                    : FileIdExtdDirectoryInfo
            case .exFAT, .fat32, .network:
                infoClass = reader.restarts
                    ? FileIdBothDirectoryRestartInfo
                    : FileIdBothDirectoryInfo
            }
            reader.restarts = false
            let queryStartedAt = attribution.map {
                $0.pointee.directoryQueryCallCount &+= 1
                if directory.fileSystem != .ntfs {
                    $0.pointee.legacyDirectoryQueryCount &+= 1
                }
                $0.pointee.directoryQueryBufferBytes &+= UInt64(reader.buffer.count)
                $0.pointee.clockReadCount &+= 1
                return DispatchTime.now().uptimeNanoseconds
            }
            if GetFileInformationByHandleEx(
                directory.lease.value,
                infoClass,
                &reader.buffer,
                DWORD(reader.buffer.count)
            ) {
                finishDirectoryQuery(
                    startedAt: queryStartedAt,
                    attribution: attribution
                )
                attribution?.pointee.directoryQuerySuccessCount &+= 1
                let parseStartedAt = attribution.map {
                    $0.pointee.clockReadCount &+= 1
                    return DispatchTime.now().uptimeNanoseconds
                }
                do {
                    let start = result.count
                    let batch = try directory.fileSystem == .ntfs
                        ? WindowsBufferParser.directoryRecordBatch(reader.buffer, into: &result)
                        : WindowsBufferParser.legacyDirectoryRecordBatch(reader.buffer, into: &result)
                    attribution?.pointee.parsedRecordCount &+=
                        UInt64(result.count - start)
                    pack(from: start)
                    rejectedNames += batch.rejectedNames
                    attribution?.pointee.directoryParsedBytes &+=
                        UInt64(batch.parsedBytes)
                    attribution?.pointee.maximumDirectoryParsedBytes = max(
                        attribution?.pointee.maximumDirectoryParsedBytes ?? 0,
                        UInt64(batch.parsedBytes)
                    )
                    finishDirectoryParse(
                        startedAt: parseStartedAt,
                        attribution: attribution
                    )
                }
                catch {
                    attribution?.pointee.directoryParseFailureCount &+= 1
                    finishDirectoryParse(
                        startedAt: parseStartedAt,
                        attribution: attribution
                    )
                    throw WindowsAdapterError.adapterInvariant
                }
                continue
            }
            finishDirectoryQuery(
                startedAt: queryStartedAt,
                attribution: attribution
            )
            let code = GetLastError()
            if code == DWORD(ERROR_NO_MORE_FILES) {
                attribution?.pointee.directoryQueryEndCount &+= 1
                reader.ended = true
                break
            }
            attribution?.pointee.directoryQueryFailureCount &+= 1
            throw WindowsAdapterError.io(operation: "enumerate directory", code: WindowsErrorMapper.code(code))
        }
        return placed()
    }

    private func finishDirectoryQuery(
        startedAt: UInt64?,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) {
        guard let startedAt, let attribution else { return }
        attribution.pointee.clockReadCount &+= 1
        attribution.pointee.directoryQueryNanoseconds &+=
            DispatchTime.now().uptimeNanoseconds - startedAt
    }

    private func finishDirectoryParse(
        startedAt: UInt64?,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) {
        guard let startedAt, let attribution else { return }
        attribution.pointee.clockReadCount &+= 1
        attribution.pointee.directoryParseNanoseconds &+=
            DispatchTime.now().uptimeNanoseconds - startedAt
    }

    /// The kind and media class of the volume holding the root at `path`: a
    /// supported local volume, or an SMB share, which is non-local; any
    /// other volume throws `unsupportedMetricSource`.
    func validateSupportedVolume(
        handle: HANDLE,
        path: String
    ) throws -> (fileSystem: WindowsFileSystemKind, mediaClass: ScanMediaClass) {
        let name = try volumeFileSystemName(handle)
        var volumePath = [WCHAR](repeating: 0, count: 512)
        let pathOK = path.withWindowsWideString { input in
            volumePath.withUnsafeMutableBufferPointer {
                GetVolumePathNameW(input, $0.baseAddress, DWORD($0.count))
            }
        }
        guard pathOK else { throw WindowsAdapterError.unsupportedMetricSource }
        let driveType = networkSeam != nil ? UINT(DRIVE_REMOTE)
            : volumePath.withUnsafeBufferPointer { GetDriveTypeW($0.baseAddress) }
        guard let fileSystem = WindowsVolumeCapability.scanRootKind(
            name: name,
            driveType: driveType
        ) else {
            throw WindowsAdapterError.unsupportedMetricSource
        }
        if fileSystem == .network { return (fileSystem, .nonLocal) }
        let mediaClass = switch mediaClassificationStrategy {
        case .automatic:
            queryMediaClass(volumePath: volumePath)
        case .localUnknownControl:
            ScanMediaClass.localUnknown
        }
        return (fileSystem, mediaClass)
    }

    /// The filesystem name of the volume holding `handle`.
    private func volumeFileSystemName(_ handle: HANDLE) throws -> String {
        var fileSystem = [WCHAR](repeating: 0, count: 32)
        var flags: DWORD = 0
        let volumeOK = fileSystem.withUnsafeMutableBufferPointer {
            GetVolumeInformationByHandleW(
                handle, nil, 0, nil, nil, &flags, $0.baseAddress, DWORD($0.count)
            )
        }
        guard volumeOK else {
            throw WindowsAdapterError.io(operation: "query volume", code: WindowsErrorMapper.code(GetLastError()))
        }
        return String(decoding: fileSystem.prefix { $0 != 0 }, as: UTF16.self)
    }

    /// The filesystem of the volume whose root a mount-point entry reached,
    /// queried from that volume's own handle and held to the rule a scan
    /// root must pass; an unsupported one throws `unsupportedMetricSource`.
    private func mountedVolumeFileSystem(
        _ handle: HANDLE,
        root: WindowsCanonicalPath,
        name: WindowsRawComponent
    ) throws -> WindowsFileSystemKind {
        let volume: (fileSystemName: String, driveType: UINT)
        if let standIn = reparseFollowSeam?.mountedVolume(name) {
            volume = standIn
        } else {
            // The volume root path GetDriveTypeW takes: \\?\Volume{GUID}\
            let rootPath = Array("\\\\?\\".utf16) + root.volume + [0x005c, 0]
            volume = (
                try volumeFileSystemName(handle),
                rootPath.withUnsafeBufferPointer { GetDriveTypeW($0.baseAddress) }
            )
        }
        guard let fileSystem = WindowsVolumeCapability.fileSystemKind(
            name: volume.fileSystemName,
            driveType: volume.driveType
        ) else {
            throw WindowsAdapterError.unsupportedMetricSource
        }
        return fileSystem
    }

    private func queryMediaClass(volumePath: [WCHAR]) -> ScanMediaClass {
        var volumeName = [WCHAR](repeating: 0, count: 64)
        let nameOK = volumePath.withUnsafeBufferPointer { input in
            volumeName.withUnsafeMutableBufferPointer { output in
                GetVolumeNameForVolumeMountPointW(
                    input.baseAddress,
                    output.baseAddress,
                    DWORD(output.count)
                )
            }
        }
        guard nameOK else { return .localUnknown }
        var devicePath = String(
            decoding: volumeName.prefix { $0 != 0 },
            as: UTF16.self
        )
        guard devicePath.hasSuffix("\\") else { return .localUnknown }
        devicePath.removeLast()
        let volumeHandle = devicePath.withWindowsWideString {
            CreateFileW(
                $0,
                0,
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                0,
                nil
            )
        }
        guard volumeHandle != INVALID_HANDLE_VALUE, let volumeHandle else {
            return .localUnknown
        }
        defer { CloseHandle(volumeHandle) }

        var query = [UInt8](repeating: 0, count: 12)
        query[0] = 7 // StorageDeviceSeekPenaltyProperty
        var descriptor = [UInt8](repeating: 0, count: 64)
        var returned: DWORD = 0
        let queryOK = query.withUnsafeMutableBytes { input in
            descriptor.withUnsafeMutableBytes { output in
                DeviceIoControl(
                    volumeHandle,
                    0x002d_1400, // IOCTL_STORAGE_QUERY_PROPERTY
                    input.baseAddress,
                    DWORD(input.count),
                    output.baseAddress,
                    DWORD(output.count),
                    &returned,
                    nil
                )
            }
        }
        guard queryOK else { return .localUnknown }
        return WindowsVolumeCapability.mediaClass(
            seekPenaltyDescriptor: descriptor,
            bytesReturned: Int(returned)
        )
    }

    /// What the link opened (not followed) by `handle` points at, from its
    /// reparse data: a permitted target, a refused one, or unreadable data.
    private func linkTarget(_ handle: HANDLE, name: WindowsRawComponent) -> WindowsLinkTarget {
        if reparseFollowSeam?.fault(name, .readReparse) != nil { return .unreadable }
        let data: [UInt8]
        if let standIn = reparseFollowSeam?.reparseData(name) {
            data = standIn
        } else {
            // The data is read where the call wrote it: the buffer is not
            // zeroed first, and holds only the bytes returned, with no copy.
            let capacity = 16 * 1_024
            var read = false
            data = [UInt8](unsafeUninitializedCapacity: capacity) { output, count in
                var returned: DWORD = 0
                read = DeviceIoControl(
                    handle,
                    0x0009_00A8, // FSCTL_GET_REPARSE_POINT
                    nil,
                    0,
                    output.baseAddress,
                    DWORD(capacity),
                    &returned,
                    nil
                )
                count = read ? Int(returned) : 0
            }
            guard read else { return .unreadable }
        }
        return WindowsReparseTarget.target(data).map(WindowsLinkTarget.permitted) ?? .refused
    }

    /// Opens the target of a link whose reparse data names `target`, from
    /// the folder holding the link. No open follows a reparse point: each
    /// component opens as itself, and a link met on the way is read, checked
    /// and resolved like the first, at most 63 times (the most Windows
    /// resolves in one path; a cycle ends there). A hop off local storage
    /// throws `WindowsReparseRefused` before anything opens through it.
    // simplified: every folder on the way opens with list access, so a
    // target under a folder the user may not list fails here, where an
    // open that followed links would pass through it; opening the folders
    // on the way for attributes only would lift that.
    private func openLinkTarget(
        _ target: WindowsReparseTarget.Target,
        from linkFolder: HANDLE,
        isDirectory: Bool,
        attribution: UnsafeMutablePointer<WindowsScannerAttributionSnapshot>?
    ) throws -> HANDLE {
        // The next component opens in `folder`: the caller's until the walk
        // opens one of its own, which it owns from then on.
        var folder = linkFolder
        var owned: HANDLE?
        defer { if let owned { CloseHandle(owned) } }
        func enter(_ handle: HANDLE) {
            if let owned { CloseHandle(owned) }
            owned = handle
            folder = handle
        }
        var hop: WindowsReparseTarget.Target? = target
        var hops = 0
        var pending: [[UInt16]] = []
        while true {
            if let next = hop {
                hop = nil
                hops += 1
                guard hops <= 63 else {
                    // ERROR_CANT_RESOLVE_FILENAME, as the system reports it.
                    throw WindowsAdapterError.io(operation: "open relative entry", code: 1_921)
                }
                switch next {
                case let .relative(rooted: false, up: 0, components: components) where !components.isEmpty:
                    pending = components + pending
                case let .relative(rooted, up, components):
                    // From the link's own folder, as the system names it.
                    let path = try canonicalPath(folder)
                    enter(try openVolumeRoot(path.volume))
                    pending = (rooted ? [] : Array(path.components.dropLast(up))) + components + pending
                case let .drive(letter, components):
                    guard let volume = localVolume(letter: letter) else { throw WindowsReparseRefused() }
                    enter(try openVolumeRoot(volume))
                    pending = components + pending
                case let .volume(name, components):
                    enter(try openVolumeRoot(name))
                    pending = components + pending
                }
            }
            guard !pending.isEmpty else { break }
            let name = pending.removeFirst()
            // Windows is little-endian: the units' bytes are UTF-16LE.
            let component = try WindowsRawComponent(utf16LE: name.withUnsafeBytes { Array($0) })
            let child = try openRelative(
                parent: folder,
                component: component,
                isDirectory: pending.isEmpty ? isDirectory : true,
                attribution: attribution,
                purpose: .reparseFollow
            )
            guard let tag = WindowsAttributeTag.query(child) else {
                let code = GetLastError()
                CloseHandle(child)
                throw WindowsAdapterError.io(operation: "query reparse tag", code: WindowsErrorMapper.code(code))
            }
            // Only a name surrogate (a link or mount point) redirects a
            // path; any other reparse point is a folder like the rest.
            guard tag.FileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0,
                  tag.ReparseTag & 0x2000_0000 != 0 else {
                enter(child)
                continue
            }
            defer { CloseHandle(child) }
            switch linkTarget(child, name: component) {
            case .unreadable:
                throw WindowsAdapterError.unsupportedMetricSource
            case .refused:
                throw WindowsReparseRefused()
            case let .permitted(next):
                hop = next
            }
        }
        guard let reached = owned else { throw WindowsAdapterError.adapterInvariant }
        owned = nil
        return reached
    }

    /// For an inspection walk: follows the link or mount point `link` (open
    /// as itself, in `folder`), which the scan followed to `hop.target`, with
    /// the scan's checks: the reparse data and every hop must be local, then
    /// a link's target must lie in `containment`, and a mount's must still be
    /// a volume root a scan could start on. The folder reached must be the
    /// one the scan reached, so a retargeted link or mount is refused.
    func followScanned(
        link: HANDLE,
        state linkState: WindowsObjectState,
        name: WindowsRawComponent,
        in folder: HANDLE,
        hop: WindowsFollowedLineage.Hop,
        containment: WindowsCanonicalPath,
        fileSystem: WindowsFileSystemKind
    ) throws -> (
        target: WindowsHandleLease,
        state: WindowsObjectState,
        fileSystem: WindowsFileSystemKind,
        containment: WindowsCanonicalPath
    ) {
        guard case let .permitted(target) = linkTarget(link, name: name) else {
            throw WindowsAdapterError.rootReplaced
        }
        let reached: WindowsHandleLease
        do {
            reached = WindowsHandleLease(try openLinkTarget(target, from: folder, isDirectory: true, attribution: nil))
        } catch is WindowsReparseRefused {
            throw WindowsAdapterError.rootReplaced
        }
        let path = try canonicalPath(reached.value)
        // Classified as the scan classifies a mount-point entry.
        let crossesMount = linkState.reparseTag == UInt32(IO_REPARSE_TAG_MOUNT_POINT)
            && (path.isVolumeRoot || reparseFollowSeam?.mountedVolume(name) != nil)
        guard crossesMount == hop.crossesMount, crossesMount || containment.contains(path) else {
            throw WindowsAdapterError.rootReplaced
        }
        let reachedFileSystem = crossesMount
            ? try mountedVolumeFileSystem(reached.value, root: path, name: name)
            : fileSystem
        let state = try objectState(reached.value, fileSystem: reachedFileSystem)
        guard state.identity == hop.target, state.isDirectory, !state.isDeletePending else {
            throw WindowsAdapterError.rootReplaced
        }
        return (reached, state, reachedFileSystem, crossesMount ? path : containment)
    }

    /// The volume a drive letter names (`Volume{GUID}`), only when the letter
    /// is a local fixed or removable volume; nil for anything else, such as
    /// a mapped network drive, a SUBST folder or an unused letter. Decided
    /// before the adapter opens anything on the drive.
    private func localVolume(letter: UInt16) -> [UInt16]? {
        let upper = (0x61...0x7A).contains(letter) ? letter - 0x20 : letter
        let root: [WCHAR] = [upper, 0x3A, 0x5C, 0]
        let driveType = reparseFollowSeam?.driveType(upper)
            ?? root.withUnsafeBufferPointer { GetDriveTypeW($0.baseAddress) }
        guard driveType == UINT(DRIVE_FIXED) || driveType == UINT(DRIVE_REMOVABLE) else { return nil }
        // \\?\Volume{GUID}\ from the mount manager; a SUBST drive has none.
        var name = [WCHAR](repeating: 0, count: 64)
        let named = root.withUnsafeBufferPointer { input in
            name.withUnsafeMutableBufferPointer {
                GetVolumeNameForVolumeMountPointW(input.baseAddress, $0.baseAddress, DWORD($0.count))
            }
        }
        let prefix: [WCHAR] = Array("\\\\?\\".utf16)
        let units = name.prefix { $0 != 0 }
        guard named, units.starts(with: prefix) else { return nil }
        return Array(units.dropFirst(prefix.count).prefix { $0 != 0x5C })
    }

    /// Opens the root folder of the volume named `Volume{GUID}` for listing.
    private func openVolumeRoot(_ volume: [UInt16]) throws -> HANDLE {
        let path: [WCHAR] = Array("\\\\?\\".utf16) + volume + [0x5C, 0]
        let handle = path.withUnsafeBufferPointer {
            CreateFileW(
                $0.baseAddress,
                DWORD(FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw WindowsAdapterError.io(operation: "open volume root", code: WindowsErrorMapper.code(GetLastError()))
        }
        return handle
    }

    /// Throws the error the test seam injects for this entry's step.
    private func seamFault(
        _ name: WindowsRawComponent,
        _ step: WindowsReparseFollowSeam.Step,
        operation: String
    ) throws {
        if let code = reparseFollowSeam?.fault(name, step) {
            throw WindowsAdapterError.io(operation: operation, code: code)
        }
    }

    /// The issue a network scan's failed read reports once the share is
    /// lost; nil for any other failure, or on a local volume.
    private func networkIssue(_ error: WindowsAdapterError, _ connection: WindowsNetworkConnection?) -> EntryIssue? {
        guard let connection, case let .io(_, code) = error else { return nil }
        return connection.issue(for: code)
    }

    private func portableIssue(_ error: WindowsAdapterError) -> EntryIssue {
        switch error {
        case .authorizationDenied: .permissionDenied
        case .rootUnavailable, .rootReplaced: .vanishedOrReplaced
        case .unsupportedMetricSource, .unsupportedRootKind, .invalidRoot, .adapterInvariant:
            .unsupportedMetadata
        case let .io(_, code): WindowsErrorMapper.entryIssue(code: code)
        }
    }

    private func rootError(_ code: DWORD) -> WindowsAdapterError {
        switch code {
        case DWORD(ERROR_ACCESS_DENIED), DWORD(ERROR_PRIVILEGE_NOT_HELD): .authorizationDenied
        case DWORD(ERROR_FILE_NOT_FOUND), DWORD(ERROR_PATH_NOT_FOUND): .rootUnavailable
        default: .io(operation: "open root", code: WindowsErrorMapper.code(code))
        }
    }

    private func scanStartError(_ error: WindowsAdapterError) -> ScanStartError {
        switch error {
        case .invalidRoot: .invalidOrExpiredRootToken
        case .unsupportedRootKind: .unsupportedRootKind
        case .authorizationDenied: .authorizationFailure
        case .unsupportedMetricSource: .unsupportedMetricSource
        case .rootUnavailable, .rootReplaced: .unavailableRoot
        // People read the Windows error that stopped the root opening.
        case .adapterInvariant, .io: .unavailableRootDetail(error.productMessage)
        }
    }

    /// The start error for a root that failed to open with `code`, as an
    /// ordinary scan reports it; the MFT route's root open reports the same.
    package func rootOpenStartError(_ code: DWORD) -> ScanStartError {
        scanStartError(rootError(code))
    }

    private func isRecallMarked(_ attributes: UInt32) -> Bool {
        let recallOnOpen: UInt32 = 0x0004_0000
        let recallOnDataAccess: UInt32 = 0x0040_0000
        return attributes & (UInt32(FILE_ATTRIBUTE_OFFLINE) | recallOnOpen | recallOnDataAccess) != 0
    }

    private func rootDisplayName(_ path: String) -> String {
        let component = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last
        return component.map(String.init) ?? path
    }
}

extension String {
    func withWindowsWideString<Result>(_ body: (UnsafePointer<WCHAR>) throws -> Result) rethrows -> Result {
        var units = Array(utf16)
        units.append(0)
        return try units.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}

// MARK: - Size-relevant staleness

/// A change source's buffers for its restats: the NT path's units and the
/// stream query's buffer, held for the source's life instead of made for each
/// notice. The scanner restats one path at a time; the lock keeps
/// that so.
final class WindowsRestatScratch: Sendable {
    struct Buffers {
        var units: [UInt16] = []
        let stream = WindowsStreamBufferScratch()
    }

    let buffers = Mutex(Buffers())
}

/// How a failed re-stat open reads: gone, or unmeasurable.
enum WindowsRestatPolicy {
    /// NT statuses, not Win32 errors: Win32 folds a delete-pending entry into
    /// `ERROR_ACCESS_DENIED`, which would read as unmeasurable.
    static func openFailure(_ status: UInt32) -> SnapshotRestat {
        switch status {
        case 0xC000_0034, // STATUS_OBJECT_NAME_NOT_FOUND
             0xC000_003A, // STATUS_OBJECT_PATH_NOT_FOUND
             0xC000_000F, // STATUS_NO_SUCH_FILE
             0xC000_0056, // STATUS_DELETE_PENDING
             0xC000_0103: // STATUS_NOT_A_DIRECTORY: a component is now a file
            .notFound
        default:
            .failed
        }
    }

    /// The NT object path, which has no `MAX_PATH` limit.
    static func ntPath(_ path: String) -> String {
        if path.hasPrefix(#"\\?\"#) { return #"\??\"# + path.dropFirst(4) }
        if path.hasPrefix(#"\\"#) { return #"\??\UNC\"# + path.dropFirst(2) }
        return #"\??\"# + path
    }
}

extension WindowsMetadataAdapter {
    /// A change source for an MFT scan of an NTFS path, measured as an
    /// ordinary scan would measure each changed entry.
    package func mftSnapshotChangeSource(atPath path: String) -> SnapshotInvalidationSource? {
        snapshotChangeSource(atPath: path, fileSystem: .ntfs)
    }

    /// Reveal and Open for an MFT scan: the ordinary walk from the scan
    /// root, which must still be the record the MFT scan selected
    /// (`rootReference` on `volumeSerialNumber`). MFT scans follow no links.
    package func mftInspectionResolver(
        atPath path: String,
        volumeSerialNumber: UInt64,
        rootReference: UInt64
    ) -> InspectionResolver {
        inspectionResolver(
            atPath: path,
            expectedRoot: WindowsFileIdentity(
                volumeSerialNumber: volumeSerialNumber,
                fileIDHigh: 0,
                fileIDLow: rootReference
            ),
            fileSystem: .ntfs,
            followed: WindowsFollowedLineage()
        )
    }

    func snapshotChangeSource(
        atPath path: String,
        fileSystem: WindowsFileSystemKind
    ) -> SnapshotInvalidationSource? {
        // One scratch for the source's restats, held for its life.
        let scratch = WindowsRestatScratch()
        return WindowsInvalidationMonitor.source(atPath: path) { [self] change in
            scratch.buffers.withLock {
                restat(change.displayPath, fileSystem: fileSystem, units: &$0.units, streamScratch: $0.stream)
            }
        }
    }

    /// Measures one path with the scan's open flags, classification and
    /// allocation: on NTFS, every stream of a reparse point, and otherwise a
    /// file's unnamed data, as the scan's by-name measurement gives it, and a
    /// folder's index, as its listing handle gives it.
    func restat(_ path: String, fileSystem: WindowsFileSystemKind) -> SnapshotRestat {
        var units: [UInt16] = []
        return restat(path, fileSystem: fileSystem, units: &units, streamScratch: nil)
    }

    /// `restat`, with the NT path built in `units` and the stream query in
    /// `streamScratch`, which a change source holds for its restats.
    private func restat(
        _ path: String,
        fileSystem: WindowsFileSystemKind,
        units: inout [UInt16],
        streamScratch: WindowsStreamBufferScratch?
    ) -> SnapshotRestat {
        units.removeAll(keepingCapacity: true)
        units.append(contentsOf: WindowsRestatPolicy.ntPath(path).utf16)
        guard units.count * 2 <= Int(USHORT.max) else { return .failed }
        var status: Int32 = 0
        // NtCreateFile reads the name and never writes through Buffer.
        let opened: HANDLE? = units.withUnsafeMutableBufferPointer { buffer in
            var name = UNICODE_STRING(
                Length: USHORT(buffer.count * 2),
                MaximumLength: USHORT(buffer.count * 2),
                Buffer: buffer.baseAddress
            )
            return withUnsafeMutablePointer(to: &name) { namePointer in
                var attributes = OBJECT_ATTRIBUTES(
                    Length: ULONG(MemoryLayout<OBJECT_ATTRIBUTES>.size),
                    RootDirectory: nil,
                    ObjectName: namePointer,
                    Attributes: 0,
                    SecurityDescriptor: nil,
                    SecurityQualityOfService: nil
                )
                var statusBlock = IO_STATUS_BLOCK()
                var handle: HANDLE?
                status = NtCreateFile(
                    &handle,
                    ACCESS_MASK(FILE_READ_ATTRIBUTES | SYNCHRONIZE),
                    &attributes,
                    &statusBlock,
                    nil,
                    0,
                    ULONG(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                    ULONG(FILE_OPEN),
                    fileSynchronousIONonalert | fileOpenReparsePoint | fileOpenForBackupIntent,
                    nil,
                    0
                )
                return status >= 0 ? handle : nil
            }
        }
        guard let handle = opened else {
            return WindowsRestatPolicy.openFailure(UInt32(bitPattern: status))
        }
        defer { CloseHandle(handle) }
        guard let tag = WindowsAttributeTag.query(handle) else { return .failed }
        let isDirectory = tag.FileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
        let kind: NodeKind
        let reparseKind = WindowsEntryClassifier.reparseKind(attributes: tag.FileAttributes, tag: tag.ReparseTag)
        switch reparseKind {
        case .symbolicLink:
            kind = .symbolicLink
        case .junction, .volumeMount, .cloudOrHSM, .unsupportedNameSurrogate:
            // The scan follows, bounds or omits these; one path cannot say how.
            return .failed
        case .metadataOnly, .ordinary:
            kind = isDirectory ? .directory : .regularFile
        }
        guard !isRecallMarked(tag.FileAttributes) else { return .failed }
        // A delete-pending object refuses the open above, so on this handle
        // only a deletion begun since could go unreported.
        if fileSystem == .ntfs, reparseKind == .ordinary, isDirectory,
           let measured = queryFolderMeasure(handle, attribution: nil) {
            // A folder's index, as the scan measures it on the folder's
            // listing handle.
            return .present(kind: kind, bytes: measured.allocation, sharedStorage: false)
        }
        if fileSystem == .ntfs, reparseKind == .ordinary, !isDirectory,
           let stat = queryStat(handle, attribution: nil), stat.allocationSize >= 0 {
            return .present(
                kind: kind,
                bytes: UInt64(stat.allocationSize),
                sharedStorage: stat.numberOfLinks > 1
            )
        }
        guard let metadata = try? inspect(
            handle,
            fileSystem: fileSystem,
            folderCountsStreams: reparseKind != .ordinary,
            streamScratch: streamScratch
        ) else {
            return .failed
        }
        if metadata.isDeletePending { return .notFound }
        guard let allocation = metadata.allocation else { return .failed }
        return .present(
            kind: kind,
            bytes: allocation,
            sharedStorage: !metadata.isDirectory && metadata.linkCount > 1
        )
    }
}
