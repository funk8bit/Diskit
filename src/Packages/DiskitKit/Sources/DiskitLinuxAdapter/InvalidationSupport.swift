import CDiskitLinux
import Dispatch
import DiskitScanner
import Foundation
import Glibc
import Synchronization

/// One inotify record.
struct LinuxWatchRecord: Equatable, Sendable {
    let descriptor: Int32
    let mask: UInt32
    let cookie: UInt32
    /// Empty for an event about the watched directory itself.
    let name: [UInt8]

    /// The record's header size, `sizeof(struct inotify_event)`.
    static let headerSize = 16

    /// Records in a buffer read from an inotify descriptor. Nil for a
    /// malformed buffer.
    static func parse(_ bytes: UnsafeRawBufferPointer) -> [LinuxWatchRecord]? {
        var records: [LinuxWatchRecord] = []
        var offset = 0
        while offset < bytes.count {
            guard offset + headerSize <= bytes.count else { return nil }
            let length = Int(bytes.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self))
            let nameStart = offset + headerSize
            guard length <= bytes.count - nameStart else { return nil }
            var name = Array(bytes[nameStart ..< nameStart + length])
            if let end = name.firstIndex(of: 0) { name.removeSubrange(end...) }
            records.append(LinuxWatchRecord(
                descriptor: bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self),
                mask: bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self),
                cookie: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self),
                name: name
            ))
            offset = nameStart + length
        }
        return records
    }
}

/// Turns inotify records into change notices for the watched directories'
/// root-relative paths.
enum LinuxChangeNotices {
    /// What one record means, for each path its watched directory has.
    static func notices(
        for record: LinuxWatchRecord,
        directories: [[[UInt8]]],
        displayRoot: String
    ) -> [SnapshotChangeNotice] {
        let mask = record.mask
        if mask & UInt32(IN_Q_OVERFLOW) != 0 { return [.unlocated(.overflow)] }
        if mask & UInt32(IN_UNMOUNT) != 0 { return [.unlocated(.watchFailed)] }
        if mask & UInt32(IN_IGNORED) != 0 { return [] }
        if record.name.isEmpty {
            // A watched folder's own move or removal is reported by its
            // parent's watch; only the scan root has no watched parent.
            guard directories.contains([]) else { return [] }
            let root = path([], displayRoot: displayRoot)
            if mask & UInt32(IN_DELETE_SELF) != 0 { return [.located(root, .removed)] }
            if mask & UInt32(IN_MOVE_SELF) != 0 { return [.located(root, .renamedUnpaired)] }
            return []
        }
        let kind = kind(mask)
        var notices: [SnapshotChangeNotice] = []
        for directory in directories {
            var entry = directory
            entry.append(record.name)
            notices.append(.located(path(entry, displayRoot: displayRoot), kind))
            // A folder's own allocation can change with its entries.
            if kind != .changed {
                notices.append(.located(path(directory, displayRoot: displayRoot), .changed))
            }
        }
        return notices
    }

    /// Records from the parent watch that name the scan root, as root
    /// notices; changes to siblings are ignored.
    static func parentNotices(
        for record: LinuxWatchRecord,
        rootName: [UInt8],
        displayRoot: String
    ) -> [SnapshotChangeNotice] {
        guard record.name == rootName else { return [] }
        let kind: SnapshotChangeKind = switch kind(record.mask) {
        case .renamedFrom, .renamedTo: .renamedUnpaired
        case let other: other
        }
        return [.located(path([], displayRoot: displayRoot), kind)]
    }

    static func kind(_ mask: UInt32) -> SnapshotChangeKind {
        if mask & UInt32(IN_CREATE) != 0 { return .created }
        if mask & UInt32(IN_DELETE) != 0 { return .removed }
        if mask & UInt32(IN_MOVED_FROM) != 0 { return .renamedFrom }
        if mask & UInt32(IN_MOVED_TO) != 0 { return .renamedTo }
        return .changed
    }

    /// Whether the record names a folder moved away from a watched one.
    static func removesDirectory(_ record: LinuxWatchRecord) -> Bool {
        !record.name.isEmpty
            && record.mask & UInt32(IN_ISDIR) != 0
            && record.mask & UInt32(IN_MOVED_FROM) != 0
    }

