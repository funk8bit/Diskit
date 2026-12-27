import CDiskitLinux
import DiskitScanner
import Glibc
import Synchronization

public enum LinuxMediaClassificationStrategy: Sendable {
    case automatic
    case localUnknownControl

    public var label: String {
        switch self {
        case .automatic: "automatic"
        case .localUnknownControl: "localUnknownControl"
        }
    }
}

/// Folder listing buffers reused across folders, as the macOS adapter's
/// `BulkBufferPool` reuses its bulk buffers: each is allocated once, not
/// zeroed, then lent to one listing at a time. The pool keeps every buffer it
/// lent, one per listing, or part of a wide folder's listing, that
/// ran at once, until the adapter is released.
///
/// A scan's listing also lends the folder's entries, with the names they
/// share, in a pooled `TraversalListing` that the scanner returns once the
/// store has copied them. The pool keeps every listing it lent
/// too: one per folder, or block of a wide folder, in flight
/// between its listing and its insertion, which is the results waiting for
/// the scanner and the one it inserts. The scanner hands out no folder while more results wait than
/// its concurrency, so that is at most twice the concurrency and one; with
/// the listing buffers, about three times the concurrency in all.
/// simplified: a wide folder's listing sends its blocks, and hands out its
/// parts, without waiting, so while the scanner inserts more
/// slowly than a folder is listed, more blocks wait, and the pool keeps a
/// listing for each; at most one per
/// `pooledEntryLimit` entries of the widest folder. Upgrade path: keep at
/// most a fixed number of listings and release the rest. A listing
/// and a scratch's pending entries keep storage for at most
/// `pooledEntryLimit` entries.
final class LinuxDirectoryBufferPool: TraversalListingPool {
    /// glibc's readdir buffer, 32 KiB wherever `st_blksize` is no larger.
    /// simplified: fixed, where glibc grows its buffer to a larger
    /// `st_blksize` (NFS and CIFS report up to 1 MiB), so a folder of more
    /// than 32 KiB of records there takes more getdents64 calls than readdir
    /// did. Upgrade path: size it from statx's `stx_blksize`, capped at 1 MiB,
    /// and pool buffers by size.
    static let capacity = 32_768
    /// Held inline, so an adapter that lists nothing costs one object.
    private let buffers = Mutex<[LinuxListingScratch]>([])
    private let listings = Mutex<[TraversalListing]>([])

    /// A pooled listing scratch with a buffer of `capacity` bytes, or a new
    /// one; nil if the buffer cannot be allocated.
    func checkOut() -> LinuxListingScratch? {
        if let scratch = buffers.withLock({ $0.popLast() }) { return scratch }
        guard let buffer = malloc(Self.capacity) else { return nil }
        return LinuxListingScratch(buffer: buffer)
    }

    /// Takes the scratch back empty, keeping its capacity.
    func checkIn(_ scratch: LinuxListingScratch) {
        _ = scratch.names.take()
        scratch.pending.removeAll(keepingCapacity: true)
        buffers.withLock { $0.append(scratch) }
    }

    /// The folder's entries, made by `transform` from the scratch's pending
    /// entries, in a pooled listing lent with the folder's names; nil for a
    /// folder without entries.
    func lend(
        _ scratch: LinuxListingScratch,
        _ transform: (LinuxEntry) -> TraversalEntry
    ) -> TraversalListing? {
        guard !scratch.pending.isEmpty else { return nil }
        let listing = listings.withLock { $0.popLast() } ?? TraversalListing()
        let names = listing.lend(from: self, names: &scratch.names)
        listing.reserveCapacity(scratch.pending.count)
        for entry in scratch.pending { listing.append(transform(entry.packing(names))) }
        return listing
    }

    func checkIn(_ listing: TraversalListing) {
        listings.withLock { $0.append(listing) }
    }
}

/// A duplicate of a wide folder's descriptor, which the parts of its listing
/// read their metadata relative to, closed once the listing and the last of
/// them have ended.
final class LinuxPartsDescriptor: Sendable {
    let descriptor: Int32

    init(_ descriptor: Int32) { self.descriptor = descriptor }

    deinit { close(descriptor) }
}

/// One listing's reusable buffers, which only the listing it is lent to uses:
/// the records buffer and, until the folder's names are packed into one
/// buffer, its raw names and entries.
final class LinuxListingScratch: @unchecked Sendable {
    let buffer: UnsafeMutableRawPointer
    var names = PackedNameScratch()
    var pending: [LinuxEntry] = []

    init(buffer: UnsafeMutableRawPointer) { self.buffer = buffer }

    deinit { free(buffer) }
}

/// A folder's records, read as glibc's readdir(3) reads them but into a lent
/// buffer, which getdents64 refills once it is read to its end. As readdir
/// does, `next()` skips a record without an inode and returns nil at the
/// folder's end with `errno` as it was, a refill that fails with ENOENT (a
/// removed folder) included; after any other failed refill it returns nil
/// with `errno` set. A record that does not fit in what the call returned is
/// refused, nil with `errno` set to `EBADMSG`.
struct LinuxDirectoryRecords {
    static let nameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
    private let descriptor: Int32
    private let buffer: UnsafeMutableRawPointer
    private var filled = 0
    private var offset = 0

    init(descriptor: Int32, buffer: UnsafeMutableRawPointer) {
        self.descriptor = descriptor
        self.buffer = buffer
    }

