import CoreServices
import Darwin
import DiskitScanner
import Foundation

/// The scan root as the watch and re-stat see it.
struct MacChangeRoot: Sendable {
    /// The path the scan opened; ancestors may be links (`/var`).
    let path: String
    let identity: FileIdentity
    let cloneMappingSupported: Bool
}

/// One FSEvents record.
struct MacFSEvent: Equatable, Sendable {
    let path: [UInt8]
    let flags: UInt32
}

/// Turns file-level FSEvents records into change notices for root-relative
/// paths. FSEvents coalesces flags per path within its latency and cannot pair
/// a rename's two sides, so each flag present becomes a kind and every rename
/// is unpaired; the re-stat decides what stands at the path now.
enum MacChangeNotices {
    static let overflowFlags = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        | UInt32(kFSEventStreamEventFlagUserDropped)
        | UInt32(kFSEventStreamEventFlagKernelDropped)
    static let ignoredFlags = UInt32(kFSEventStreamEventFlagHistoryDone)
        | UInt32(kFSEventStreamEventFlagEventIdsWrapped)
    static let changeFlags = UInt32(kFSEventStreamEventFlagItemModified)
        | UInt32(kFSEventStreamEventFlagItemInodeMetaMod)
        | UInt32(kFSEventStreamEventFlagItemFinderInfoMod)
        | UInt32(kFSEventStreamEventFlagItemChangeOwner)
        | UInt32(kFSEventStreamEventFlagItemXattrMod)
        | UInt32(kFSEventStreamEventFlagItemCloned)
        | UInt32(kFSEventStreamEventFlagMount)
        | UInt32(kFSEventStreamEventFlagUnmount)
    static let created = UInt32(kFSEventStreamEventFlagItemCreated)
    static let removed = UInt32(kFSEventStreamEventFlagItemRemoved)
    static let renamed = UInt32(kFSEventStreamEventFlagItemRenamed)
    static let isDirectory = UInt32(kFSEventStreamEventFlagItemIsDir)

    /// What one record means. `movedFolder` is a renamed folder's path, whose
    /// present contents the monitor reports as created.
    static func notices(
        for event: MacFSEvent,
        prefixes: [[UInt8]],
        displayRoot: String
    ) -> (notices: [SnapshotChangeNotice], movedFolder: [[UInt8]]?) {
        let flags = event.flags
        if flags & overflowFlags != 0 { return ([.unlocated(.overflow)], nil) }
        // The watched path itself was renamed, removed or replaced.
        if flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 {
            return ([.located(path([], displayRoot: displayRoot), .renamedUnpaired)], nil)
        }
        if flags & ignoredFlags != 0, flags & (created | removed | renamed | changeFlags) == 0 {
            return ([], nil)
        }
        guard let components = components(of: event.path, prefixes: prefixes) else {
            return ([.unlocated(.unspecified)], nil)
        }
        var kinds: [SnapshotChangeKind] = []
        if flags & created != 0 { kinds.append(.created) }
        if flags & removed != 0 { kinds.append(.removed) }
        if flags & renamed != 0 { kinds.append(.renamedUnpaired) }
        if flags & changeFlags != 0 { kinds.append(.changed) }
        // A folder-level record names no entry.
        guard !kinds.isEmpty else { return ([.unlocated(.unspecified)], nil) }
        let changed = path(components, displayRoot: displayRoot)
        var notices = kinds.map { SnapshotChangeNotice.located(changed, $0) }
        // A folder's own allocation can change with its entries.
        if !components.isEmpty, flags & (created | removed | renamed) != 0 {
            notices.append(.located(path(Array(components.dropLast()), displayRoot: displayRoot), .changed))
        }
        let moved = !components.isEmpty && flags & renamed != 0 && flags & isDirectory != 0
        return (notices, moved ? components : nil)
    }

    /// Root-relative components of an absolute event path, or nil outside the
    /// root. FSEvents reports real paths, so the root's `realpath` is one of
    /// the prefixes.
    static func components(of path: [UInt8], prefixes: [[UInt8]]) -> [[UInt8]]? {
        for prefix in prefixes {
            if path == prefix { return [] }
            let base = prefix == [47] ? [] : prefix
            guard path.count > base.count + 1, path.starts(with: base), path[base.count] == 47 else { continue }
            return path[(base.count + 1)...].split(separator: 47).map(Array.init)
        }
        return nil
    }

