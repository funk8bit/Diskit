import CDiskitWindows
import DiskitScanner
import Foundation
import WinSDK

/// What one completed directory-change read means for the watch.
enum WindowsWatchDisposition: Equatable, Sendable {
    /// Records to parse; the watch re-arms.
    case records
    /// Notices were lost: zero bytes or `ERROR_NOTIFY_ENUM_DIR`.
    case overflow
    /// The watch failed and ends.
    case failed
    /// The watch was cancelled and ends quietly.
    case finish
}

enum WindowsWatchPolicy {
    static func disposition(
        succeeded: Bool,
        transferredBytes: Int,
        error: DWORD,
        cancelled: Bool
    ) -> WindowsWatchDisposition {
        if cancelled { return .finish }
        if !succeeded { return error == DWORD(ERROR_NOTIFY_ENUM_DIR) ? .overflow : .failed }
        return transferredBytes == 0 ? .overflow : .records
    }
}

/// Turns `FILE_NOTIFY_INFORMATION` records into change notices.
enum WindowsChangeNotices {
    private static let backslash: UInt16 = 0x5C

    /// Records from the recursive root watch. Nil for a malformed buffer.
    static func parse(_ bytes: [UInt8], displayRoot: String) -> [SnapshotChangeNotice]? {
        var notices: [SnapshotChangeNotice] = []
        let wellFormed = forEachRecord(bytes) { action, units in
            let components = units.split(separator: backslash, omittingEmptySubsequences: true)
                .map { utf16LE($0) }
            let display = displayRoot + "\\" + String(decoding: units, as: UTF16.self)
            notices.append(.located(SnapshotChangePath(components: components, displayPath: display), kind(action)))
        }
        return wellFormed ? notices : nil
    }

    /// Records from the parent watch that name the scan root, as root notices;
    /// changes to siblings are ignored. Nil for a malformed buffer.
    static func parseParent(
        _ bytes: [UInt8],
        rootNames: WindowsRootEntryNames,
        displayRoot: String
    ) -> [SnapshotChangeNotice]? {
        var notices: [SnapshotChangeNotice] = []
        let wellFormed = forEachRecord(bytes) { action, units in
            guard rootNames.matches(units) else { return }
            notices.append(.located(SnapshotChangePath(components: [], displayPath: displayRoot), kind(action)))
        }
        return wellFormed ? notices : nil
    }

    static func kind(_ action: UInt32) -> SnapshotChangeKind {
        switch action {
        case UInt32(FILE_ACTION_ADDED): .created
        case UInt32(FILE_ACTION_REMOVED): .removed
        case UInt32(FILE_ACTION_RENAMED_OLD_NAME): .renamedFrom
        case UInt32(FILE_ACTION_RENAMED_NEW_NAME): .renamedTo
        default: .changed
        }
    }

    /// Calls `body` with each record's action and name, in order; false for
    /// a malformed buffer, whose notices the caller drops. One buffer holds
    /// each name in turn: `body` reads it and keeps none of it.
    private static func forEachRecord(_ bytes: [UInt8], _ body: (UInt32, [UInt16]) -> Void) -> Bool {
        var units: [UInt16] = []
        var offset = 0
        while offset + 12 <= bytes.count {
            let next = Int(readUInt32(bytes, offset))
            let action = readUInt32(bytes, offset + 4)
            let length = Int(readUInt32(bytes, offset + 8))
            guard length.isMultiple(of: 2), offset + 12 + length <= bytes.count else { return false }
            units.removeAll(keepingCapacity: true)
            var at = offset + 12
            while at < offset + 12 + length {
                units.append(UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8)
                at += 2
            }
            body(action, units)
            if next == 0 { return true }
            guard next.isMultiple(of: 4), next >= 12, offset + next <= bytes.count else { return false }
            offset += next
        }
        return false
    }

    /// Windows is little-endian: the units' bytes are UTF-16LE.
    private static func utf16LE(_ units: ArraySlice<UInt16>) -> [UInt8] {
        units.withUnsafeBytes { Array($0) }
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 |
            UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}

/// The names a parent-directory record may give the scan root: its long name
/// as the filesystem stores it, then its 8.3 short name when it has a distinct
/// one (Windows reports either), compared by the parent directory's case rule.
struct WindowsRootEntryNames: Equatable, Sendable {
    let names: [[UInt16]]
    let caseSensitive: Bool

