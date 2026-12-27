/// Pre-scan filesystem capacity, independent of scan reconciliation and toolkit.
/// Filesystem free includes reserved blocks; available is the current user's limit.
public struct VolumeOverviewCapacity: Codable, Equatable, Sendable {
    public let capacityBytes: UInt64?
    public let freeBytes: UInt64?
    public let usedBytes: UInt64?
    public let availableBytes: UInt64?
    public var known: Bool { usedBytes != nil }

    public init(capacity: UInt64?, free: UInt64?, available: UInt64?) {
        if let capacity, let free, capacity > 0, free <= capacity {
            capacityBytes = capacity
            freeBytes = free
            usedBytes = capacity - free
            availableBytes = available.flatMap { $0 <= free ? $0 : nil }
        } else {
            capacityBytes = nil
            freeBytes = nil
            usedBytes = nil
            availableBytes = nil
        }
    }
}