    /// The root path and its real path as byte prefixes, without a trailing
    /// separator except the filesystem root's.
    static func prefixes(forRoot path: String) -> [[UInt8]] {
        var result = [Array(displayRoot(path).utf8)]
        if let real = realpath(path, nil) {
            let resolved = Array(displayRoot(String(cString: real)).utf8)
            free(real)
            if resolved != result[0] { result.append(resolved) }
        }
        return result
    }

    static func path(_ components: [[UInt8]], displayRoot: String) -> SnapshotChangePath {
        var display = displayRoot
        for component in components {
            if !display.hasSuffix("/") { display += "/" }
            display += String(decoding: component, as: UTF8.self)
        }
        return SnapshotChangePath(components: components, displayPath: display)
    }

    static func displayRoot(_ path: String) -> String {
        var display = path
        while display.count > 1, display.hasSuffix("/") { display.removeLast() }
        return display
    }
}

/// The system calls behind a moved-in folder's listing; tests substitute
/// failing ones.
struct MacListingCalls {
    var openRoot: (MacChangeRoot) -> Int32? = { MacMetadataAdapter.openRoot($0) }
    var fstat: (Int32, UnsafeMutablePointer<stat>) -> Int32 = { Darwin.fstat($0, $1) }
    var readdir: (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? = { Darwin.readdir($0) }
}

/// A recursive file-level FSEvents stream on the scan root, delivering change
/// notices from result presentation onwards. Changes before presentation are
/// the snapshot's baseline: the stream starts, "since now", when monitoring
/// begins.
final class FSEventsInvalidationMonitor: @unchecked Sendable {
    let notices: AsyncStream<[SnapshotChangeNotice]>
    private let continuation: AsyncStream<[SnapshotChangeNotice]>.Continuation
    private let root: MacChangeRoot
    private let displayRoot: String
    private let prefixes: [[UInt8]]
    private let start: (FSEventStreamRef) -> Bool
    private let listing: MacListingCalls
    /// The one adapter the re-stat and moved-folder listings read with.
    private let adapter = MacMetadataAdapter()
    private let callbackQueue = DispatchQueue(label: "Diskit.snapshot-invalidation", qos: .utility)
    private let callbackQueueKey = DispatchSpecificKey<Void>()
    private let lock = NSLock()
    /// Guarded by `lock`. Nil until monitoring begins, and again once a failed
    /// start has released it, so deinit never releases it twice.
    private var stream: FSEventStreamRef?
    private var began = false
    /// Guarded by `lock`: each followed link's target, as root-relative real
    /// components, and the link paths that reach it.
    private var aliases: [[[UInt8]]: [[[UInt8]]]] = [:]
    /// More created notices than the rule tracks; the rule then stops itself.
    static let movedFolderEntryLimit = 65_537

    /// `start` is FSEventStreamStart; tests substitute a failing one.
    init(
        root: MacChangeRoot,
        start: @escaping (FSEventStreamRef) -> Bool = { FSEventStreamStart($0) },
        listing: MacListingCalls = MacListingCalls()
    ) {
        self.root = root
        self.start = start
        self.listing = listing
        displayRoot = MacChangeNotices.displayRoot(root.path)
        prefixes = MacChangeNotices.prefixes(forRoot: root.path)
        // Unbounded: the service consumes every batch; nothing may be dropped.
        let pair = AsyncStream.makeStream(of: [SnapshotChangeNotice].self)
        notices = pair.stream
        continuation = pair.continuation
        callbackQueue.setSpecific(key: callbackQueueKey, value: ())
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            if DispatchQueue.getSpecific(key: callbackQueueKey) == nil {
                callbackQueue.sync {}
            }
            FSEventStreamRelease(stream)
        }
        continuation.finish()
    }

