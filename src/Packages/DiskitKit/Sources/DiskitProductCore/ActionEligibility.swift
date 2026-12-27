import DiskitScanner

/// Semantic availability only. Hosts must still resolve retained targets and
/// revalidate identity at the native operation boundary.
public struct ItemActionEligibility: Sendable, Equatable {
    public let inspect: Bool
    public let gather: Bool
    public let directlyGathered: Bool
    public let included: Bool

    /// Additive bridge bits: inspect, gather, directly gathered, included by an ancestor.
    public var flags: UInt32 {
        (inspect ? 1 : 0) | (gather ? 2 : 0) | (directlyGathered ? 4 : 0) | (included ? 8 : 0)
    }

    public init(node: NodeID, kind: NodeKind?, synthetic: Bool, gathering: Bool,
                directlyGathered: Bool = false, covered: Bool = false) {
        self.directlyGathered = directlyGathered
        included = covered && !directlyGathered
        inspect = !synthetic && kind != nil
        gather = inspect && node.rawValue != 0 && !gathering
            && !included
            && (kind == .regularFile || kind == .directory || kind == .packageDirectory)
    }
}

/// Retained metadata supplies actions even when a node has no chart/list region.
/// This is presentation eligibility, never authorization for a filesystem operation.
public struct TreeItemActions: Sendable, Equatable {
    public let actions: ItemActionEligibility
    public let openView: Bool

    public init?(path: TreeAncestorPath, context: TreeWorkspaceContext,
                 collection: GatheredCollection, gathering: Bool) {
        guard path.scan == context.scan, path.revision == context.revision,
              path.root == NodeID(rawValue: 0),
              let record = path.items.last?.record, record.id == path.node else { return nil }
        let ancestry = path.items.map { $0.record.id }
        guard ancestry.contains(context.root) else { return nil }
        actions = ItemActionEligibility(node: record.id, kind: record.kind, synthetic: false,
            gathering: gathering, directlyGathered: collection.contains(record.id),
            covered: collection.covers(record.id, ancestry: ancestry))
        openView = NavigationState.canOpenView(node: record.id, parent: record.parent,
            kind: record.kind, focus: context.root, synthetic: false)
    }
}

public enum ProductScanPhase: Sendable {
    case idle, scanning, cancelling, completed, stale, cancelled, failed
}

public struct ScanActionEligibility: Sendable, Equatable {
    public let cancel: Bool
    public let rescan: Bool

    public init(phase: ProductScanPhase, hasRoot: Bool, gathering: Bool = false) {
        cancel = phase == .scanning
        rescan = hasRoot && !gathering && phase != .scanning && phase != .cancelling
    }

    public static func gatheredRun(state: CoreScanState?) -> Bool {
        state == .completed || state == .stale
    }
}