    mutating func next() -> UnsafePointer<dirent>? {
        while true {
            if offset >= filled {
                let saved = errno
                let count = du_linux_read_directory(descriptor, buffer, LinuxDirectoryBufferPool.capacity)
                guard count > 0 else {
                    if count == 0 || errno == ENOENT { errno = saved }
                    return nil
                }
                filled = count
                offset = 0
            }
            let record = UnsafePointer((buffer + offset).assumingMemoryBound(to: dirent.self))
            let remaining = filled - offset
            let length = remaining > Self.nameOffset ? Int(record.pointee.d_reclen) : 0
            guard length > Self.nameOffset, length <= remaining else {
                errno = EBADMSG
                return nil
            }
            offset += length
            if record.pointee.d_ino != 0 { return record }
        }
    }
}

public struct LinuxMetadataAdapter: Sendable {
    let scannerAttribution: LinuxScannerAttribution?
    let mediaClassificationStrategy: LinuxMediaClassificationStrategy
    /// Listing buffers, one per folder listed at once.
    let directoryBuffers = LinuxDirectoryBufferPool()
    /// The metadata call on an open descriptor. Tests substitute a failing one.
    var descriptorMetadata: @Sendable (Int32, UnsafeMutablePointer<DULinuxMetadata>) -> Int32 = {
        du_linux_metadata_fd($0, $1)
    }

    public init(
        scannerAttribution: LinuxScannerAttribution? = nil,
        mediaClassificationStrategy: LinuxMediaClassificationStrategy = .automatic
    ) {
        self.scannerAttribution = scannerAttribution
        self.mediaClassificationStrategy = mediaClassificationStrategy
    }

    public func resolveRoot(atPath path: String) throws -> ResolvedLinuxRoot {
        defer { scannerAttribution?.record(LinuxScannerAttributionSnapshot(rootCount: 1)) }
        let descriptor = path.withCString(du_linux_open_root)
        guard descriptor >= 0 else { throw rootError(errno) }

        do {
            let metadata = try fileMetadata(descriptor: descriptor)
            guard nodeKind(mode: metadata.mode) == .directory else {
                throw LinuxAdapterError.unsupportedRootKind
            }
            let rootDescriptor = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
            guard rootDescriptor >= 0 else {
                throw LinuxAdapterError.io(operation: "duplicate root descriptor", code: errno)
            }
            let lease = LinuxRootLease(descriptor: rootDescriptor, identity: metadata.identity)
            let handle = LinuxDirectoryHandle(
                descriptor: descriptor,
                rootLease: lease,
                path: nil,
                identity: metadata.identity
            )
            return ResolvedLinuxRoot(
                metadata: LinuxRootMetadata(
                    displayName: rootDisplayName(path),
                    reportedBytes: metadata.allocatedBytes,
                    identity: metadata.identity
                ),
                directory: handle,
                fileMetadata: metadata
            )
        } catch {
            close(descriptor)
            throw error
        }
    }

    public func enumerate(
        _ directory: LinuxDirectoryHandle,
        linkPolicy: LinkPolicy = .doNotFollow,
        mountPolicy: MountPolicy = .stayInRootScope
    ) throws -> LinuxDirectoryEnumeration<LinuxEntry> {
        try monitoredEnumeration(
            directory,
            linkPolicy: linkPolicy,
            mountPolicy: mountPolicy,
            invalidationMonitor: nil
        ) { $0 }
    }

    /// Lists `directory` as above, making each entry's result with `transform`
    /// once the folder's names are packed, so a caller that wants another
    /// type builds no further list.
    func monitoredEnumeration<Entry: Sendable>(
        _ directory: LinuxDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        invalidationMonitor: LinuxInvalidationMonitor?,
        transform: (LinuxEntry) -> Entry
    ) throws -> LinuxDirectoryEnumeration<Entry> {
        let listed = try enumerate(
            directory,
            linkPolicy: linkPolicy,
            mountPolicy: mountPolicy,
            invalidationMonitor: invalidationMonitor
        ) { scratch in
            // One buffer holds the folder's names, and the entries share it.
            let names = scratch.names.take()
            var entries: [Entry] = []
            entries.reserveCapacity(scratch.pending.count)
            for entry in scratch.pending { entries.append(transform(entry.packing(names))) }
            return entries
        }
        return LinuxDirectoryEnumeration(
            entries: listed.entries,
            issues: listed.issues,
            stageTimings: listed.stageTimings
        )
    }

    /// Lists `directory` into a pooled scratch, then makes the folder's
    /// entries with `pack` from the scratch's names and pending entries: an
    /// exactly sized array, or a listing lent to the scanner.
    /// A streaming listing may also `offer` each later full block of a wide
    /// folder as a part, which reads the block's metadata into a scratch
    /// and returns it with the time that took, for an idle worker to run;
    /// `offer` returns false when no worker takes it.
    func enumerate<Entries>(
        _ directory: LinuxDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        invalidationMonitor: LinuxInvalidationMonitor?,
        streams: Bool = false,
        deliver: (LinuxListingScratch) -> Void = { _ in },
        offer: (@escaping @Sendable () -> (LinuxListingScratch, Duration)) -> Bool = { _ in false },
        pack: (LinuxListingScratch) -> Entries
    ) throws -> (entries: Entries, issues: [LinuxEntryIssue], stageTimings: TraversalStageTimings) {
        // With attribution on, the listing counts into a sample in the frame,
        // recorded once at its end. Without it, none is made.
        guard let scannerAttribution else {
            return try list(
                directory,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                invalidationMonitor: invalidationMonitor,
                attribution: nil,
                streams: streams,
                deliver: deliver,
                offer: offer,
                pack: pack
            )
        }
        return try scannerAttribution.withSample { attribution in
            try list(
                directory,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                invalidationMonitor: invalidationMonitor,
                attribution: attribution,
                streams: streams,
                deliver: deliver,
                offer: offer,
                pack: pack
            )
        }
    }