    func source() -> SnapshotInvalidationSource {
        let root = root
        let adapter = adapter
        return SnapshotInvalidationSource(
            notices: notices,
            retaining: self,
            coverage: SnapshotChangeCoverage(newDirectories: true, movedDirectories: true),
            activation: .resultPresentation,
            restat: { MacMetadataAdapter.restat($0, root: root, adapter: adapter) },
            beginMonitoring: { [weak self] in self?.beginMonitoring() }
        )
    }

    /// Records a followed link to a folder inside the root, so a change
    /// beneath its target is also reported beneath the link, where the rule
    /// knows it cannot measure it.
    func addAlias(linkComponents: [[UInt8]]) {
        var linkPath = Array(root.path.utf8)
        for component in linkComponents {
            linkPath.append(47)
            linkPath += component
        }
        linkPath.append(0)
        guard let real = linkPath.withUnsafeBufferPointer({ buffer in
            buffer.withMemoryRebound(to: CChar.self) { realpath($0.baseAddress!, nil) }
        }) else { return }
        let target = MacChangeNotices.components(
            of: Array(UnsafeBufferPointer(start: UnsafeRawPointer(real).assumingMemoryBound(to: UInt8.self), count: strlen(real))),
            prefixes: prefixes
        )
        free(real)
        guard let target, target != linkComponents else { return }
        lock.withLock {
            if aliases[target]?.contains(linkComponents) != true { aliases[target, default: []].append(linkComponents) }
        }
    }

    /// The same notices beneath every link that reaches their paths.
    private func aliased(_ notices: [SnapshotChangeNotice]) -> [SnapshotChangeNotice] {
        let aliases = lock.withLock { self.aliases }
        guard !aliases.isEmpty else { return [] }
        var result: [SnapshotChangeNotice] = []
        for notice in notices {
            guard case let .located(path, kind) = notice else { continue }
            for (target, links) in aliases where path.components.count >= target.count
                && path.components.starts(with: target) {
                let suffix = path.components.dropFirst(target.count)
                for link in links {
                    result.append(.located(MacChangeNotices.path(link + suffix, displayRoot: displayRoot), kind))
                }
            }
        }
        return result
    }

