import DiskitLocalization
import Foundation
import DiskitScanner

/// Scan-local operation units. An ancestor directory owns its descendants;
/// display aggregation never changes the path units on which actions operate.
public struct GatheredItem: Sendable {
    public let id: NodeID
    public let name: String
    public let relativeParentPath: String
    public let bytes: UInt64
    public let kind: NodeKind
    public let ancestry: [NodeID]

    public init(id: NodeID, name: String, relativeParentPath: String,
                bytes: UInt64, kind: NodeKind, ancestry: [NodeID]) {
        self.id = id; self.name = name; self.relativeParentPath = relativeParentPath
        self.bytes = bytes; self.kind = kind; self.ancestry = ancestry
    }
    public var isDirectory: Bool { kind == .directory || kind == .packageDirectory }
    public var eligible: Bool {
        ItemActionEligibility(node: id, kind: kind, synthetic: false, gathering: false).gather
    }
}

public struct GatheredCollection: Sendable {
    public private(set) var items: [GatheredItem] = []
    /// The items' IDs, and those of the folders among them, kept in step with
    /// `items` by every mutating path, so membership and coverage are lookups.
    fileprivate var ids: Set<NodeID> = []
    fileprivate var directories: Set<NodeID> = []
    public init() {}
    public func contains(_ id: NodeID) -> Bool { ids.contains(id) }
    public func covers(_ id: NodeID, ancestry: [NodeID]) -> Bool {
        ids.contains(id) || (!directories.isEmpty && ancestry.contains { directories.contains($0) })
    }
    @discardableResult public mutating func toggle(_ item: GatheredItem) -> Bool { toggle(item) { _ in } }
    /// `toggle`, calling `dropped` with each ID it takes out of the collection.
    mutating func toggle(_ item: GatheredItem, dropped: (NodeID) -> Void) -> Bool {
        guard item.eligible else { return false }
        if contains(item.id) { remove(item.id); dropped(item.id); return true }
        guard !covers(item.id, ancestry: item.ancestry) else { return false }
        if item.isDirectory {
            // The folder replaces its gathered descendants.
            items.removeAll { old in
                guard old.ancestry.contains(item.id) else { return false }
                ids.remove(old.id)
                if old.isDirectory { directories.remove(old.id) }
                dropped(old.id)
                return true
            }
            directories.insert(item.id)
        }
        items.append(item); ids.insert(item.id)
        return true
    }
    public mutating func remove(_ id: NodeID) {
        // IDs are unique, so the search stops at the one item.
        guard ids.remove(id) != nil, let index = items.firstIndex(where: { $0.id == id }) else { return }
        if items.remove(at: index).isDirectory { directories.remove(id) }
    }
    /// After `folder` was read again: drops the items inside it, and gives the
    /// others the sizes in `bytes`.
    mutating func leave(folder: NodeID, bytes: [NodeID: UInt64], dropped: (NodeID) -> Void) {
        for item in items where item.id != folder && item.ancestry.contains(folder) { remove(item.id); dropped(item.id) }
        items = items.map { item in
            GatheredItem(id: item.id, name: item.name, relativeParentPath: item.relativeParentPath,
                         bytes: bytes[item.id] ?? item.bytes, kind: item.kind, ancestry: item.ancestry)
        }
    }
    public mutating func clear() { items.removeAll(); ids.removeAll(); directories.removeAll() }
}

public enum GatheredAction: String, Sendable { case move, trash, delete }
public enum GatheredDecision: String, Sendable { case replace, skip, keepBoth, delete, cancel }
public struct GatheredActionError: Error, Sendable, CustomStringConvertible {
    public let description: String
    public let localizedMessage: ProductMessage?
    public let partial: Bool
    public let skipped: Bool
    public init(_ description: String, partial: Bool = false, skipped: Bool = false) {
        self.description = description; self.partial = partial; self.skipped = skipped
        self.localizedMessage = nil
    }
    public init(_ message: ProductMessage, partial: Bool = false, skipped: Bool = false) {
        self.description = message.english; self.partial = partial; self.skipped = skipped
        self.localizedMessage = message
    }
}

