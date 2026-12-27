import CDiskitWindows
import DiskitScanner
import Foundation
import Testing
import WinSDK
@testable import DiskitWindowsAdapter

/// Handles, watch threads and device release.
@Suite("Windows adapter resources", .serialized)
struct WindowsResourceTests {
    @Test func discoveredDirectoriesHoldNoHandleUntilEnumerated() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let width = 1_500
        for index in 0..<width {
            let folder = root.appendingPathComponent(String(format: "folder-%04d", index), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([1]).write(to: folder.appendingPathComponent("item.bin"))
        }
        let sampler = HandleSampler()
        sampler.start()
        // Stops the sampling thread on every exit, including a start failure.
        defer { _ = sampler.stop() }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: WindowsMetadataAdapter().scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished = false
        for await event in handle.events {
            if case .finished = event { finished = true; break }
            if case .failed = event { break }
        }
        let growth = sampler.stop()
        try #require(finished)
        let summary = try await service.summary(handle.id)
        #expect(summary.nodeCount == 1 + width * 2)
        // Each discovered folder once kept its handle until it was
        // enumerated, so this scan would hold about 1,500 at once.
        #expect(growth < 300, "open handles grew by \(growth) during the scan")
    }

    @Test func aDirectoryReplacedBeforeItsEnumerationIsReported() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 4_097).write(to: folder.appendingPathComponent("original.bin"))
        try Data([1]).write(to: root.appendingPathComponent("zz-trigger.txt"))

        // "folder" is discovered first; while its later sibling is inspected,
        // it is moved away and a new folder takes its name.
        let folderPath = folder.path
        let movedPath = moved.path
        let adapter = WindowsMetadataAdapter(beforeEntryOpen: { component in
            guard component.displayName == "zz-trigger.txt" else { return }
            let renamed = folderPath.withResourceWideString { source in
                movedPath.withResourceWideString { destination in MoveFileW(source, destination) }
            }
            guard renamed else { return }
            _ = folderPath.withResourceWideString { CreateDirectoryW($0, nil) }
            _ = (folderPath + "\\replacement.bin").withResourceWideString {
                let created = CreateFileW($0, DWORD(GENERIC_WRITE), 0, nil, DWORD(CREATE_NEW),
                                          DWORD(FILE_ATTRIBUTE_NORMAL), nil)
                if created != INVALID_HANDLE_VALUE, let created { CloseHandle(created) }
                return true
            }
        })
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: adapter.scanRootToken(atPath: root.path),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        var finished: ScanFinished?
        for await event in handle.events {
            if case let .finished(value) = event { finished = value; break }
            if case .failed = event { break }
        }
        let result = try #require(finished)
        #expect(FileManager.default.fileExists(atPath: moved.path))
        #expect(result.warnings.contains(.vanishedOrReplaced))
        let root0 = NodeID(rawValue: 0)
        let hierarchy = try await service.projection(HierarchyQuery(scan: handle.id, focusedNode: root0, visibleDepth: 2))
        let item = try #require(hierarchy.items.first { $0.displayName == "folder" })
        // Neither the moved folder's file nor the stranger's is attributed.
        #expect(!hierarchy.items.contains { $0.displayName == "original.bin" || $0.displayName == "replacement.bin" })
        #expect(item.record.completeness != .complete)
    }

    @Test func watchesDoNotOccupyCooperativeThreads() async throws {
        let count = ProcessInfo.processInfo.activeProcessorCount + 4
        var roots: [URL] = []
        var monitors: [WindowsInvalidationMonitor] = []
        defer { for root in roots { try? FileManager.default.removeItem(at: root) } }
        for _ in 0..<count {
            let root = try makeRoot()
            roots.append(root)
            let monitor = try #require(WindowsInvalidationMonitor(path: root.path))
            monitor.beginMonitoring()
            monitors.append(monitor)
        }
        // Each monitor waits on root and parent watches. On cooperative
        // threads they would leave none free for this task.
        let ran = DispatchSemaphore(value: 0)
        Task.detached { ran.signal() }
        #expect(ran.wait(timeout: .now() + 10) == .success)
        monitors.removeAll()
    }

    @Test func deviceRemovalClosesWatchHandlesAndReportsMonitoringStopped() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let monitor = try #require(WindowsInvalidationMonitor(path: root.path))
        #expect(monitor.registeredForDeviceRemoval)
        monitor.beginMonitoring()
        #expect(!exclusiveOpenSucceeds(root), "the watch handle should be open while monitoring")
        // The callback Windows makes when the drive is about to be removed.
        monitor.releaseForDeviceRemoval()
        #expect(exclusiveOpenSucceeds(root), "the watch handles should be closed after release")
        var iterator = monitor.notices.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == [.unlocated(.watchFailed)])
        monitor.beginMonitoring()
        #expect(exclusiveOpenSucceeds(root))
    }

    /// The removal callback can release the monitor's last owner,
    /// so the monitor's deinit runs on the callback thread. The registration
    /// must then end from another thread: the system unregister waits for
    /// callbacks in progress, so calling it there waits on itself.
    @Test func aMonitorReleasedByItsRemovalCallbackUnregistersOffThatThread() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = FakeDeviceRemovalSystem()
        let rootWatch = try #require(WindowsChangeWatch(path: root.path, subtree: true))
        let display = WindowsInvalidationMonitor.displayRoot(root.path)
        let owner = MonitorOwner(WindowsInvalidationMonitor(
            root: (rootWatch, { WindowsChangeNotices.parse($0, displayRoot: display) }),
            parent: nil,
            deviceRemoval: system.functions
        ))
        let handled = LockedCount()
        do {
            let registration = try #require(owner.monitor?.removal)
            let release = registration.onRemoval
            // The service's invalidation task drops its reference once
            // monitoring stops, which can leave the callback thread's
            // temporary reference the last. Dropping the last reference
            // inside the callback, after the monitor's own handler, gives
            // that ordering every time. The test keeps no reference to the
            // registration, so it too is released inside its callback.
            registration.onRemoval = { [owner] in
                handled.increment()
                release?()
                owner.release()
            }
        }
        owner.monitor?.beginMonitoring()
        #expect(system.deliverRemoval(), "the removal callback should return")
        #expect(system.waitForUnregister(), "the registration should end")
        #expect(owner.monitor == nil)
        #expect(!system.unregisteredOnCallbackThread, "the unregister ran on the callback thread")
        #expect(!system.unregisterWaitedOnItself, "the unregister waited on its own callback")
        #expect(handled.value == 1, "a callback during the deferred unregister should reach no handler")
        #expect(exclusiveOpenSucceeds(root), "the watch handles should be closed after release")
    }

    @Test func aCancelledWatchNeverIssuesAnotherRead() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let watch = try #require(WindowsChangeWatch(path: root.path, subtree: true))
        watch.cancel()
        let returned = DispatchSemaphore(value: 0)
        let delivered = LockedFlag()
        let thread = Thread {
            watch.run { _ in delivered.set(); return true }
            returned.signal()
        }
        thread.start()
        // With the read refused after cancel(), run returns at once instead of
        // waiting forever on a read nothing will cancel.
        #expect(returned.wait(timeout: .now() + 5) == .success)
        #expect(!delivered.value)
        watch.close()
        #expect(watch.isClosed)
    }

    @Test func aMonitorWithoutItsParentWatchStillWatchesTheRoot() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let rootWatch = try #require(WindowsChangeWatch(path: root.path, subtree: true))
        let display = WindowsInvalidationMonitor.displayRoot(root.path)
        let monitor = WindowsInvalidationMonitor(
            root: (rootWatch, { WindowsChangeNotices.parse($0, displayRoot: display) }),
            parent: nil
        )
        #expect(!monitor.watchesParent)
        monitor.beginMonitoring()
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("created.bin"))
        let notice = await withTaskGroup(of: [SnapshotChangeNotice]?.self) { group in
            group.addTask {
                var iterator = monitor.notices.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let batch = try #require(notice)
        #expect(batch.contains { notice in
            if case let .located(path, _) = notice { return path.displayPath.hasSuffix("created.bin") }
            return false
        })
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-resource-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    /// An open that shares nothing succeeds only when no other handle with
    /// data access is open on the directory.
    private func exclusiveOpenSucceeds(_ url: URL) -> Bool {
        let handle = url.path.withResourceWideString {
            CreateFileW($0, DWORD(FILE_LIST_DIRECTORY), 0, nil, DWORD(OPEN_EXISTING),
                        DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil)
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else { return false }
        CloseHandle(handle)
        return true
    }
}