    func beginMonitoring() {
        lock.lock()
        defer { lock.unlock() }
        guard !began else { return }
        began = true
        let box = CallbackBox { [weak self] events in self?.handle(events) }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<CallbackBox>.fromOpaque(info).retain()
                return UnsafeRawPointer(info)
            },
            release: { info in
                guard let info else { return }
                Unmanaged<CallbackBox>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
        )
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, count, paths, flags, _ in
                guard count > 0, let info else { return }
                let list = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                var events: [MacFSEvent] = []
                events.reserveCapacity(count)
                for index in 0 ..< count {
                    let bytes = UnsafeRawPointer(list[index]).assumingMemoryBound(to: UInt8.self)
                    events.append(MacFSEvent(
                        path: Array(UnsafeBufferPointer(start: bytes, count: strlen(list[index]))),
                        flags: flags[index]
                    ))
                }
                Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue().deliver(events)
            },
            &context,
            [root.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            flags
        ) else {
            continuation.yield([.unlocated(.watchFailed)])
            return
        }
        FSEventStreamSetDispatchQueue(created, callbackQueue)
        guard start(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            continuation.yield([.unlocated(.watchFailed)])
            return
        }
        stream = created
    }

    /// One callback is one batch: the latency gathers a burst, and the rule
    /// judges the batch's net change.
    private func handle(_ events: [MacFSEvent]) {
        var batch: [SnapshotChangeNotice] = []
        var moved: [[[UInt8]]] = []
        for event in events {
            let mapped = MacChangeNotices.notices(for: event, prefixes: prefixes, displayRoot: displayRoot)
            batch += mapped.notices
            if let folder = mapped.movedFolder { moved.append(folder) }
        }
        var listed = 0
        for folder in moved where listed < Self.movedFolderEntryLimit {
            listContents(of: folder, listed: &listed, into: &batch)
        }
        batch += aliased(batch)
        if !batch.isEmpty { continuation.yield(batch) }
    }

    /// Reports every entry beneath a renamed path that is now a folder as
    /// created, so a folder moved into place is counted rather than falling
    /// back. No link is followed and no other volume is entered. A folder that
    /// cannot be listed to its end is reported as unwatched.
    private func listContents(
        of components: [[UInt8]],
        listed: inout Int,
        into batch: inout [SnapshotChangeNotice]
    ) {
        guard let rootDescriptor = listing.openRoot(root) else {
            batch.append(.located(MacChangeNotices.path(components, displayRoot: displayRoot), .unwatchedDirectory))
            return
        }
        defer { close(rootDescriptor) }
        var pending = [components]
        while let folder = pending.popLast() {
            let descriptor = MacMetadataAdapter.openBeneath(rootDescriptor, folder)
            guard descriptor >= 0 else {
                // Gone, or no longer a folder: its own notice measures it.
                let code = errno
                if code != ENOENT, code != ENOTDIR, code != ELOOP {
                    batch.append(.located(MacChangeNotices.path(folder, displayRoot: displayRoot), .unwatchedDirectory))
                }
                continue
            }
            var status = stat()
            guard listing.fstat(descriptor, &status) == 0 else {
                close(descriptor)
                batch.append(.located(MacChangeNotices.path(folder, displayRoot: displayRoot), .unwatchedDirectory))
                continue
            }
            guard unsignedDeviceID(status.st_dev) == root.identity.device else {
                close(descriptor)
                continue
            }
            guard let stream = fdopendir(descriptor) else {
                close(descriptor)
                batch.append(.located(MacChangeNotices.path(folder, displayRoot: displayRoot), .unwatchedDirectory))
                continue
            }
            defer { closedir(stream) }
            while true {
                // A null result is the folder's end only if `errno` stays clear.
                errno = 0
                guard let entry = listing.readdir(stream) else {
                    if errno != 0 {
                        batch.append(.located(MacChangeNotices.path(folder, displayRoot: displayRoot), .unwatchedDirectory))
                    }
                    break
                }
                let name = adapter.rawNameBytes(entry)
                if name.isEmpty || name == [46] || name == [46, 46] { continue }
                let child = folder + [name]
                batch.append(.located(MacChangeNotices.path(child, displayRoot: displayRoot), .created))
                listed += 1
                if listed >= Self.movedFolderEntryLimit { return }
                // A kind the volume does not report may be a folder; opening it tells.
                let kind = Int32(entry.pointee.d_type)
                if kind == DT_DIR || kind == DT_UNKNOWN { pending.append(child) }
            }
        }
    }
}

private final class CallbackBox: @unchecked Sendable {
    private let handler: ([MacFSEvent]) -> Void

    init(handler: @escaping ([MacFSEvent]) -> Void) {
        self.handler = handler
    }

    func deliver(_ events: [MacFSEvent]) { handler(events) }
}

extension MacMetadataAdapter {
    /// Measures one changed path as the scan did, with the local allocated
    /// metric: folders on the path are opened without following links, and
    /// the entry is read beside its parent. The root is reopened by path and
    /// must still be the scanned folder. `adapter` is the change source's own.
    static func restat(_ path: SnapshotChangePath, root: MacChangeRoot, adapter: MacMetadataAdapter) -> SnapshotRestat {
        guard let rootDescriptor = openRoot(root) else {
            // Gone, replaced, or replaced by a link (ELOOP at the root itself).
            let code = errno
            if code == ENOENT || code == ENOTDIR || (path.components.isEmpty && code == ELOOP) { return .notFound }
            return .failed
        }
        defer { close(rootDescriptor) }
        guard let name = path.components.last else {
            var status = stat()
            guard fstat(rootDescriptor, &status) == 0 else { return .failed }
            let attributes = withNullTerminatedName([46]) { dot in
                adapter.extendedAttributes(
                    parentDescriptor: rootDescriptor,
                    name: dot,
                    kind: .directory,
                    includeCloneMetadata: root.cloneMappingSupported
                )
            }
            guard let bytes = adapter.reportedBytes(
                source: .localAllocated, kind: .directory, attributes: attributes,
                status: status, descriptor: rootDescriptor
            ) else { return .failed }
            return .present(kind: .directory, bytes: bytes, sharedStorage: false)
        }
        // One lookup of the whole path that refuses any link. ELOOP means a
        // link on the way or the entry itself is one; the walk tells them apart.
        let direct: SnapshotRestat? = withNullTerminatedPath(path.components) { entry in
            var status = stat()
            guard fstatat(rootDescriptor, entry, &status, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
                let code = errno
                if code == ENOENT || code == ENOTDIR { return .notFound }
                return code == ELOOP ? nil : .failed
            }
            return measure(entry, in: rootDescriptor, status: status, root: root, adapter: adapter, noFollowAny: true)
        }
        if let direct { return direct }
        let parentComponents = Array(path.components.dropLast())
        let parent = parentComponents.isEmpty ? rootDescriptor : openBeneath(rootDescriptor, parentComponents)
        guard parent >= 0 else {
            let code = errno
            // A link on the path (ELOOP) is not the scan's path.
            return code == ENOENT || code == ENOTDIR ? .notFound : .failed
        }
        defer { if parent != rootDescriptor { close(parent) } }
        return withNullTerminatedName(name) { entry in
            var status = stat()
            guard fstatat(parent, entry, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                return errno == ENOENT || errno == ENOTDIR ? .notFound : .failed
            }
            return measure(entry, in: parent, status: status, root: root, adapter: adapter, noFollowAny: false)
        }
    }