    private func list<Entries>(
        _ directory: LinuxDirectoryHandle,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        invalidationMonitor: LinuxInvalidationMonitor?,
        attribution: UnsafeMutablePointer<LinuxScannerAttributionSnapshot>?,
        streams: Bool,
        deliver: (LinuxListingScratch) -> Void,
        offer: (@escaping @Sendable () -> (LinuxListingScratch, Duration)) -> Bool,
        pack: (LinuxListingScratch) -> Entries
    ) throws -> (entries: Entries, issues: [LinuxEntryIssue], stageTimings: TraversalStageTimings) {
        attribution?.pointee.directoryCount = 1
        let clock = ContinuousClock()
        // The listing is not timed here: the scanner times it, for a scan
        // that measures its stages, so its enumeration time is zero.
        var metadataDuration: Duration = .zero
        let reopenStartedAt = attribution.map { _ in clock.now }
        let activeDescriptor = try reopen(directory)
        defer { close(activeDescriptor) }
        try validate(directory, descriptor: activeDescriptor)
        if let reopenStartedAt, let attribution {
            attribution.pointee.clockReadCount &+= 1
            attribution.pointee.directoryReopenAndValidationNanoseconds &+=
                LinuxScannerAttributionSnapshot.nanoseconds(
                    reopenStartedAt.duration(to: clock.now)
                )
        }
        let readableStartedAt = attribution.map { _ in clock.now }
        let readableDescriptor = du_linux_open_readable_directory(activeDescriptor)
        guard readableDescriptor >= 0 else {
            throw LinuxAdapterError.io(operation: "open directory stream", code: errno)
        }
        defer { close(readableDescriptor) }
        // The listing reads into a pooled buffer, not a stream fdopendir
        // allocates for each folder; an allocation failure fails as it did.
        guard let scratch = directoryBuffers.checkOut() else {
            throw LinuxAdapterError.io(operation: "create directory stream", code: ENOMEM)
        }
        defer { directoryBuffers.checkIn(scratch) }
        var records = LinuxDirectoryRecords(descriptor: readableDescriptor, buffer: scratch.buffer)
        if let readableStartedAt, let attribution {
            attribution.pointee.clockReadCount &+= 1
            attribution.pointee.readableDirectoryOpenNanoseconds &+=
                LinuxScannerAttributionSnapshot.nanoseconds(
                    readableStartedAt.duration(to: clock.now)
                )
        }
        // A folder is watched when it is found: the root when it is resolved,
        // every other folder by its parent's listing, which covers the time
        // until this listing. The descriptor reopened here was checked to be
        // that folder, and adding the same watch again would return it
        // unchanged (inotify_add_watch(2), the same mask without
        // IN_MASK_ADD), so only a folder whose watch was not added then is
        // watched here, and only once it has opened for reading: the add
        // needs the same read permission, so a folder its first add found
        // unreadable is not tried again unless that has changed. None is
        // added, or counted, once the monitor holds a loss that ends
        // monitoring.
        if let invalidationMonitor, !directory.isWatched, invalidationMonitor.acceptsWatches {
            let watchStartedAt = attribution.map { _ in clock.now }
            invalidationMonitor.addWatch(
                descriptor: activeDescriptor,
                path: directory.path
            )
            attribution?.pointee.watchInstallCount &+= 1
            if let watchStartedAt, let attribution {
                attribution.pointee.clockReadCount &+= 1
                attribution.pointee.watchInstallNanoseconds &+=
                    LinuxScannerAttributionSnapshot.nanoseconds(
                        watchStartedAt.duration(to: clock.now)
                    )
            }
        }

        var directoryIssues: [LinuxEntryIssue] = []
        var blockCount = 0
        // Set once a wide folder has sent its first block: its later names
        // are gathered a block at a time, each full block offered for an
        // idle worker to read the metadata of. It holds the
        // folder open for them.
        var parts: LinuxPartsDescriptor?
        var spans: [NameSpan] = []
        while true {
            errno = 0
            let readdirStartedAt = attribution.map { _ in clock.now }
            let dirEntry = records.next()
            attribution?.pointee.readdirCallCount &+= 1
            if let readdirStartedAt, let attribution {
                attribution.pointee.clockReadCount &+= 1
                attribution.pointee.readdirNanoseconds &+=
                    LinuxScannerAttributionSnapshot.nanoseconds(
                        readdirStartedAt.duration(to: clock.now)
                    )
            }
            guard let dirEntry else {
                if errno != 0 { directoryIssues.append(issue(for: errno)) }
                break
            }
            if Task.isCancelled { break }
            attribution?.pointee.readdirRecordCount &+= 1
            let nameStartedAt = attribution.map { _ in clock.now }
            guard let nameLength = Self.rawNameLength(dirEntry) else {
                directoryIssues.append(issue(for: errno))
                continue
            }
            attribution?.pointee.rawNameByteCount &+= UInt64(nameLength)
            // "." and ".." are recognized in place and never copied. Every
            // other name is copied once, into the folder's names.
            let isDot = Self.isDotName(dirEntry, length: nameLength)
            let name = Self.namePointer(dirEntry)
            let rawName = UnsafeRawBufferPointer(start: name, count: nameLength)
            let span = isDot ? nil : scratch.names.append(rawName)
            if let nameStartedAt, let attribution {
                attribution.pointee.clockReadCount &+= 1
                attribution.pointee.rawNameCopyNanoseconds &+=
                    LinuxScannerAttributionSnapshot.nanoseconds(
                        nameStartedAt.duration(to: clock.now)
                    )
            }
            guard let span else { continue }
            attribution?.pointee.processedEntryCount &+= 1
            if parts != nil {
                spans.append(span)
                if spans.count == pooledEntryLimit, let parts {
                    metadataDuration += handOff(
                        &spans,
                        from: scratch,
                        of: directory,
                        descriptor: activeDescriptor,
                        parts: parts,
                        linkPolicy: linkPolicy,
                        mountPolicy: mountPolicy,
                        invalidationMonitor: invalidationMonitor,
                        attribution: attribution,
                        deliver: deliver,
                        offer: offer
                    )
                }
                continue
            }
            // The clock is read around each entry, to split the listing's
            // time into enumeration and metadata, only for the profilers'
            // attribution, the one reader of the split on Linux. Without it,
            // the listing's whole time is enumeration.
            let metadataStartedAt = attribution.map { _ in clock.now }
            scratch.pending.append(inspect(
                rawName,
                span: span,
                name: name,
                in: directory,
                parentDescriptor: activeDescriptor,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                invalidationMonitor: invalidationMonitor,
                attribution: attribution
            ))
            if let metadataStartedAt { metadataDuration += metadataStartedAt.duration(to: clock.now) }
            // A streaming listing sends each full block with its names
            // through `deliver`, which lends them and leaves the scratch's
            // names empty, so the next block starts its own.
            // A local count, so an entry reads no scratch property for it.
            if streams {
                blockCount += 1
                if blockCount == pooledEntryLimit {
                    deliver(scratch)
                    scratch.pending.removeAll(keepingCapacity: true)
                    blockCount = 0
                    // Parts read the metadata relative to a duplicate of
                    // this folder's descriptor, which they hold open. If
                    // it cannot be made, the listing reads every block's
                    // metadata itself, as before.
                    let duplicate = fcntl(activeDescriptor, F_DUPFD_CLOEXEC, 0)
                    if duplicate >= 0 {
                        parts = LinuxPartsDescriptor(duplicate)
                        spans.reserveCapacity(pooledEntryLimit)
                    }
                }
            }
        }
        // The last block's metadata is read here, for the listing's result.
        if parts != nil {
            metadataDuration += readMetadata(
                spans,
                in: scratch,
                of: directory,
                descriptor: activeDescriptor,
                linkPolicy: linkPolicy,
                mountPolicy: mountPolicy,
                invalidationMonitor: invalidationMonitor,
                attribution: attribution
            )
        }
        let entries = pack(scratch)
        // A folder wider than the limit gives up its storage.
        scratch.pending.removeAll(keepingCapacity: scratch.pending.count <= pooledEntryLimit)
        return (
            entries,
            directoryIssues,
            TraversalStageTimings(directoryEnumeration: .zero, adapterMetadata: metadataDuration)
        )
    }