/// Peak growth of this process's open handle count while it runs.
private final class HandleSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var peak: DWORD = 0
    private var baseline: DWORD = 0
    private let done = DispatchSemaphore(value: 0)

    private static func count() -> DWORD {
        var value: DWORD = 0
        GetProcessHandleCount(GetCurrentProcess(), &value)
        return value
    }

    func start() {
        baseline = Self.count()
        peak = baseline
        running = true
        Thread { [self] in
            while lock.withLock({ running }) {
                let current = Self.count()
                lock.withLock { peak = max(peak, current) }
                Thread.sleep(forTimeInterval: 0.001)
            }
            done.signal()
        }.start()
    }

    /// The peak growth. Idempotent: a later call returns the same growth
    /// without waiting again.
    func stop() -> Int {
        let wasRunning = lock.withLock {
            defer { running = false }
            return running
        }
        if wasRunning { done.wait() }
        return lock.withLock { Int(peak) - Int(baseline) }
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// The monitor's only owner, as the service's invalidation source is.
private final class MonitorOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var held: WindowsInvalidationMonitor?
    init(_ monitor: WindowsInvalidationMonitor) { held = monitor }
    var monitor: WindowsInvalidationMonitor? { lock.withLock { held } }
    /// Drops the monitor on the calling thread.
    func release() { lock.withLock { held = nil } }
}