public enum GatheredOutcomeStatus: String, Codable, Sendable {
    case succeeded, partial, skipped, failed, cancelled
}

public struct GatheredOutcome: Sendable {
    public let id: NodeID
    public let result: GatheredOutcomeStatus
    public var status: String { result.rawValue }
    public let message: String
    public var localizedMessage: ProductMessage? = nil
    public init(id: NodeID, result: GatheredOutcomeStatus, message: String,
                localizedMessage: ProductMessage? = nil) {
        self.id = id; self.result = result; self.message = message
        self.localizedMessage = localizedMessage
    }
    public var mutated: Bool { result == .succeeded || result == .partial }
}

public struct GatheredOperationInput: Sendable {
    public let id: NodeID
    public let prepare: @Sendable () async throws -> Void
    public let revalidate: @Sendable () async throws -> Void
    public let perform: @Sendable () async throws -> Void
    public init(id: NodeID,
                prepare: @escaping @Sendable () async throws -> Void = {},
                revalidate: @escaping @Sendable () async throws -> Void = {},
                perform: @escaping @Sendable () async throws -> Void) {
        self.id = id; self.prepare = prepare; self.revalidate = revalidate; self.perform = perform
    }
}

/// Ordered, failure-isolating product coordinator. Native inputs inject each
/// stage and retain any additional validation immediately at mutation boundaries.
/// Every input, including the cancelled tail, produces exactly one callback.
public enum GatheredOperationCoordinator {
    public static func run(_ inputs: [GatheredOperationInput],
        didFinish: @Sendable (GatheredOutcome) async -> Void
    ) async -> [GatheredOutcome] {
        var outcomes: [GatheredOutcome] = []
        outcomes.reserveCapacity(inputs.count)
        // Every success, and every cancellation, carries the same message:
        // each is built once per run, on its first use.
        lazy var completedMessage = ProductMessage(.operation_completed)
        lazy var completedText = completedMessage.english
        lazy var cancelledMessage = ProductMessage(.operation_cancelled)
        lazy var cancelledText = cancelledMessage.english
        var cancelled = false
        for input in inputs {
            let outcome: GatheredOutcome
            do {
                if cancelled { throw CancellationError() }
                try Task.checkCancellation()
                try await input.prepare()
                try Task.checkCancellation()
                try await input.revalidate()
                try Task.checkCancellation()
                try await input.perform()
                outcome = GatheredOutcome(id: input.id, result: .succeeded, message: completedText,
                    localizedMessage: completedMessage)
            } catch is CancellationError {
                cancelled = true
                outcome = GatheredOutcome(id: input.id, result: .cancelled, message: cancelledText,
                    localizedMessage: cancelledMessage)
            } catch let error as GatheredActionError {
                outcome = GatheredOutcome(id: input.id,
                    result: error.partial ? .partial : (error.skipped ? .skipped : .failed),
                    message: error.description, localizedMessage: error.localizedMessage)
            } catch {
                let message = ProductMessage(.operation_failed, messages: ["detail": ProductMessage(error: error)])
                outcome = GatheredOutcome(id: input.id, result: .failed, message: message.english,
                    localizedMessage: message)
            }
            outcomes.append(outcome)
            await didFinish(outcome)
        }
        return outcomes
    }
}

extension ScanService {
    public func gatheredCoverage(scan: ScanID, nodes: Set<NodeID>, gathered: GatheredCollection,
                                 operated: GatheredCollection) async throws -> (gathered: [NodeID], operated: [NodeID]) {
        // The collections' own sets, kept with their items; nothing is rebuilt per call.
        try await gatheredCoverage(scan: scan, nodes: nodes, gathered: (gathered.ids, gathered.directories),
                                   operated: (operated.ids, operated.directories))
    }
}
