import DiskitScanner
import DiskitLocalization

/// Product-owned collection and run lifecycle. The host serializes access;
/// generation tokens reject results from superseded selections/runs.
public struct GatheredSessionState: Sendable {
    public private(set) var collection = GatheredCollection()
    public private(set) var mutated = GatheredCollection()
    public private(set) var outcomes: [NodeID: GatheredOutcome] = [:]
    public private(set) var epoch: UInt64 = 0
    public private(set) var running = false
    public private(set) var completed = 0
    public private(set) var total = 0
    public var mode = false
    public private(set) var errorMessage: ProductMessage?
    public init() {}

    /// Invalidate all retained input and run deliveries when replacing the scan.
    public mutating func reset() {
        let nextEpoch = epoch &+ 1
        self = GatheredSessionState()
        epoch = nextEpoch
    }

    public static func retainedScanAllowsRun(_ state: CoreScanState?) -> Bool {
        ScanActionEligibility.gatheredRun(state: state)
    }
    public func canRun(scanState: CoreScanState?) -> Bool {
        !running && !collection.items.isEmpty && Self.retainedScanAllowsRun(scanState)
    }
    @discardableResult public mutating func clear(resetMode: Bool = false) -> Bool {
        guard !running else { return false }
        epoch &+= 1; collection.clear(); outcomes = [:]; completed = 0; total = 0
        errorMessage = nil
        if resetMode { mode = false; mutated.clear() }
        return true
    }
    @discardableResult public mutating func remove(_ id: NodeID) -> Bool {
        guard !running else { return false }
        epoch &+= 1; collection.remove(id); outcomes.removeValue(forKey: id)
        return true
    }
    /// After `folder` was read again: the items inside it leave, also those a
    /// run changed, whose entries are now read anew; the others stay, with
    /// their sizes from `bytes`. Preparations under way are turned away.
    public mutating func leave(folder: NodeID, bytes: [NodeID: UInt64], dropped: (NodeID) -> Void) {
        guard !running else { return }
        epoch &+= 1
        collection.leave(folder: folder, bytes: bytes) { outcomes[$0] = nil; dropped($0) }
        mutated.leave(folder: folder, bytes: bytes) { _ in }
    }
    /// `dropped` hears each ID the toggle takes out of the collection: the item
    /// itself, or a new folder's gathered descendants. Their outcomes go here,
    /// and a host drops what it keeps for them the same way, in place.
    @discardableResult public mutating func toggle(_ item: GatheredItem, epoch expected: UInt64,
                                                   dropped: (NodeID) -> Void = { _ in }) -> Bool {
        guard !running, epoch == expected, item.id.rawValue != 0 else { return false }
        guard collection.toggle(item, dropped: { outcomes[$0] = nil; dropped($0) }) else { return false }
        errorMessage = nil
        return true
    }
    public mutating func preparationFailed(_ message: ProductMessage, epoch expected: UInt64) {
        guard !running, epoch == expected else { return }
        errorMessage = message
    }
    public mutating func begin(scanState: CoreScanState?) -> UInt64? {
        guard canRun(scanState: scanState) else { return nil }
        epoch &+= 1; running = true; completed = 0; total = collection.items.count
        outcomes = [:]; errorMessage = nil
        return epoch
    }
    /// The collection holds still while running, so its items are the run's
    /// inputs in order, and its unique IDs let each be recorded only once.
    @discardableResult public mutating func record(_ outcome: GatheredOutcome, run: UInt64) -> Bool {
        guard running, epoch == run, completed < collection.items.count else { return false }
        let item = collection.items[completed]
        guard item.id == outcome.id else { return false }
        outcomes[outcome.id] = outcome; completed += 1
        if outcome.mutated, !mutated.contains(item.id) { mutated.toggle(item) }
        return true
    }
    public mutating func finish(run: UInt64, error: ProductMessage? = nil) {
        guard running, epoch == run, error != nil || completed == total else { return }
        running = false; errorMessage = error
    }
}