/// Stands in for the Configuration Manager. It delivers the removal callback
/// on a thread of its own and, like CM_Unregister_Notification, makes an
/// unregister wait for callbacks in progress, so an unregister from inside a
/// callback waits on itself. That wait gives up after a few seconds and is
/// recorded, where Windows would deadlock, and nothing is delivered after it.
/// Otherwise, before the unregister takes effect, it delivers one more
/// callback, as Microsoft warns can happen.
private final class FakeDeviceRemovalSystem: @unchecked Sendable {
    private let condition = NSCondition()
    private var callback: DUDeviceRemovalCallback?
    private var context: UnsafeMutableRawPointer?
    private var running = 0
    private var callbackThread: DWORD = 0
    private var unregisteredOn: DWORD?
    private var waitedOnItself = false
    private let unregistered = DispatchSemaphore(value: 0)

    var functions: WindowsDeviceRemovalSystem {
        WindowsDeviceRemovalSystem(
            register: { [self] _, callback, context in
                locked {
                    self.callback = callback
                    self.context = context
                }
                return UnsafeMutableRawPointer(bitPattern: 1)
            },
            unregister: { [self] _ in unregister() }
        )
    }

    var unregisteredOnCallbackThread: Bool { locked { unregisteredOn == callbackThread } }
    var unregisterWaitedOnItself: Bool { locked { waitedOnItself } }

    /// Delivers one removal callback on a new thread; true once it returns.
    func deliverRemoval() -> Bool {
        let returned = DispatchSemaphore(value: 0)
        Thread { [self] in
            let (callback, context) = locked { () -> (DUDeviceRemovalCallback?, UnsafeMutableRawPointer?) in
                running += 1
                callbackThread = GetCurrentThreadId()
                return (self.callback, self.context)
            }
            callback?(context)
            locked {
                running -= 1
                condition.broadcast()
            }
            returned.signal()
        }.start()
        return returned.wait(timeout: .now() + 30) == .success
    }

    func waitForUnregister() -> Bool {
        unregistered.wait(timeout: .now() + 30) == .success
    }

    private func unregister() {
        let late = locked { () -> (DUDeviceRemovalCallback?, UnsafeMutableRawPointer?)? in
            unregisteredOn = GetCurrentThreadId()
            let deadline = Date().addingTimeInterval(3)
            while running > 0, condition.wait(until: deadline) {}
            waitedOnItself = running > 0
            return waitedOnItself ? nil : (callback, context)
        }
        if let (callback, context) = late { callback?(context) }
        locked {
            callback = nil
            context = nil
        }
        unregistered.signal()
    }

    private func locked<Result>(_ body: () -> Result) -> Result {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

private extension String {
    func withResourceWideString<Result>(_ body: (UnsafePointer<WCHAR>) throws -> Result) rethrows -> Result {
        var units = Array(utf16)
        units.append(0)
        return try units.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}