    /// Whether the record names a folder that appeared inside a watched one.
    static func addsDirectory(_ record: LinuxWatchRecord) -> Bool {
        !record.name.isEmpty
            && record.mask & UInt32(IN_ISDIR) != 0
            && record.mask & UInt32(IN_CREATE | IN_MOVED_TO) != 0
    }

    static func path(_ components: [[UInt8]], displayRoot: String) -> SnapshotChangePath {
        var display = displayRoot
        for component in components {
            if !display.hasSuffix("/") { display += "/" }
            display += String(decoding: component, as: UTF8.self)
        }
        return SnapshotChangePath(components: components, displayPath: display)
    }

    /// The display form of a root path: no trailing separator except the
    /// filesystem root's.
    static func displayRoot(_ path: String) -> String {
        var display = path
        while display.count > 1, display.hasSuffix("/") { display.removeLast() }
        return display
    }
}

/// A watch's root-relative paths. The scan's paths are held as it made them
/// (nil is the root's), one inline and a list only when a second path reaches
/// the same folder through a followed link, so a watch copies nothing until a
/// record needs its names. The first such record copies them once;
/// the watch keeps them, as the notices carry them, for its later records, as
/// it does for a folder the monitor found itself.
enum LinuxWatchPaths {
    case scanned(LinuxRelativePath?)
    /// Two or more of the scan's paths.
    case scannedList([LinuxRelativePath?])
    /// Each path's names; none once every path is forgotten.
    case named([[[UInt8]]])

    var isEmpty: Bool {
        if case let .named(paths) = self { paths.isEmpty } else { false }
    }

    func contains(_ path: LinuxRelativePath?) -> Bool {
        switch self {
        case let .scanned(first): LinuxRelativePath.same(first, path)
        case let .scannedList(paths): paths.contains { LinuxRelativePath.same($0, path) }
        case let .named(paths): paths.contains { LinuxRelativePath.path(path, equals: $0) }
        }
    }

    func contains(_ names: [[UInt8]]) -> Bool {
        switch self {
        case let .scanned(path): LinuxRelativePath.path(path, equals: names)
        case let .scannedList(paths): paths.contains { LinuxRelativePath.path($0, equals: names) }
        case let .named(paths): paths.contains(names)
        }
    }

    mutating func append(_ path: LinuxRelativePath?) {
        switch self {
        case let .scanned(first):
            self = .scannedList([first, path])
        case var .scannedList(paths):
            self = .named([])
            paths.append(path)
            self = .scannedList(paths)
        case let .named(paths):
            self = paths.isEmpty ? .scanned(path) : .named(paths + [LinuxRelativePath.components(path)])
        }
    }

    mutating func append(_ names: [[UInt8]]) {
        var paths = self.names()
        self = .named([])
        paths.append(names)
        self = .named(paths)
    }

    /// Each path's names, as the notices carry them: the scan's paths are
    /// copied the first time and kept as names from then on.
    mutating func names() -> [[[UInt8]]] {
        let names: [[[UInt8]]]
        switch self {
        case let .scanned(path): names = [LinuxRelativePath.components(path)]
        case let .scannedList(paths): names = paths.map(LinuxRelativePath.components)
        case let .named(paths): return paths
        }
        self = .named(names)
        return names
    }

    /// Removes the paths that `removed` names or holds, in place; whether
    /// any was removed.
    mutating func forget(_ removed: [[[UInt8]]]) -> Bool {
        func isRemoved(_ path: LinuxRelativePath?) -> Bool {
            removed.contains { LinuxRelativePath.path(path, startsWith: $0) }
        }
        func isRemoved(_ path: [[UInt8]]) -> Bool {
            removed.contains { path.count >= $0.count && path.starts(with: $0) }
        }
        switch self {
        case let .scanned(path):
            guard isRemoved(path) else { return false }
            self = .named([])
        case var .scannedList(paths):
            guard paths.contains(where: isRemoved) else { return false }
            self = .named([])
            paths.removeAll(where: isRemoved)
            self = paths.count == 1 ? .scanned(paths[0]) : paths.isEmpty ? .named([]) : .scannedList(paths)
        case var .named(paths):
            guard paths.contains(where: isRemoved) else { return false }
            self = .named([])
            paths.removeAll(where: isRemoved)
            self = .named(paths)
        }
        return true
    }
}

