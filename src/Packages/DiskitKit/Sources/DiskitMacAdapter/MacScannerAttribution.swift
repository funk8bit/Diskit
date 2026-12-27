import Foundation

public struct MacScannerAttributionSnapshot: Sendable {
    public var directoryCount: UInt64 = 0
    public var bulkAttemptCount: UInt64 = 0
    public var bulkCompletedCount: UInt64 = 0
    public var bulkFallbackDirectoryCount: UInt64 = 0
    public var bulkBufferAllocationCount: UInt64 = 0
    public var bulkBufferCheckoutCount: UInt64 = 0
    public var peakSimultaneousBulkBufferCheckouts: UInt64 = 0
    public var bulkBufferAllocationBytes: UInt64 = 0
    public var bulkCallCount: UInt64 = 0
    public var bulkRecordCount: UInt64 = 0
    public var bulkRecordBytes: UInt64 = 0
    public var inspectionCount: UInt64 = 0
    public var fallbackInspectionCount: UInt64 = 0
    public var rawNameCopyAllocationCount: UInt64 = 0
    public var rawNameCopyBytes: UInt64 = 0
    public var clockReadCount: UInt64 = 0
    public var directoryReopenAndValidationNanoseconds: UInt64 = 0
    public var bulkSyscallNanoseconds: UInt64 = 0
    public var bulkDecodeNanoseconds: UInt64 = 0
    public var inspectionNanoseconds: UInt64 = 0
    public var fallbackInspectionNanoseconds: UInt64 = 0

    mutating func add(_ other: Self) {
        directoryCount &+= other.directoryCount
        bulkAttemptCount &+= other.bulkAttemptCount
        bulkCompletedCount &+= other.bulkCompletedCount
        bulkFallbackDirectoryCount &+= other.bulkFallbackDirectoryCount
        bulkBufferAllocationCount &+= other.bulkBufferAllocationCount
        bulkBufferCheckoutCount &+= other.bulkBufferCheckoutCount
        bulkBufferAllocationBytes &+= other.bulkBufferAllocationBytes
        bulkCallCount &+= other.bulkCallCount
        bulkRecordCount &+= other.bulkRecordCount
        bulkRecordBytes &+= other.bulkRecordBytes
        inspectionCount &+= other.inspectionCount
        fallbackInspectionCount &+= other.fallbackInspectionCount
        rawNameCopyAllocationCount &+= other.rawNameCopyAllocationCount
        rawNameCopyBytes &+= other.rawNameCopyBytes
        clockReadCount &+= other.clockReadCount
        directoryReopenAndValidationNanoseconds &+=
            other.directoryReopenAndValidationNanoseconds
        bulkSyscallNanoseconds &+= other.bulkSyscallNanoseconds
        bulkDecodeNanoseconds &+= other.bulkDecodeNanoseconds
        inspectionNanoseconds &+= other.inspectionNanoseconds
        fallbackInspectionNanoseconds &+= other.fallbackInspectionNanoseconds
    }
}

/// Opt-in aggregate scanner measurement. Ordinary callers that do not supply
/// a recorder avoid clock reads and synchronization.
public final class MacScannerAttribution: @unchecked Sendable {
    private let lock = NSLock()
    private var value = MacScannerAttributionSnapshot()
    private var activeBulkBufferCheckouts: UInt64 = 0

    public init() {}

    func record(_ sample: MacScannerAttributionSnapshot) {
        lock.lock()
        value.add(sample)
        lock.unlock()
    }

    /// Runs `body` with a sample in this frame to count into, then records
    /// the sample once. Nothing is allocated. Kept out of line so that the
    /// sample's stack protector stays out of the listing's frame, which runs
    /// without attribution too.
    @inline(never)
    func withSample<T>(
        _ body: (UnsafeMutablePointer<MacScannerAttributionSnapshot>) throws -> T
    ) rethrows -> T {
        var sample = MacScannerAttributionSnapshot()
        defer { record(sample) }
        return try withUnsafeMutablePointer(to: &sample, body)
    }

    func checkOutBulkBuffer() {
        lock.lock()
        activeBulkBufferCheckouts &+= 1
        value.peakSimultaneousBulkBufferCheckouts = max(
            value.peakSimultaneousBulkBufferCheckouts,
            activeBulkBufferCheckouts
        )
        lock.unlock()
    }

    func checkInBulkBuffer() {
        lock.lock()
        activeBulkBufferCheckouts &-= 1
        lock.unlock()
    }

    public func snapshot() -> MacScannerAttributionSnapshot {
        lock.lock()
        let result = value
        lock.unlock()
        return result
    }
}

extension UnsafeMutablePointer<MacScannerAttributionSnapshot> {
    /// Runs `operation`, adding its duration to the sample's `keyPath`. The
    /// operation may count into the same sample.
    func measure<T>(
        _ keyPath: WritableKeyPath<MacScannerAttributionSnapshot, UInt64>,
        operation: () throws -> T
    ) rethrows -> T {
        let clock = ContinuousClock()
        pointee.clockReadCount &+= 2
        let start = clock.now
        defer {
            pointee[keyPath: keyPath] &+= Self.nanoseconds(start.duration(to: clock.now))
        }
        return try operation()
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds)
        let whole = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !whole.overflow else { return UInt64.max }
        let fractional = UInt64(max(0, components.attoseconds)) / 1_000_000_000
        let total = whole.partialValue.addingReportingOverflow(fractional)
        return total.overflow ? UInt64.max : total.partialValue
    }
}
