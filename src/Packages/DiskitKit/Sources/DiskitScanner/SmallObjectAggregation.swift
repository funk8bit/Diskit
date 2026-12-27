public struct SmallObjectAggregationNode: Hashable, Sendable {
    public let id: NodeID
    public let parent: NodeID?
    public let bytes: UInt64

    public init(id: NodeID, parent: NodeID?, bytes: UInt64) {
        self.id = id
        self.parent = parent
        self.bytes = bytes
    }
}

public struct SmallObjectAggregationGroup: Hashable, Sendable {
    public let id: NodeID
    public let parent: NodeID
    public let memberIDs: [NodeID]
    public let bytes: UInt64

    public init(id: NodeID, parent: NodeID, memberIDs: [NodeID], bytes: UInt64) {
        self.id = id
        self.parent = parent
        self.memberIDs = memberIDs
        self.bytes = bytes
    }
}

/// The production parent-local consolidation policy used by the native renderer.
public enum SmallObjectAggregator {
    public static let defaultFractionThreshold = 0.003

    /// Groups siblings whose individual size is strictly below a fraction of the
    /// focused root. The caller retains the complete node collection; groups are
    /// a render projection and never replace scanner-owned nodes.
    public static func make(
        nodes: [SmallObjectAggregationNode],
        rootBytes: UInt64,
        fractionThreshold: Double = defaultFractionThreshold
    ) -> [SmallObjectAggregationGroup] {
        guard rootBytes > 0, fractionThreshold > 0, fractionThreshold.isFinite else {
            return []
        }
        let candidates = Dictionary(grouping: nodes, by: \.parent)
        return candidates.compactMap { parent, children in
            guard let parent else { return nil }
            let memberNodes = children.filter {
                Double($0.bytes) / Double(rootBytes) < fractionThreshold
            }.sorted {
                if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
                return $0.id < $1.id
            }
            guard memberNodes.count >= 2, let first = memberNodes.first else { return nil }
            let total = memberNodes.reduce(UInt64(0)) { partial, member in
                let result = partial.addingReportingOverflow(member.bytes)
                return result.overflow ? UInt64.max : result.partialValue
            }
            return SmallObjectAggregationGroup(
                id: first.id,
                parent: parent,
                memberIDs: memberNodes.map(\.id),
                bytes: total
            )
        }.sorted {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            if $0.parent != $1.parent { return $0.parent < $1.parent }
            return $0.id < $1.id
        }
    }
}