    func matches(_ units: [UInt16]) -> Bool {
        names.contains { name in
            // simplified: case is folded with the system's table, not the
            // volume's $UpCase table; they differ only for characters added to
            // Unicode after the volume was formatted. Upgrade: fold with the
            // volume's table.
            caseSensitive ? name == units : CompareStringOrdinal(
                name, Int32(name.count), units, Int32(units.count), true
            ) == CSTR_EQUAL
        }
    }

    /// The opened root's names and its parent's case rule, from their
    /// handles. `supplied`, the final component of the path the caller gave,
    /// stands in for the long name only when the root's final path cannot be
    /// read; the root then has no short name.
    static func of(root: HANDLE, parent: HANDLE, supplied: [UInt16]) -> Self {
        let path = try? WindowsMetadataAdapter.dosPath(root)
        var names = [path.map(finalComponent) ?? supplied]
        if let path, let short = shortName(path), short != names[0] { names.append(short) }
        var info = FILE_CASE_SENSITIVE_INFO()
        let queried = GetFileInformationByHandleEx(
            parent, FileCaseSensitiveInfo, &info, DWORD(MemoryLayout.size(ofValue: info))
        )
        // A filesystem without per-directory case sensitivity (FAT, exFAT,
        // ReFS) refuses the query, and its names ignore case.
        return Self(
            names: names,
            caseSensitive: queried && info.Flags & ULONG(FILE_CS_FLAG_CASE_SENSITIVE_DIR) != 0
        )
    }

    private static func finalComponent(_ path: [UInt16]) -> [UInt16] {
        Array(path.split(separator: 0x5C, omittingEmptySubsequences: true).last ?? [])
    }

    /// The short form of `path`'s final component; the long name itself when
    /// the volume made no short name. Nil when Windows cannot say.
    private static func shortName(_ path: [UInt16]) -> [UInt16]? {
        let source = path + [0]
        var capacity = path.count + 16
        while capacity <= 32_768 {
            var buffer = [WCHAR](repeating: 0, count: capacity)
            let length = Int(GetShortPathNameW(source, &buffer, DWORD(capacity)))
            guard length != 0 else { return nil }
            if length < capacity { return finalComponent(Array(buffer.prefix(length))) }
            capacity = length
        }
        return nil
    }
}

/// A recursive watch on the scan root, plus a parent watch for the root's own
/// name, delivering change notices from result presentation onwards. Each
/// watch waits on its own thread, never on a cooperative-pool thread, and the
/// watches let go of the volume when Windows asks to remove its device.
final class WindowsInvalidationMonitor: @unchecked Sendable {
    typealias Parse = @Sendable ([UInt8]) -> [SnapshotChangeNotice]?

    let notices: AsyncStream<[SnapshotChangeNotice]>
    private let continuation: AsyncStream<[SnapshotChangeNotice]>.Continuation
    private let watches: [(watch: WindowsChangeWatch, parse: Parse)]
    private let lock = NSLock()
    private var monitoring = false
    private var released = false
    let removal: WindowsDeviceRemovalRegistration?

    static func source(
        atPath path: String,
        restat: @escaping @Sendable (SnapshotChangePath) -> SnapshotRestat
    ) -> SnapshotInvalidationSource? {
        guard let monitor = WindowsInvalidationMonitor(path: path) else { return nil }
        return SnapshotInvalidationSource(
            notices: monitor.notices,
            retaining: monitor,
            coverage: SnapshotChangeCoverage(newDirectories: true),
            activation: .resultPresentation,
            restat: restat,
            beginMonitoring: { [weak monitor] in monitor?.beginMonitoring() }
        )
    }

    /// The display form of a root path: backslashes, no trailing separator
    /// except a drive root's.
    static func displayRoot(_ path: String) -> String {
        var display = path.replacingOccurrences(of: "/", with: "\\")
        while display.count > 3, display.hasSuffix("\\") { display.removeLast() }
        if display.hasSuffix("\\") { display.removeLast() }
        return display
    }