    /// Offers the full block of names `spans` places in `scratch` as a part,
    /// with the names moved to a pooled scratch of its own, so the listing
    /// goes on while an idle worker reads their metadata relative to
    /// `parts`. When no worker takes it, or no scratch can be
    /// had, the listing reads it here and delivers the block itself.
    /// Leaves `spans` empty for the next block; returns the metadata time
    /// spent here.
    private func handOff(
        _ spans: inout [NameSpan],
        from scratch: LinuxListingScratch,
        of directory: LinuxDirectoryHandle,
        descriptor: Int32,
        parts: LinuxPartsDescriptor,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        invalidationMonitor: LinuxInvalidationMonitor?,
        attribution: UnsafeMutablePointer<LinuxScannerAttributionSnapshot>?,
        deliver: (LinuxListingScratch) -> Void,
        offer: (@escaping @Sendable () -> (LinuxListingScratch, Duration)) -> Bool
    ) -> Duration {
        if let target = directoryBuffers.checkOut() {
            swap(&target.names, &scratch.names)
            let block = spans
            // A part on another worker counts into a sample of its own.
            if offer({ [self] in
                let metadata = scannerAttribution.map { attribution in
                    attribution.withSample {
                        readMetadata(
                            block,
                            in: target,
                            of: directory,
                            descriptor: parts.descriptor,
                            linkPolicy: linkPolicy,
                            mountPolicy: mountPolicy,
                            invalidationMonitor: invalidationMonitor,
                            attribution: $0
                        )
                    }
                } ?? readMetadata(
                    block,
                    in: target,
                    of: directory,
                    descriptor: parts.descriptor,
                    linkPolicy: linkPolicy,
                    mountPolicy: mountPolicy,
                    invalidationMonitor: invalidationMonitor,
                    attribution: nil
                )
                return (target, metadata)
            }) {
                spans = []
                spans.reserveCapacity(pooledEntryLimit)
                return .zero
            }
            swap(&target.names, &scratch.names)
            directoryBuffers.checkIn(target)
        }
        let metadata = readMetadata(
            spans,
            in: scratch,
            of: directory,
            descriptor: descriptor,
            linkPolicy: linkPolicy,
            mountPolicy: mountPolicy,
            invalidationMonitor: invalidationMonitor,
            attribution: attribution
        )
        deliver(scratch)
        scratch.pending.removeAll(keepingCapacity: true)
        spans.removeAll(keepingCapacity: true)
        return metadata
    }

