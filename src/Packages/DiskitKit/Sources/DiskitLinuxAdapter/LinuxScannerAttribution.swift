import Foundation
import DiskitScanner

public struct LinuxScannerAttributionSnapshot: Sendable {
    public var rootCount: UInt64 = 0
    public var directoryCount: UInt64 = 0
    public var processedEntryCount: UInt64 = 0
    public var constructedEntryCount: UInt64 = 0
    public var failedEntryCount: UInt64 = 0
    public var followedLinkAttemptCount: UInt64 = 0
    public var followedLinkSuccessCount: UInt64 = 0
    public var watchInstallCount: UInt64 = 0
    public var localSolidStateRootCount: UInt64 = 0
    public var localUnknownRootCount: UInt64 = 0
    public var nonLocalRootCount: UInt64 = 0
    public var readdirCallCount: UInt64 = 0
    public var readdirRecordCount: UInt64 = 0
    public var rawNameByteCount: UInt64 = 0

    public var initialMetadataCallCount: UInt64 = 0
    public var initialMetadataSuccessCount: UInt64 = 0
    public var initialMetadataFailureCount: UInt64 = 0
    public var finalMetadataCallCount: UInt64 = 0
    public var finalMetadataSuccessCount: UInt64 = 0
    public var finalMetadataFailureCount: UInt64 = 0
    public var statxSuccessCount: UInt64 = 0
    public var fallbackMetadataSuccessCount: UInt64 = 0
    public var childDirectoryOpenAttemptCount: UInt64 = 0
    public var childDirectoryOpenSuccessCount: UInt64 = 0
    public var childDirectoryOpenFailureCount: UInt64 = 0

    public var clockReadCount: UInt64 = 0
    public var directoryReopenAndValidationNanoseconds: UInt64 = 0
    public var readableDirectoryOpenNanoseconds: UInt64 = 0
    public var readdirNanoseconds: UInt64 = 0
    public var rawNameCopyNanoseconds: UInt64 = 0
    public var initialMetadataNanoseconds: UInt64 = 0
    public var childDirectoryOpenNanoseconds: UInt64 = 0
    public var finalMetadataNanoseconds: UInt64 = 0
    public var followedLinkNanoseconds: UInt64 = 0
    public var watchInstallNanoseconds: UInt64 = 0
    public var entryConstructionNanoseconds: UInt64 = 0

    mutating func add(_ other: Self) {
        rootCount &+= other.rootCount
        directoryCount &+= other.directoryCount
        processedEntryCount &+= other.processedEntryCount
        constructedEntryCount &+= other.constructedEntryCount
        failedEntryCount &+= other.failedEntryCount
        followedLinkAttemptCount &+= other.followedLinkAttemptCount
        followedLinkSuccessCount &+= other.followedLinkSuccessCount
        watchInstallCount &+= other.watchInstallCount
        localSolidStateRootCount &+= other.localSolidStateRootCount
        localUnknownRootCount &+= other.localUnknownRootCount
        nonLocalRootCount &+= other.nonLocalRootCount
        readdirCallCount &+= other.readdirCallCount
        readdirRecordCount &+= other.readdirRecordCount
        rawNameByteCount &+= other.rawNameByteCount
        initialMetadataCallCount &+= other.initialMetadataCallCount
        initialMetadataSuccessCount &+= other.initialMetadataSuccessCount
        initialMetadataFailureCount &+= other.initialMetadataFailureCount
        finalMetadataCallCount &+= other.finalMetadataCallCount
        finalMetadataSuccessCount &+= other.finalMetadataSuccessCount
        finalMetadataFailureCount &+= other.finalMetadataFailureCount
        statxSuccessCount &+= other.statxSuccessCount
        fallbackMetadataSuccessCount &+= other.fallbackMetadataSuccessCount
        childDirectoryOpenAttemptCount &+= other.childDirectoryOpenAttemptCount
        childDirectoryOpenSuccessCount &+= other.childDirectoryOpenSuccessCount
        childDirectoryOpenFailureCount &+= other.childDirectoryOpenFailureCount
        clockReadCount &+= other.clockReadCount
        directoryReopenAndValidationNanoseconds &+=
            other.directoryReopenAndValidationNanoseconds
        readableDirectoryOpenNanoseconds &+= other.readableDirectoryOpenNanoseconds
        readdirNanoseconds &+= other.readdirNanoseconds
        rawNameCopyNanoseconds &+= other.rawNameCopyNanoseconds
        initialMetadataNanoseconds &+= other.initialMetadataNanoseconds
        childDirectoryOpenNanoseconds &+= other.childDirectoryOpenNanoseconds
        finalMetadataNanoseconds &+= other.finalMetadataNanoseconds
        followedLinkNanoseconds &+= other.followedLinkNanoseconds
        watchInstallNanoseconds &+= other.watchInstallNanoseconds
        entryConstructionNanoseconds &+= other.entryConstructionNanoseconds
    }

    static func nanoseconds(_ duration: Duration) -> UInt64 {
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

public final class LinuxScannerAttribution: @unchecked Sendable {
    private let lock = NSLock()
    private var value = LinuxScannerAttributionSnapshot()

    public init() {}

    func record(_ sample: LinuxScannerAttributionSnapshot) {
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
        _ body: (UnsafeMutablePointer<LinuxScannerAttributionSnapshot>) throws -> T
    ) rethrows -> T {
        var sample = LinuxScannerAttributionSnapshot()
        defer { record(sample) }
        return try withUnsafeMutablePointer(to: &sample, body)
    }

    func record(mediaClass: ScanMediaClass) {
        lock.lock()
        switch mediaClass {
        case .localSolidState:
            value.localSolidStateRootCount &+= 1
        case .localUnknown:
            value.localUnknownRootCount &+= 1
        case .nonLocal:
            value.nonLocalRootCount &+= 1
        }
        lock.unlock()
    }

    public func snapshot() -> LinuxScannerAttributionSnapshot {
        lock.lock()
        let result = value
        lock.unlock()
        return result
    }
}