/// The inotify calls the monitor makes. Tests substitute failing ones rather
/// than exhausting the host's limits.
struct LinuxInotifyCalls: Sendable {
    var initialize: @Sendable () -> Int32
    var addWatch: @Sendable (_ descriptor: Int32, _ path: UnsafePointer<CChar>, _ mask: UInt32) -> Int32
    var removeWatch: @Sendable (_ descriptor: Int32, _ watch: Int32) -> Int32 = { inotify_rm_watch($0, $1) }

    static let system = LinuxInotifyCalls(
        initialize: { inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC)) },
        addWatch: { inotify_add_watch($0, $1, $2) }
    )
}

/// The calls that list a folder created or moved into place: the readable
/// open of the watched folder, each read of its stream, and the type check
/// of an entry the filesystem gives no type for. Tests substitute failing
/// ones.
struct LinuxListingCalls: Sendable {
    var open: @Sendable (_ directory: Int32) -> Int32
    var read: @Sendable (_ stream: OpaquePointer) -> UnsafeMutablePointer<dirent>?
    var status: @Sendable (
        _ directory: Int32, _ name: UnsafePointer<CChar>, _ status: UnsafeMutablePointer<stat>
    ) -> Int32

    static let system = LinuxListingCalls(
        open: { du_linux_open_readable_directory($0) },
        read: { readdir($0) },
        status: { fstatat($0, $1, $2, AT_SYMLINK_NOFOLLOW) }
    )
}

/// The open of a folder beneath the root that the monitor and the re-stat
/// make. Tests substitute the walk made where `openat2` is unavailable.
struct LinuxBeneathOpen: Sendable {
    var open: @Sendable (_ rootDescriptor: Int32, _ relativePath: UnsafePointer<CChar>) -> Int32

    static let system = LinuxBeneathOpen(open: { du_linux_open_directory_beneath($0, $1) })
}