    convenience init?(path: String) {
        let selected = URL(fileURLWithPath: path).standardizedFileURL
        let displayRoot = Self.displayRoot(path)
        guard let rootWatch = WindowsChangeWatch(path: selected.path, subtree: true) else { return nil }
        let parent = selected.deletingLastPathComponent()
        var parentWatch: (WindowsChangeWatch, Parse)?
        if parent.path != selected.path {
            // An unreadable parent costs only the root's own rename or removal;
            // the root watch still covers everything inside it.
            // A link ending the parent path is followed, as the root's own
            // path followed it: the watch is on the folder holding the root,
            // not on a junction that names it.
            if let watch = WindowsChangeWatch(path: parent.path, subtree: false, followsLink: true) {
                // Parent records name the root as the filesystem does, not as
                // the caller spelled it.
                let rootNames = WindowsRootEntryNames.of(
                    root: rootWatch.directoryHandle,
                    parent: watch.directoryHandle,
                    supplied: Array(selected.lastPathComponent.utf16)
                )
                parentWatch = (watch, {
                    WindowsChangeNotices.parseParent($0, rootNames: rootNames, displayRoot: displayRoot)
                })
            }
        }
        self.init(
            root: (rootWatch, { WindowsChangeNotices.parse($0, displayRoot: displayRoot) }),
            parent: parentWatch
        )
    }

    init(
        root: (WindowsChangeWatch, Parse),
        parent: (WindowsChangeWatch, Parse)?,
        deviceRemoval: WindowsDeviceRemovalSystem = .configManager
    ) {
        var created = [(watch: root.0, parse: root.1)]
        if let parent { created.append((watch: parent.0, parse: parent.1)) }
        // Unbounded: the service consumes every batch; nothing may be dropped.
        let pair = AsyncStream.makeStream(of: [SnapshotChangeNotice].self)
        notices = pair.stream
        continuation = pair.continuation
        watches = created
        removal = WindowsDeviceRemovalRegistration(handle: root.0.directoryHandle, system: deviceRemoval)
        // The callback may release the monitor's last owner, so this deinit
        // can run on the callback thread; unregister() allows for that.
        removal?.onRemoval = { [weak self] in self?.releaseForDeviceRemoval() }
    }

    var watchesParent: Bool { watches.count > 1 }
    var registeredForDeviceRemoval: Bool { removal != nil }

    func beginMonitoring() {
        lock.withLock {
            guard !monitoring, !released else { return }
            monitoring = true
            for (watch, parse) in watches {
                watch.start { [continuation] event in
                    switch event {
                    case let .records(bytes):
                        guard let batch = parse(bytes) else {
                            continuation.yield([.unlocated(.overflow)])
                            return false
                        }
                        if !batch.isEmpty { continuation.yield(batch) }
                        return true
                    case .overflow:
                        continuation.yield([.unlocated(.overflow)])
                        return false
                    case .failed:
                        continuation.yield([.unlocated(.watchFailed)])
                        return false
                    }
                }
            }
        }
    }

    /// The volume's device is going away: close every watch handle before
    /// returning, so the removal is not vetoed, and report that monitoring
    /// stopped. Later requests to begin monitoring do nothing.
    func releaseForDeviceRemoval() {
        let first = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        guard first else { return }
        for (watch, _) in watches { watch.close() }
        continuation.yield([.unlocated(.watchFailed)])
    }

    deinit {
        removal?.unregister()
        for (watch, _) in watches { watch.cancel() }
        continuation.finish()
    }
}

/// The system calls behind a device-removal registration; tests substitute
/// their own to drive the callback.
struct WindowsDeviceRemovalSystem: Sendable {
    /// Registers `callback(context)` for removal of the device behind the
    /// handle. Nil when refused.
    let register: @Sendable (HANDLE, DUDeviceRemovalCallback, UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
    /// Ends a registration, waiting for callbacks in progress.
    let unregister: @Sendable (UnsafeMutableRawPointer) -> Void

    static let configManager = Self(
        register: { du_register_device_removal($0, $1, $2) },
        unregister: { du_unregister_device_removal($0) }
    )
}

/// Removal notification for the device behind a handle (`CM_Register_Notification`).
final class WindowsDeviceRemovalRegistration: @unchecked Sendable {
    /// What the system callback reaches. The system registration holds it
    /// retained until the registration has ended, so a callback that arrives
    /// while a deferred unregister is pending never reaches freed memory.
    private final class Target: @unchecked Sendable {
        let lock = NSLock()
        var handler: (@Sendable () -> Void)?
    }