    /// Reads the metadata of the names `spans` places in `scratch`'s names,
    /// relative to `descriptor`, the folder's, into its pending entries, as
    /// the listing reads each name's; returns the time that took when
    /// attributed. Each name is copied with a NUL for the call.
    private func readMetadata(
        _ spans: [NameSpan],
        in scratch: LinuxListingScratch,
        of directory: LinuxDirectoryHandle,
        descriptor: Int32,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        invalidationMonitor: LinuxInvalidationMonitor?,
        attribution: UnsafeMutablePointer<LinuxScannerAttributionSnapshot>?
    ) -> Duration {
        let clock = ContinuousClock()
        var metadataDuration: Duration = .zero
        scratch.names.buffer.withUnsafeBytes { names in
            for span in spans {
                if Task.isCancelled { break }
                let bytes = UnsafeRawBufferPointer(
                    rebasing: names[span.start ..< span.start + Int(span.displayCount)]
                )
                let metadataStartedAt = attribution.map { _ in clock.now }
                scratch.pending.append(Self.withNullTerminatedName(bytes) { name in
                    inspect(
                        bytes,
                        span: span,
                        name: name,
                        in: directory,
                        parentDescriptor: descriptor,
                        linkPolicy: linkPolicy,
                        mountPolicy: mountPolicy,
                        invalidationMonitor: invalidationMonitor,
                        attribution: attribution
                    )
                })
                if let metadataStartedAt { metadataDuration += metadataStartedAt.duration(to: clock.now) }
            }
        }
        return metadataDuration
    }

    /// `name` is the entry's NUL-terminated name in the listing buffer, or a
    /// copy, which is not read again until this returns; `nameBytes` is the
    /// same name without its NUL, and `span` its place in the folder's names.
    private func inspect(
        _ nameBytes: UnsafeRawBufferPointer,
        span: NameSpan,
        name: UnsafePointer<CChar>,
        in parent: LinuxDirectoryHandle,
        parentDescriptor: Int32,
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy,
        invalidationMonitor: LinuxInvalidationMonitor?,
        attribution: UnsafeMutablePointer<LinuxScannerAttributionSnapshot>?
    ) -> LinuxEntry {
        // The folder's buffer replaces the empty one once it is packed.
        let packedName = DiscoveredName(packed: [], span: span)
        let initial: LinuxFileMetadata
        attribution?.pointee.initialMetadataCallCount &+= 1
        let initialStartedAt = attribution.map { _ in ContinuousClock().now }
        do {
            initial = try fileMetadata(
                directoryDescriptor: parentDescriptor,
                name: name,
                noFollow: true
            )
            attribution?.pointee.initialMetadataSuccessCount &+= 1
            recordMetadataKind(initial, attribution: attribution)
        } catch let error as LinuxAdapterError {
            attribution?.pointee.initialMetadataFailureCount &+= 1
            recordDuration(
                since: initialStartedAt,
                attribution: attribution,
                keyPath: \.initialMetadataNanoseconds
            )
            attribution?.pointee.failedEntryCount &+= 1
            attribution?.pointee.constructedEntryCount &+= 1
            return failedEntry(packedName, issue: issue(for: error))
        } catch {
            attribution?.pointee.initialMetadataFailureCount &+= 1
            recordDuration(
                since: initialStartedAt,
                attribution: attribution,
                keyPath: \.initialMetadataNanoseconds
            )
            attribution?.pointee.failedEntryCount &+= 1
            attribution?.pointee.constructedEntryCount &+= 1
            return failedEntry(packedName, issue: .metadataUnavailable)
        }
        recordDuration(
            since: initialStartedAt,
            attribution: attribution,
            keyPath: \.initialMetadataNanoseconds
        )

        let originalKind = nodeKind(mode: initial.mode)
        let followsLink = originalKind == .symbolicLink && linkPolicy == .followWithinRoot
        var flags: LinuxEntryFlags = []
        var issues: [LinuxEntryIssue] = []
        let outsideRootScope = initial.identity.scope != parent.rootLease.identity.scope
            && originalKind == .directory
        if outsideRootScope { flags.insert(.mountPoint) }

        var child: LinuxDirectoryHandle?
        if originalKind == .directory {
            if outsideRootScope && mountPolicy == .stayInRootScope {
                issues.append(.mountBoundary)
            } else {
                switch openDirectory(
                    name: name,
                    bytes: nameBytes,
                    metadata: initial,
                    parent: parent,
                    parentDescriptor: parentDescriptor,
                    attribution: attribution
                ) {
                case let .success(handle): child = handle
                case let .failure(entryIssue): issues.append(entryIssue)
                }
            }
        } else if followsLink {
            attribution?.pointee.followedLinkAttemptCount &+= 1
            let followedStartedAt = attribution.map { _ in ContinuousClock().now }
            switch openFollowedDirectory(
                nameBytes: nameBytes,
                parent: parent,
                mountPolicy: mountPolicy
            ) {
            case let .success(handle):
                child = handle
                flags.insert(.followedSymbolicLink)
                attribution?.pointee.followedLinkSuccessCount &+= 1
            case let .failure(entryIssue):
                issues.append(entryIssue)
            }
            recordDuration(
                since: followedStartedAt,
                attribution: attribution,
                keyPath: \.followedLinkNanoseconds
            )
        }
        defer { child?.releaseDescriptor() }

        // One metadata call per entry. Nothing a second call would check
        // happens in between: a folder's opened descriptor was checked
        // against this one in `openDirectory`, and nothing else is opened.
        // Only a followed link, resolved since, is looked at again.
        var stable = true
        if followsLink {
            attribution?.pointee.finalMetadataCallCount &+= 1
            let finalStartedAt = attribution.map { _ in ContinuousClock().now }
            do {
                let final = try fileMetadata(
                    directoryDescriptor: parentDescriptor,
                    name: name,
                    noFollow: true
                )
                attribution?.pointee.finalMetadataSuccessCount &+= 1
                recordMetadataKind(final, attribution: attribution)
                stable = final.identity == initial.identity
            } catch {
                attribution?.pointee.finalMetadataFailureCount &+= 1
                stable = false
            }
            recordDuration(
                since: finalStartedAt,
                attribution: attribution,
                keyPath: \.finalMetadataNanoseconds
            )
        }
        if !stable {
            child = nil
            issues.append(.replaced)
        }
        if stable, let child {
            if let invalidationMonitor, invalidationMonitor.acceptsWatches {
                let watchStartedAt = attribution.map { _ in ContinuousClock().now }
                child.isWatched = invalidationMonitor.addWatch(
                    descriptor: child.descriptor,
                    path: child.path
                )
                attribution?.pointee.watchInstallCount &+= 1
                recordDuration(
                    since: watchStartedAt,
                    attribution: attribution,
                    keyPath: \.watchInstallNanoseconds
                )
            }
        }

        let boundaryWithoutMetadata = outsideRootScope
            && mountPolicy == .stayInRootScope
        let reportedBytes = stable && !boundaryWithoutMetadata
            ? initial.allocatedBytes
            : nil
        if stable && !boundaryWithoutMetadata && reportedBytes == nil {
            issues.append(.metadataUnavailable)
        }
        let storageIdentity: StorageIdentity? = stable
            && (originalKind.isContainer || initial.linkCount > 1)
            ? .hardLink(StorageObjectKey(
                scope: initial.identity.scope,
                object: initial.identity.inode
            ))
            : nil

        let constructionStartedAt = attribution.map { _ in ContinuousClock().now }
        let result = LinuxEntry(
            name: packedName,
            kind: originalKind,
            reportedBytes: reportedBytes,
            storageIdentity: storageIdentity,
            inspectionIdentity: stable ? AdapterInspectionIdentity(
                high: initial.identity.scope.low,
                low: initial.identity.inode
            ) : nil,
            flags: flags,
            issues: issues,
            directory: child
        )
        attribution?.pointee.constructedEntryCount &+= 1
        recordDuration(
            since: constructionStartedAt,
            attribution: attribution,
            keyPath: \.entryConstructionNanoseconds
        )
        return result
    }