/// One inotify instance with a watch per scanned folder, plus a watch per
/// folder created afterwards, delivering change notices from result
/// presentation onwards. Events before presentation are the snapshot's
/// baseline; folders created then are still watched.
final class LinuxInvalidationMonitor: @unchecked Sendable {
    let notices: AsyncStream<[SnapshotChangeNotice]>
    private let continuation: AsyncStream<[SnapshotChangeNotice]>.Continuation
    private let descriptor: Int32
    private let inotify: LinuxInotifyCalls
    private let beneathOpen: LinuxBeneathOpen
    private let listing: LinuxListingCalls
    private let root: LinuxRootLease
    private let displayRoot: String
    private let queue = DispatchQueue(
        label: "Diskit.linux-snapshot-invalidation",
        qos: .utility
    )
    private let queueKey = DispatchSpecificKey<Void>()
    private var readSource: DispatchSourceRead?
    /// Guards `directories` and `coverageLoss`; the scanner adds watches
    /// from its own threads.
    private let lock = NSLock()
    /// Root-relative paths of each watched folder. A folder reached by more
    /// than one path, through a followed link, has each of them.
    private var directories: [Int32: LinuxWatchPaths] = [:]
    /// Watches whose last path was forgotten since the queue was last empty.
    /// Guarded by `lock`.
    private var unplaced: Set<Int32> = []
    /// Watches removed with `inotify_rm_watch`. An event that races a
    /// removal can be queued after the watch's `IN_IGNORED`, which drops its
    /// entry, so a record for one of these means nothing. Guarded by `lock`.
    /// simplified: never pruned, since no later point rules such a record
    /// out; it grows by one number per retired watch for the monitor's life.
    /// If that ever matters, keep a bounded window of recent numbers.
    /// inotify numbers watches cyclically, so a number returns only after
    /// 2^31 adds, when `watchLocked` takes it back.
    private var retired: Set<Int32> = []
    /// Why the watch cannot cover the whole snapshot, reported at presentation.
    /// Recorded only before then, by `holdLoss`.
    private var coverageLoss: SnapshotChangeUnlocatedReason?
    /// Set with the first `coverageLoss`; read without `lock`.
    private let lossHeld = Atomic<Bool>(false)
    /// The watch on the root's parent, and the root's name in it. Set once
    /// before any record is read.
    private var parentWatch: (watch: Int32, rootName: [UInt8])?
    /// Whether monitoring has begun. Read on `queue`; set there under `lock`,
    /// so `watchLocked` can read it too.
    private var monitoring = false
    // Confined to `queue`.
    private var ended = false
    private var readFailed = false
    private var pending: [SnapshotChangeNotice] = []
    private var flushScheduled = false
    /// The buffer every read of the inotify descriptor fills, held for the
    /// monitor's life rather than allocated for each readiness event.
    private let eventBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65_536, alignment: 8)
    private static let coalescing = DispatchTimeInterval.milliseconds(50)

    init(
        root: LinuxRootLease,
        rootPath: String,
        inotify: LinuxInotifyCalls = .system,
        beneathOpen: LinuxBeneathOpen = .system,
        listing: LinuxListingCalls = .system
    ) {
        self.root = root
        self.inotify = inotify
        self.beneathOpen = beneathOpen
        self.listing = listing
        displayRoot = LinuxChangeNotices.displayRoot(rootPath)
        // Unbounded: the service consumes every batch; nothing may be dropped.
        let pair = AsyncStream.makeStream(of: [SnapshotChangeNotice].self)
        notices = pair.stream
        continuation = pair.continuation
        descriptor = inotify.initialize()
        guard descriptor >= 0 else {
            holdLoss(.watchFailed)
            return
        }

        watchParent(of: rootPath)
        queue.setSpecific(key: queueKey, value: ())
        let source = DispatchSource.makeReadSource(
            fileDescriptor: descriptor,
            queue: queue
        )
        source.setEventHandler { [weak self] in self?.drainEvents() }
        source.setCancelHandler { [descriptor] in close(descriptor) }
        readSource = source
        source.resume()
    }

    deinit {
        readSource?.cancel()
        if readSource != nil, DispatchQueue.getSpecific(key: queueKey) == nil {
            queue.sync {}
        }
        continuation.finish()
        eventBuffer.deallocate()
    }

    func source(
        restat: @escaping @Sendable (SnapshotChangePath) -> SnapshotRestat
    ) -> SnapshotInvalidationSource {
        SnapshotInvalidationSource(
            notices: notices,
            retaining: self,
            coverage: SnapshotChangeCoverage(newDirectories: true, movedDirectories: true),
            activation: .resultPresentation,
            restat: restat,
            beginMonitoring: { [weak self] in self?.beginMonitoring() }
        )
    }

    /// Whether a watch added now could still report anything: false once a
    /// loss held before monitoring begins will end it then. Read without the
    /// lock; a stale true only reaches `watchLocked`, which declines the add.
    var acceptsWatches: Bool { !lossHeld.load(ordering: .relaxed) }

    /// How many watches hold copied names (tests): a scanned folder's names
    /// are copied only once a record needs them.
    var namedWatchCount: Int {
        lock.withLock { directories.values.count { if case .named = $0 { true } else { false } } }
    }

    /// Watches a scanned folder, open as `directoryDescriptor`, at its
    /// root-relative path, which the monitor keeps. Returns whether the
    /// watch was added.
    @discardableResult
    func addWatch(descriptor directoryDescriptor: Int32, path: LinuxRelativePath?) -> Bool {
        guard descriptor >= 0 else { return false }
        return lock.withLock {
            watchLocked(descriptor: directoryDescriptor, path: path) != nil
        }
    }

    /// Watches the root's parent for the root's own name. The root's watch
    /// reports its move, but not its removal while the scan holds it open.
    /// Without a parent (the filesystem root) or a readable one, removal is
    /// still seen through the removal of the root's contents.
    private func watchParent(of rootPath: String) {
        let trimmed = LinuxChangeNotices.displayRoot(rootPath)
        guard trimmed != "/", let slash = trimmed.lastIndex(of: "/") else { return }
        let name = Array(trimmed[trimmed.index(after: slash)...].utf8)
        guard !name.isEmpty, name != [46], name != [46, 46] else { return }
        let parentPath = slash == trimmed.startIndex ? "/" : String(trimmed[..<slash])
        let mask = UInt32(
            IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_ONLYDIR | IN_EXCL_UNLINK
        )
        let watch = parentPath.withCString { inotify.addWatch(descriptor, $0, mask) }
        guard watch >= 0 else { return }
        parentWatch = (watch, name)
    }

    /// Adds a watch and records the scan's path for it. Returns the watch,
    /// or nil.
    private func watchLocked(descriptor directoryDescriptor: Int32, path: LinuxRelativePath?) -> Int32? {
        guard let watch = addWatchLocked(descriptor: directoryDescriptor) else { return nil }
        if directories[watch]?.contains(path) != true {
            directories[watch, default: .named([])].append(path)
        }
        return watch
    }

    /// Adds a watch and records the names the monitor found its folder by.
    /// Returns the watch, or nil.
    private func watchLocked(descriptor directoryDescriptor: Int32, names: [[UInt8]]) -> Int32? {
        guard let watch = addWatchLocked(descriptor: directoryDescriptor) else { return nil }
        if directories[watch]?.contains(names) != true {
            directories[watch, default: .named([])].append(names)
        }
        return watch
    }

    /// Adds a watch. Returns the watch, or nil. A failed add records a
    /// coverage loss only before monitoring begins: such a loss ends
    /// monitoring then, and nothing clears it, so no watch is added once one
    /// is held. After presentation `watchTree` reports a folder it cannot
    /// watch instead. A folder the scan cannot read either is already an
    /// incomplete entry; it is not a loss of coverage.
    private func addWatchLocked(descriptor directoryDescriptor: Int32) -> Int32? {
        if coverageLoss != nil { return nil }
        let mask = UInt32(
            IN_ATTRIB | IN_MODIFY | IN_CLOSE_WRITE | IN_CREATE | IN_DELETE
                | IN_MOVED_FROM | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF
                | IN_UNMOUNT | IN_ONLYDIR | IN_EXCL_UNLINK
        )
        let watch = Self.withDescriptorPath(directoryDescriptor) { inotify.addWatch(descriptor, $0, mask) }
        guard watch >= 0 else {
            let code = errno
            if !monitoring, code != EACCES, code != EPERM, code != ENOENT {
                holdLoss(.watchFailed)
            }
            return nil
        }
        retired.remove(watch)
        return watch
    }

    /// Keeps the first loss held before monitoring begins, which ends it
    /// then, and stops further watches. Called under `lock`, or from `init`.
    private func holdLoss(_ reason: SnapshotChangeUnlocatedReason) {
        if coverageLoss == nil { coverageLoss = reason }
        lossHeld.store(true, ordering: .relaxed)
    }

    /// The open descriptor's "/proc/self/fd/" path, NUL-terminated, built on
    /// the stack for the call `body` makes; `inotify_add_watch` copies it.
    private static func withDescriptorPath<T>(_ descriptor: Int32, _ body: (UnsafePointer<CChar>) -> T) -> T {
        // The prefix, at most 10 digits and the NUL.
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 25) { buffer in
            var end = buffer.initialize(fromContentsOf: "/proc/self/fd/".utf8)
            let digitsStart = end
            var value = UInt32(bitPattern: descriptor)
            repeat {
                buffer[end] = 48 + UInt8(value % 10)
                value /= 10
                end += 1
            } while value > 0
            var digits = UnsafeMutableBufferPointer(rebasing: buffer[digitsStart ..< end])
            digits.reverse()
            buffer[end] = 0
            return buffer.withMemoryRebound(to: CChar.self) { body($0.baseAddress!) }
        }
    }

    /// Removes these paths, and every path beneath them, from the watches
    /// that recorded them. A watch left without a path reports nothing, and
    /// is retired unless a record already queued places it again.
    private func forgetLocked(_ removedPaths: [[[UInt8]]]) {
        // Changed in place: assigning by key while iterating the dictionary
        // would copy it whole.
        var index = directories.startIndex
        while index != directories.endIndex {
            if directories.values[index].forget(removedPaths), directories.values[index].isEmpty {
                unplaced.insert(directories.keys[index])
            }
            directories.formIndex(after: &index)
        }
    }

    /// Removes the watches of folders left without a path in the root. Moved
    /// out of it, they would count against the user's watch limit and keep
    /// queuing records for changes outside the root. Called once the queue
    /// is empty, so a folder moved to another place in the root by records
    /// already queued keeps its watch; one that returns later is watched
    /// afresh, and listed, by `watchTree`. The watch's entry stays, without
    /// a path, for records queued before the removal, until the kernel's
    /// `IN_IGNORED` drops it.
    private func retireUnplacedWatches() {
        let refusal = lock.withLock { () -> Int32? in
            defer { unplaced.removeAll() }
            for watch in unplaced where directories[watch]?.isEmpty == true {
                retired.insert(watch)
                guard inotify.removeWatch(descriptor, watch) < 0 else { continue }
                let code = errno
                // EINVAL: the kernel removed the watch already, as when its
                // folder is deleted; its IN_IGNORED drops the entry.
                if code != EINVAL { return code }
            }
            return nil
        }
        // Any other refusal means the descriptor is not the inotify instance.
        if refusal != nil { lose(.watchFailed) }
    }

    func beginMonitoring() {
        let activate = { [self] in
            guard !monitoring else { return }
            if descriptor >= 0 { drainEvents() }
            let loss = lock.withLock {
                monitoring = true
                return coverageLoss
            }
            if let loss { end(loss) }
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            activate()
        } else {
            queue.sync(execute: activate)
        }
    }

    /// Reports a loss of coverage once; the service stops at the first.
    private func end(_ reason: SnapshotChangeUnlocatedReason) {
        guard !ended else { return }
        ended = true
        continuation.yield([.unlocated(reason)])
    }

    /// Reads every queued record. After the first reported loss, records are
    /// read and discarded so the read source stays quiet.
    private func drainEvents() {
        guard !readFailed else { return }
        while true {
            let count = read(descriptor, eventBuffer.baseAddress, eventBuffer.count)
            if count > 0 {
                guard !ended else { continue }
                guard let records = LinuxWatchRecord.parse(UnsafeRawBufferPointer(rebasing: eventBuffer[..<count])) else {
                    lose(.overflow)
                    continue
                }
                var batch: [SnapshotChangeNotice] = []
                for record in records { handle(record, into: &batch) }
                if monitoring, !ended, !batch.isEmpty {
                    pending += batch
                    scheduleFlush()
                }
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                retireUnplacedWatches()
                return
            } else {
                readFailed = true
                readSource?.cancel()
                lose(.watchFailed)
                return
            }
        }
    }

    /// Notices wait briefly so a burst becomes one batch: the rule judges a
    /// batch's net change, and a folder swap's renames can arrive in separate
    /// reads.
    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + Self.coalescing) { [weak self] in self?.flush() }
    }

    private func flush() {
        flushScheduled = false
        let batch = pending
        pending.removeAll()
        if !ended, !batch.isEmpty { continuation.yield(batch) }
    }

    /// A loss before presentation is reported when monitoring begins.
    private func lose(_ reason: SnapshotChangeUnlocatedReason) {
        if monitoring {
            end(reason)
        } else {
            lock.withLock { holdLoss(reason) }
        }
    }

    private func handle(_ record: LinuxWatchRecord, into batch: inout [SnapshotChangeNotice]) {
        if record.mask & UInt32(IN_Q_OVERFLOW) != 0 {
            lose(.overflow)
            return
        }
        if record.mask & UInt32(IN_UNMOUNT) != 0 {
            lose(.watchFailed)
            return
        }
        // Before monitoring begins no notice is built: `drainEvents` would
        // drop the batch.
        if let parentWatch, record.descriptor == parentWatch.watch {
            if monitoring {
                batch += LinuxChangeNotices.parentNotices(
                    for: record,
                    rootName: parentWatch.rootName,
                    displayRoot: displayRoot
                )
            }
            return
        }
        if record.mask & UInt32(IN_IGNORED) != 0 {
            _ = lock.withLock { directories.removeValue(forKey: record.descriptor) }
            return
        }
        let removesDirectory = LinuxChangeNotices.removesDirectory(record)
        let addsDirectory = LinuxChangeNotices.addsDirectory(record)
        // So before then a record needs its watch's paths only to forget a
        // folder moved away or to follow a new one.
        guard monitoring || removesDirectory || addsDirectory else { return }
        let paths = lock.withLock { directories[record.descriptor]?.names() }
        guard let paths else {
            if lock.withLock({ retired.contains(record.descriptor) }) { return }
            // Every other watch is recorded before its events can be read.
            if monitoring { end(.unspecified) }
            return
        }
        if monitoring {
            batch += LinuxChangeNotices.notices(for: record, directories: paths, displayRoot: displayRoot)
        }
        if removesDirectory {
            // Its watches move with it; the old paths no longer name them.
            lock.withLock {
                forgetLocked(paths.map { path in
                    var moved = path
                    moved.append(record.name)
                    return moved
                })
            }
        }
        guard addsDirectory else { return }
        // A folder created or moved into place is followed, and after
        // presentation its existing entries are reported as created, so
        // nothing written before its watch, or moved in with it, is missed.
        for path in paths {
            var folder = path
            folder.append(record.name)
            watchTree(folder, report: monitoring, into: &batch)
        }
    }

    /// Watches a new folder and every folder inside it. With `report`, each
    /// entry found is a created notice; a folder that cannot be watched, or
    /// listed to its end, is an unwatched one.
    private func watchTree(
        _ components: [[UInt8]],
        report: Bool,
        into batch: inout [SnapshotChangeNotice]
    ) {
        var pending = [components]
        while let folder = pending.popLast() {
            // Before presentation a folder is opened and listed only to watch
            // it and the folders in it, and a held loss allows no watch.
            if !report, !acceptsWatches { return }
            let opened = Self.openDirectory(root: root, components: folder, beneathOpen: beneathOpen)
            guard opened >= 0 else {
                // Gone already, or replaced by a non-folder: the created
                // notice's re-stat measures what is there now.
                let code = errno
                if code != ENOENT, code != ENOTDIR {
                    if report {
                        batch.append(.located(
                            LinuxChangeNotices.path(folder, displayRoot: displayRoot),
                            .unwatchedDirectory
                        ))
                    } else {
                        lock.withLock { holdLoss(.watchFailed) }
                    }
                }
                continue
            }
            defer { close(opened) }
            let watched = lock.withLock { watchLocked(descriptor: opened, names: folder) }
            guard watched != nil else {
                if report {
                    batch.append(.located(
                        LinuxChangeNotices.path(folder, displayRoot: displayRoot),
                        .unwatchedDirectory
                    ))
                }
                continue
            }
            let listed = Self.entries(of: opened, listing: listing)
            for (name, isDirectory) in listed.entries {
                var child = folder
                child.append(name)
                if report {
                    batch.append(.located(LinuxChangeNotices.path(child, displayRoot: displayRoot), .created))
                }
                if isDirectory { pending.append(child) }
            }
            if !listed.complete {
                // Entries here before the watch, and folders among them, may
                // be neither reported nor watched.
                if report {
                    batch.append(.located(
                        LinuxChangeNotices.path(folder, displayRoot: displayRoot),
                        .unwatchedDirectory
                    ))
                } else {
                    lock.withLock { holdLoss(.watchFailed) }
                }
            }
        }
    }

    static func openDirectory<Components: Collection>(
        root: LinuxRootLease,
        components: Components,
        beneathOpen: LinuxBeneathOpen
    ) -> Int32 where Components.Element == [UInt8] {
        guard !components.isEmpty else { return fcntl(root.descriptor, F_DUPFD_CLOEXEC, 0) }
        return LinuxMetadataAdapter.withNullTerminatedPath(components) { beneathOpen.open(root.descriptor, $0) }
    }

    /// A folder's entries, whether each is a folder, and whether the listing
    /// is complete: read to the folder's end, with every name read whole and
    /// every entry known to be a folder or not.
    private static func entries(
        of directory: Int32,
        listing: LinuxListingCalls
    ) -> (entries: [([UInt8], Bool)], complete: Bool) {
        let readable = listing.open(directory)
        guard readable >= 0 else { return ([], false) }
        guard let stream = fdopendir(readable) else {
            close(readable)
            return ([], false)
        }
        defer { closedir(stream) }
        var result: [([UInt8], Bool)] = []
        var complete = true
        while true {
            // A null result is the folder's end only if `errno` stays clear.
            errno = 0
            guard let entry = listing.read(stream) else {
                if errno != 0 { complete = false }
                break
            }
            // A name that cannot be read whole is left out, never cut short.
            guard let length = LinuxMetadataAdapter.rawNameLength(entry) else {
                complete = false
                continue
            }
            if LinuxMetadataAdapter.isDotName(entry, length: length) { continue }
            let name = LinuxMetadataAdapter.rawName(entry, length: length)
            var isDirectory = Int(entry.pointee.d_type) == Int(DT_DIR)
            if Int(entry.pointee.d_type) == Int(DT_UNKNOWN) {
                var status = stat()
                if listing.status(readable, LinuxMetadataAdapter.namePointer(entry), &status) == 0 {
                    isDirectory = status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
                } else if errno != ENOENT {
                    // Gone already is not a folder; any other failure may hide one.
                    complete = false
                }
            }
            result.append((name, isDirectory))
        }
        return (result, complete)
    }
}