    /// Threads running a removal callback now. Microsoft: "Do not call
    /// CM_Unregister_Notification from a notification callback. Doing so may
    /// cause a deadlock because CM_Unregister_Notification waits for pending
    /// callbacks to finish" (CM_Unregister_Notification, Remarks).
    private final class CallbackThreads: @unchecked Sendable {
        private let lock = NSLock()
        private var running: [DWORD] = []

        func enter() { lock.withLock { running.append(GetCurrentThreadId()) } }

        func leave() {
            let thread = GetCurrentThreadId()
            lock.withLock { if let index = running.firstIndex(of: thread) { running.remove(at: index) } }
        }

        var includesCurrent: Bool {
            let thread = GetCurrentThreadId()
            return lock.withLock { running.contains(thread) }
        }
    }

    private struct Pending: @unchecked Sendable {
        let registration: UnsafeMutableRawPointer
        let target: Unmanaged<Target>
    }

    private static let callbackThreads = CallbackThreads()
    private let system: WindowsDeviceRemovalSystem
    private let target = Target()
    private let lock = NSLock()
    private var registration: UnsafeMutableRawPointer?

    var onRemoval: (@Sendable () -> Void)? {
        get { target.lock.withLock { target.handler } }
        set { target.lock.withLock { target.handler = newValue } }
    }

    init?(handle: HANDLE, system: WindowsDeviceRemovalSystem = .configManager) {
        self.system = system
        let context = Unmanaged.passRetained(target)
        guard let registered = system.register(
            handle,
            { context in
                guard let context else { return }
                let target = Unmanaged<Target>.fromOpaque(context).takeUnretainedValue()
                WindowsDeviceRemovalRegistration.callbackThreads.enter()
                defer { WindowsDeviceRemovalRegistration.callbackThreads.leave() }
                target.lock.withLock { target.handler }?()
            },
            context.toOpaque()
        ) else {
            context.release()
            return nil
        }
        registration = registered
    }

    /// Ends the registration; no handler starts after this returns. Off a
    /// removal callback, it waits for a callback in progress. On one, where
    /// waiting would deadlock (the callback can release the monitor's last
    /// owner), the system unregister runs on another thread instead, as
    /// Microsoft's Remarks direct.
    func unregister() {
        let current = lock.withLock { () -> UnsafeMutableRawPointer? in
            defer { registration = nil }
            return registration
        }
        guard let current else { return }
        onRemoval = nil
        let pending = Pending(registration: current, target: Unmanaged.passUnretained(target))
        let system = system
        let end: @Sendable () -> Void = {
            system.unregister(pending.registration)
            pending.target.release()
        }
        if Self.callbackThreads.includesCurrent {
            DispatchQueue.global().async(execute: end)
        } else {
            end()
        }
    }

    deinit { unregister() }
}

final class WindowsChangeWatch: @unchecked Sendable {
    enum Event {
        case records([UInt8])
        case overflow
        case failed
    }

    private enum ReadStart {
        case issued
        case stopped
        case failed
    }

    private static let capacity = 64 * 1_024
    private let handle: HANDLE
    private let event: HANDLE
    private let buffer: UnsafeMutableRawPointer
    private let overlapped: UnsafeMutablePointer<OVERLAPPED>
    private let subtree: Bool
    // Guards the stop flag, the handle's lifetime and the issue of each read,
    // so a read is never issued after cancel() has run.
    private let lock = NSLock()
    private var stopped = false
    private var handleClosed = false
    private var thread: Thread?
    private let finished = DispatchSemaphore(value: 0)

    /// `followsLink` opens the object a link at the end of `path` refers to,
    /// rather than the link itself.
    init?(path: String, subtree: Bool, followsLink: Bool = false) {
        let link = followsLink ? 0 : FILE_FLAG_OPEN_REPARSE_POINT
        let opened = path.withWatchWideString {
            // Attribute reads let the monitor query a parent's case rule.
            CreateFileW(
                $0,
                DWORD(FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | link | FILE_FLAG_OVERLAPPED),
                nil
            )
        }
        guard opened != INVALID_HANDLE_VALUE, let opened else { return nil }
        guard let createdEvent = CreateEventW(nil, true, false, nil) else {
            CloseHandle(opened)
            return nil
        }
        handle = opened
        event = createdEvent
        buffer = .allocate(byteCount: Self.capacity, alignment: 8)
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: Self.capacity)
        overlapped = .allocate(capacity: 1)
        overlapped.initialize(to: OVERLAPPED())
        overlapped.pointee.hEvent = createdEvent
        self.subtree = subtree
    }