    private func openDirectory(
        name: UnsafePointer<CChar>,
        bytes: UnsafeRawBufferPointer,
        metadata: LinuxFileMetadata,
        parent: LinuxDirectoryHandle,
        parentDescriptor: Int32,
        attribution: UnsafeMutablePointer<LinuxScannerAttributionSnapshot>?
    ) -> Result<LinuxDirectoryHandle, LinuxEntryIssue> {
        attribution?.pointee.childDirectoryOpenAttemptCount &+= 1
        let startedAt = attribution.map { _ in ContinuousClock().now }
        defer {
            recordDuration(
                since: startedAt,
                attribution: attribution,
                keyPath: \.childDirectoryOpenNanoseconds
            )
        }
        let descriptor = du_linux_open_child_directory(parentDescriptor, name)
        guard descriptor >= 0 else {
            let code = errno
            attribution?.pointee.childDirectoryOpenFailureCount &+= 1
            return .failure(issue(for: code))
        }
        let opened: LinuxFileMetadata
        do {
            opened = try fileMetadata(descriptor: descriptor)
        } catch {
            close(descriptor)
            attribution?.pointee.childDirectoryOpenFailureCount &+= 1
            guard case let LinuxAdapterError.io(_, code) = error else {
                return .failure(.metadataUnavailable)
            }
            // The identity was never read, so no code here reports a replacement.
            return .failure(code == ESTALE ? .recoverableIO(code: code) : issue(for: code))
        }
        guard opened.identity == metadata.identity else {
            close(descriptor)
            attribution?.pointee.childDirectoryOpenFailureCount &+= 1
            return .failure(.replaced)
        }
        recordMetadataKind(opened, attribution: attribution)
        attribution?.pointee.childDirectoryOpenSuccessCount &+= 1
        // A folder beneath a followed link has that link on its path, so it is
        // reopened as the link was: following links, confined beneath the root,
        // then checked against the identity recorded here.
        // simplified: that reopen is one open of the whole path, so a folder
        // whose path beneath a followed link exceeds PATH_MAX fails to list.
        // Upgrade path: reopen the followed prefix, then the rest in segments.
        return .success(LinuxDirectoryHandle(
            descriptor: descriptor,
            rootLease: parent.rootLease,
            path: LinuxRelativePath.make(parent: parent.path, name: bytes),
            identity: opened.identity,
            reopenPolicy: parent.reopenPolicy,
            scan: parent.scan
        ))
    }