extension LinuxMetadataAdapter {
    /// Measures one changed path as the scan did, beneath the scan's root
    /// descriptor: no symbolic links followed and no mount crossed. The root
    /// itself is checked by path, so a moved or replaced root is gone.
    /// `adapter` is held for every re-stat rather than made for each.
    static func restat(
        _ path: SnapshotChangePath,
        root: LinuxRootLease,
        rootPath: String,
        adapter: LinuxMetadataAdapter,
        beneathOpen: LinuxBeneathOpen = .system
    ) -> SnapshotRestat {
        guard let name = path.components.last else {
            do {
                let metadata = try rootPath.withCString {
                    try adapter.fileMetadata(directoryDescriptor: AT_FDCWD, name: $0, noFollow: true)
                }
                guard metadata.identity == root.identity else { return .notFound }
                return measure(metadata, root: root, adapter: adapter)
            } catch let LinuxAdapterError.io(_, code) where code == ENOENT || code == ENOTDIR {
                return .notFound
            } catch {
                return .failed
            }
        }
        // The parent's components in place, not copied.
        let parentComponents = path.components.dropLast()
        let parent = parentComponents.isEmpty
            ? root.descriptor
            : LinuxInvalidationMonitor.openDirectory(
                root: root,
                components: parentComponents,
                beneathOpen: beneathOpen
            )
        guard parent >= 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .notFound : .failed
        }
        defer { if parent != root.descriptor { close(parent) } }
        do {
            let metadata = try withNullTerminatedName(name) {
                try adapter.fileMetadata(directoryDescriptor: parent, name: $0, noFollow: true)
            }
            return measure(metadata, root: root, adapter: adapter)
        } catch let LinuxAdapterError.io(_, code) where code == ENOENT {
            return .notFound
        } catch {
            return .failed
        }
    }

    private static func measure(
        _ metadata: LinuxFileMetadata,
        root: LinuxRootLease,
        adapter: LinuxMetadataAdapter
    ) -> SnapshotRestat {
        let kind = adapter.nodeKind(mode: metadata.mode)
        // The scan does not measure a folder on another mount.
        if kind == .directory, metadata.identity.scope != root.identity.scope { return .failed }
        guard let bytes = metadata.allocatedBytes else { return .failed }
        return .present(kind: kind, bytes: bytes, sharedStorage: kind != .directory && metadata.linkCount > 1)
    }
}
