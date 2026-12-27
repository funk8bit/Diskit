import DiskitScanner

/// Volume accounting presentation, independent of toolkit and chart geometry.
/// A folder's total must never be reconciled against its containing disk.
public struct CapacityPresentation: Codable, Hashable, Sendable {
    public let capacityBytes: UInt64
    public let usedBytes: UInt64
    public let accountedBytes: UInt64
    public let unfinishedBytes: UInt64
    public let unaccountedBytes: UInt64
    public let freeBytes: UInt64
    public let isFinal: Bool
    public let stale: Bool
    public let allocationExceedsUsed: Bool

    public static func make(initial: VolumeStatistics?, reconciliation: UnaccountedSpaceRecord?,
                            discoveredBytes: UInt64, state: CoreScanState,
                            metric: ScanMetric, wholeVolumeFocus: Bool,
                            rootComplete: Bool) -> Self? {
        guard wholeVolumeFocus, metric == .allocatedBytes, let initial else { return nil }
        let terminal: Bool
        let stale: Bool
        switch state {
        case .completed: terminal = true; stale = false
        case .stale: terminal = true; stale = true
        default: terminal = false; stale = false
        }
        let finalRecord = terminal && rootComplete ? reconciliation : nil
        let capacity = finalRecord?.volumeCapacityBytes ?? initial.capacityBytes
        let used = min(finalRecord?.volumeUsedBytes ?? initial.usedBytes, capacity)
        let final = terminal && rootComplete && (finalRecord != nil || discoveredBytes >= used)
        let unaccounted = final ? min(finalRecord?.bytes ?? 0, used) : 0
        let accounted = final ? used - unaccounted : min(discoveredBytes, used)
        return Self(capacityBytes: capacity, usedBytes: used, accountedBytes: accounted,
                    unfinishedBytes: final ? 0 : used - accounted,
                    unaccountedBytes: unaccounted, freeBytes: capacity - used,
                    isFinal: final, stale: stale, allocationExceedsUsed: discoveredBytes > used)
    }
}