    private func openFollowedDirectory(
        nameBytes: UnsafeRawBufferPointer,
        parent: LinuxDirectoryHandle,
        mountPolicy: MountPolicy
    ) -> Result<LinuxDirectoryHandle?, LinuxEntryIssue> {
        LinuxRelativePath.withNullTerminated(parent.path, appending: nameBytes) { path in
            let descriptor = du_linux_open_beneath(parent.rootLease.descriptor, path)
            guard descriptor >= 0 else {
                return .failure(linkIssue(for: errno))
            }
            do {
                let metadata = try fileMetadata(descriptor: descriptor)
                guard nodeKind(mode: metadata.mode) == .directory else {
                    close(descriptor)
                    return .success(nil)
                }
                if metadata.identity.scope != parent.rootLease.identity.scope,
                   mountPolicy == .stayInRootScope {
                    close(descriptor)
                    return .failure(.mountBoundary)
                }
                return .success(LinuxDirectoryHandle(
                    descriptor: descriptor,
                    rootLease: parent.rootLease,
                    path: LinuxRelativePath.make(parent: parent.path, name: nameBytes),
                    identity: metadata.identity,
                    reopenPolicy: .followBeneathRoot,
                    scan: parent.scan
                ))
            } catch {
                let code = errno
                close(descriptor)
                return .failure(.recoverableIO(code: code))
            }
        }
    }

    private func reopen(_ directory: LinuxDirectoryHandle) throws -> Int32 {
        guard let relativePath = directory.path else {
            let descriptor = fcntl(directory.rootLease.descriptor, F_DUPFD_CLOEXEC, 0)
            guard descriptor >= 0 else {
                throw LinuxAdapterError.io(operation: "reopen root", code: errno)
            }
            return descriptor
        }
        switch directory.reopenPolicy {
        case .followBeneathRoot:
            return try LinuxRelativePath.withNullTerminated(relativePath) { path in
                let descriptor = du_linux_open_beneath(directory.rootLease.descriptor, path)
                guard descriptor >= 0 else {
                    throw LinuxAdapterError.io(operation: "reopen followed directory", code: errno)
                }
                return descriptor
            }
        case .noFollowComponents:
            // One call opens the whole path as the walk below opens it one
            // component at a time: through no link, across any mount. When it
            // fails (openat2 unavailable, a path of PATH_MAX bytes or more, or
            // the folder gone), the walk runs as before and its outcome stands.
            let descriptor = LinuxRelativePath.withNullTerminated(relativePath) {
                du_linux_open_directory_beneath_crossing_mounts(directory.rootLease.descriptor, $0)
            }
            if descriptor >= 0 { return descriptor }
            var current = fcntl(directory.rootLease.descriptor, F_DUPFD_CLOEXEC, 0)
            guard current >= 0 else {
                throw LinuxAdapterError.io(operation: "reopen root", code: errno)
            }
            do {
                try relativePath.forEachName { component in
                    let next = Self.withNullTerminatedName(component) {
                        du_linux_open_child_directory(current, $0)
                    }
                    guard next >= 0 else {
                        throw LinuxAdapterError.io(operation: "reopen directory", code: errno)
                    }
                    close(current)
                    current = next
                }
                return current
            } catch {
                close(current)
                throw error
            }
        }
    }

    private func validate(_ directory: LinuxDirectoryHandle, descriptor: Int32) throws {
        // The root folder is reopened as a dup of the root lease, the open
        // file resolveRoot read its identity from, so its check could fail
        // only if the call did.
        guard directory.path != nil else { return }
        let current = try fileMetadata(descriptor: descriptor)
        guard current.identity == directory.identity else {
            throw LinuxAdapterError.io(operation: "directory identity changed", code: ESTALE)
        }
    }

    func fileMetadata(descriptor: Int32) throws -> LinuxFileMetadata {
        var raw = DULinuxMetadata()
        guard descriptorMetadata(descriptor, &raw) == 0 else {
            throw LinuxAdapterError.io(operation: "inspect descriptor", code: errno)
        }
        return metadata(from: raw)
    }

    func fileMetadata(
        directoryDescriptor: Int32,
        name: UnsafePointer<CChar>,
        noFollow: Bool
    ) throws -> LinuxFileMetadata {
        var raw = DULinuxMetadata()
        guard du_linux_metadata_at(
            directoryDescriptor,
            name,
            noFollow ? 1 : 0,
            &raw
        ) == 0 else {
            throw LinuxAdapterError.io(operation: "inspect entry", code: errno)
        }
        return metadata(from: raw)
    }

    private func metadata(from raw: DULinuxMetadata) -> LinuxFileMetadata {
        let device = (raw.device_major << 32) | min(raw.device_minor, UInt64(UInt32.max))
        let hasMountID = raw.available & UInt32(DU_LINUX_METADATA_MOUNT_ID) != 0
        let scope = VolumeScopeID(high: device, low: hasMountID ? raw.mount_id : device)
        return LinuxFileMetadata(
            identity: LinuxFileIdentity(scope: scope, inode: raw.inode),
            mode: mode_t(raw.mode),
            linkCount: raw.link_count,
            allocatedBytes: raw.available & UInt32(DU_LINUX_METADATA_ALLOCATED_BYTES) != 0
                ? raw.allocated_bytes
                : nil,
            usedStatx: raw.available & UInt32(DU_LINUX_METADATA_USED_STATX) != 0,
            mountIDAvailable: hasMountID
        )
    }