    /// Measures an entry already found at `entry` beneath `parent`, as the
    /// scan measures it.
    private static func measure(
        _ entry: UnsafePointer<CChar>,
        in parent: Int32,
        status: stat,
        root: MacChangeRoot,
        adapter: MacMetadataAdapter,
        noFollowAny: Bool
    ) -> SnapshotRestat {
        let kind = adapter.nodeKind(mode: status.st_mode)
        let device = unsignedDeviceID(status.st_dev)
        if kind == .directory {
            // The scan does not measure a folder on another volume.
            if device != root.identity.device, status.st_flags & UInt32(SF_FIRMLINK) == 0 {
                return .failed
            }
            // FSEvents withholds changes beneath a folder its client cannot
            // read, so such a folder can no longer be followed.
            let follow = noFollowAny ? O_NOFOLLOW_ANY : O_NOFOLLOW
            let opened = openat(parent, entry, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK | follow)
            guard opened >= 0 else { return errno == ENOENT ? .notFound : .failed }
            close(opened)
        }
        let attributes = adapter.extendedAttributes(
            parentDescriptor: parent,
            name: entry,
            kind: kind,
            includeCloneMetadata: root.cloneMappingSupported,
            noFollowAny: noFollowAny
        )
        guard let bytes = adapter.reportedBytes(
            source: .localAllocated, kind: kind, attributes: attributes,
            status: status, descriptor: nil
        ) else { return .failed }
        // A hard link or a full clone shares its storage with an owner.
        let shared = kind != .directory && adapter.resolveStorageIdentity(
            scope: VolumeScopeID(low: device),
            objectID: attributes.fileID ?? UInt64(status.st_ino),
            cloneMappingSupported: root.cloneMappingSupported,
            cloneID: attributes.cloneID,
            cloneReferenceCount: attributes.cloneReferenceCount,
            sharesAllBlocks: attributes.sharesAllBlocks,
            hardLinkRequired: status.st_nlink > 1
        ) != nil
        return .present(kind: kind, bytes: bytes, sharedStorage: shared)
    }

    /// The scan root, reopened by path, or nil (with `errno`) when it is gone
    /// or no longer the scanned folder.
    static func openRoot(_ root: MacChangeRoot) -> Int32? {
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              unsignedDeviceID(status.st_dev) == root.identity.device,
              UInt64(status.st_ino) == root.identity.object else {
            close(descriptor)
            errno = ENOENT
            return nil
        }
        return descriptor
    }

    /// Opens the folder at `components` beneath `root` without following
    /// links, or returns -1 with `errno`.
    static func openBeneath(_ root: Int32, _ components: [[UInt8]]) -> Int32 {
        var current = dup(root)
        guard current >= 0 else { return -1 }
        for component in components {
            let (next, code) = withNullTerminatedName(component) { name in
                (openat(current, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK), errno)
            }
            close(current)
            guard next >= 0 else {
                errno = code
                return -1
            }
            current = next
        }
        return current
    }
}