    deinit {
        overlapped.deinitialize(count: 1)
        overlapped.deallocate()
        buffer.deallocate()
        CloseHandle(event)
        if !handleClosed { CloseHandle(handle) }
    }

    /// The watched directory's handle, for device-removal registration.
    var directoryHandle: HANDLE { handle }

    var isClosed: Bool { lock.withLock { handleClosed } }

    /// Waits for changes on a dedicated thread until `deliver` returns false,
    /// the watch fails or it is cancelled. The thread keeps the watch alive.
    /// The first read is issued before this returns: Windows records changes
    /// only from the first read on, so a change made right after the caller
    /// begins monitoring is never missed.
    func start(_ deliver: @escaping @Sendable (Event) -> Bool) {
        let first = issueRead()
        let thread = Thread { [self] in
            run(deliver, first: first)
            finished.signal()
        }
        thread.name = "diskit change watch"
        thread.stackSize = 256 * 1_024
        lock.withLock { self.thread = thread }
        thread.start()
    }

    func cancel() {
        lock.withLock {
            stopped = true
            if !handleClosed { _ = CancelIoEx(handle, overlapped) }
        }
    }

    /// Stops the watch and closes its directory handle before returning.
    func close() {
        cancel()
        if lock.withLock({ thread != nil }) { finished.wait() }
        lock.withLock {
            guard !handleClosed else { return }
            CloseHandle(handle)
            handleClosed = true
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    func run(_ deliver: (Event) -> Bool) {
        run(deliver, first: issueRead())
    }

    private func run(_ deliver: (Event) -> Bool, first: ReadStart) {
        // Each read's bytes, copied into one array held for the watch: the
        // delivery parses them before the next read.
        var bytes: [UInt8] = []
        switch first {
        case .issued: break
        case .stopped: return
        case .failed:
            if !isStopped { _ = deliver(.failed) }
            return
        }
        while true {
            guard WaitForSingleObject(event, DWORD(INFINITE)) == WAIT_OBJECT_0 else {
                if !isStopped { _ = deliver(.failed) }
                return
            }
            var transferred: DWORD = 0
            let succeeded = GetOverlappedResult(handle, overlapped, &transferred, false)
            let error = succeeded ? DWORD(0) : GetLastError()
            let byteCount = Int(transferred)
            switch WindowsWatchPolicy.disposition(
                succeeded: succeeded,
                transferredBytes: byteCount,
                error: error,
                cancelled: isStopped || error == DWORD(ERROR_OPERATION_ABORTED)
            ) {
            case .finish:
                return
            case .overflow:
                _ = deliver(.overflow)
                return
            case .failed:
                _ = deliver(.failed)
                return
            case .records:
                bytes.removeAll(keepingCapacity: true)
                bytes.append(contentsOf: UnsafeBufferPointer(
                    start: buffer.assumingMemoryBound(to: UInt8.self),
                    count: byteCount
                ))
                guard deliver(.records(bytes)) else { return }
            }
            switch issueRead() {
            case .issued: continue
            case .stopped: return
            case .failed:
                if !isStopped { _ = deliver(.failed) }
                return
            }
        }
    }

    private func issueRead() -> ReadStart {
        lock.withLock {
            guard !stopped, !handleClosed else { return .stopped }
            // Not zeroed again: only the bytes a read transfers are read.
            overlapped.pointee = OVERLAPPED()
            overlapped.pointee.hEvent = event
            guard ResetEvent(event) else { return .failed }
            let filters = DWORD(
                FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME |
                FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_ATTRIBUTES |
                FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_CREATION |
                FILE_NOTIFY_CHANGE_SECURITY
            )
            return ReadDirectoryChangesW(
                handle,
                buffer,
                DWORD(Self.capacity),
                subtree,
                filters,
                nil,
                overlapped,
                nil
            ) ? .issued : .failed
        }
    }
}

private extension String {
    func withWatchWideString<Result>(
        _ body: (UnsafePointer<WCHAR>) throws -> Result
    ) rethrows -> Result {
        var units = Array(utf16)
        units.append(0)
        return try units.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}