    func nodeKind(mode: mode_t) -> NodeKind {
        switch mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): .regularFile
        case mode_t(S_IFDIR): .directory
        case mode_t(S_IFLNK): .symbolicLink
        default: .other
        }
    }

    private func rootDisplayName(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init)
            ?? "/"
    }

    private func rootError(_ code: Int32) -> LinuxAdapterError {
        switch code {
        case EACCES, EPERM: .authorizationDenied
        case ENOENT: .rootUnavailable
        case ELOOP: .invalidRoot
        case ENOTDIR: .unsupportedRootKind
        default: .io(operation: "open root", code: code)
        }
    }

    private func issue(for error: LinuxAdapterError) -> LinuxEntryIssue {
        switch error {
        case .authorizationDenied: .permissionDenied
        case .rootUnavailable: .vanished
        case .rootReplaced: .replaced
        case let .io(_, code): issue(for: code)
        case .invalidRoot, .unsupportedRootKind: .metadataUnavailable
        }
    }

    private func issue(for code: Int32) -> LinuxEntryIssue {
        switch code {
        case EACCES, EPERM: .permissionDenied
        case ENOENT: .vanished
        case ESTALE: .replaced
        default: .recoverableIO(code: code)
        }
    }

    private func linkIssue(for code: Int32) -> LinuxEntryIssue {
        switch code {
        case EXDEV, EACCES, EPERM, ELOOP: .targetOutsideRoot
        case ENOENT: .brokenSymbolicLink
        case ENOSYS, EINVAL: .metadataUnavailable
        default: issue(for: code)
        }
    }

    private func failedEntry(
        _ name: DiscoveredName,
        issue: LinuxEntryIssue
    ) -> LinuxEntry {
        LinuxEntry(
            name: name,
            kind: .other,
            reportedBytes: nil,
            storageIdentity: nil,
            inspectionIdentity: nil,
            flags: [],
            issues: [issue],
            directory: nil
        )
    }

    private func recordMetadataKind(
        _ metadata: LinuxFileMetadata,
        attribution: UnsafeMutablePointer<LinuxScannerAttributionSnapshot>?
    ) {
        if metadata.usedStatx {
            attribution?.pointee.statxSuccessCount &+= 1
        } else {
            attribution?.pointee.fallbackMetadataSuccessCount &+= 1
        }
    }

    /// `keyPath` is formed only with attribution on: forming one retains and
    /// releases an object shared by every worker, at each entry.
    private func recordDuration(
        since start: ContinuousClock.Instant?,
        attribution: UnsafeMutablePointer<LinuxScannerAttributionSnapshot>?,
        keyPath: @autoclosure () -> WritableKeyPath<LinuxScannerAttributionSnapshot, UInt64>
    ) {
        guard let start, let attribution else { return }
        attribution.pointee.clockReadCount &+= 1
        attribution.pointee[keyPath: keyPath()] &+=
            LinuxScannerAttributionSnapshot.nanoseconds(
                start.duration(to: ContinuousClock().now)
            )
    }

    static func withNullTerminatedName<Name: Collection, T>(
        _ bytes: Name,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) rethrows -> T where Name.Element == UInt8 {
        try withNullTerminatedPath(CollectionOfOne(bytes), body)
    }

    /// `components` joined by "/" and ended with a NUL, built on the stack,
    /// not zeroed, for the system call `body` makes.
    static func withNullTerminatedPath<Components: Collection, T>(
        _ components: Components,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) rethrows -> T where Components.Element: Collection, Components.Element.Element == UInt8 {
        let count = components.reduce(0) { $0 + $1.count + 1 }
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(count, 1)) { buffer in
            var end = 0
            for (index, component) in components.enumerated() {
                if index > 0 {
                    buffer[end] = 47
                    end += 1
                }
                _ = UnsafeMutableBufferPointer(rebasing: buffer[end...]).initialize(fromContentsOf: component)
                end += component.count
            }
            buffer[end] = 0
            return try buffer.withMemoryRebound(to: CChar.self) { try body($0.baseAddress!) }
        }
    }

    /// The entry's name in place, NUL-terminated once `rawNameLength` has
    /// measured it, and valid until the buffer holding the record is read
    /// again.
    static func namePointer(_ entry: UnsafePointer<dirent>) -> UnsafePointer<CChar> {
        (UnsafeRawPointer(entry) + LinuxDirectoryRecords.nameOffset).assumingMemoryBound(to: CChar.self)
    }

    /// The length of the entry's name: the bytes before its terminator,
    /// looked for within the record `d_reclen` gives and not the declared
    /// 256-byte `d_name`, which names on CIFS/SMB can pass (readdir(3)). A
    /// record with no terminator is refused, nil with `errno` set to
    /// `EBADMSG`, never cut to a prefix.
    static func rawNameLength(_ entry: UnsafePointer<dirent>) -> Int? {
        if let offset = MemoryLayout<dirent>.offset(of: \dirent.d_name),
           Int(entry.pointee.d_reclen) > offset {
            let extent = Int(entry.pointee.d_reclen) - offset
            let name = UnsafeRawPointer(entry) + offset
            let count = strnlen(name.assumingMemoryBound(to: CChar.self), extent)
            if count < extent { return count }
        }
        errno = EBADMSG
        return nil
    }

    /// Whether the entry's name, of the `length` `rawNameLength` measured, is
    /// "." or "..", read in place.
    static func isDotName(_ entry: UnsafePointer<dirent>, length: Int) -> Bool {
        let name = namePointer(entry)
        return (length == 1 || length == 2) && name[0] == 46 && name[length - 1] == 46
    }

    /// A copy of the entry's name, of the `length` `rawNameLength` measured.
    static func rawName(_ entry: UnsafePointer<dirent>, length: Int) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: namePointer(entry), count: length))
    }
}
