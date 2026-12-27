/// Monotonic scan timing. Terminal results retain their duration through navigation,
/// stale-state changes and repeated publications; a new scan resets it.
public struct ScanElapsedTime: Equatable, Sendable {
    private var started: UInt64?
    private var ended: UInt64?
    public init() {}
    public mutating func start(at nanoseconds: UInt64) {
        started = nanoseconds
        ended = nil
    }
    public mutating func finish(at nanoseconds: UInt64) {
        guard started != nil, ended == nil else { return }
        ended = nanoseconds
    }
    public func milliseconds(at nanoseconds: UInt64) -> UInt64 {
        guard let started else { return 0 }
        let end = ended ?? nanoseconds
        return end >= started ? (end - started) / 1_000_000 : 0
    }
}
