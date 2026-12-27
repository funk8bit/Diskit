/// The typed scanner value represented by a geometry-neutral visualization
/// item. Synthetic small-object aggregates remain distinct from filesystem
/// records so callers cannot accidentally treat their stable render identity as
/// an inspectable node.
public enum VisualizationProjectionSource: Sendable {
    case node(HierarchyItem)
    case smallObjectAggregate(SmallObjectAggregateItem)
}

/// One hierarchy item prepared for use by any visualization renderer.
/// `ancestry` starts at the focused node and includes this item. `branchIndex`
/// is stable within one hierarchy revision; the focused root uses `-1`, and
/// every descendant inherits the index of its top-level branch.
public struct VisualizationProjectionItem: Sendable {
    public let source: VisualizationProjectionSource
    public let id: NodeID
    public let parent: NodeID?
    public let depth: Int
    public let branchIndex: Int
    public let ancestry: [NodeID]
    public let weight: UInt64
    public let hasHiddenDescendants: Bool
    public let hiddenDescendantDepth: Int

    public var record: NodeRecord? {
        guard case let .node(item) = source else { return nil }
        return item.record
    }

    public var displayName: String? {
        guard case let .node(item) = source else { return nil }
        return item.displayName
    }

    public var flags: NodeFlags {
        record?.flags ?? []
    }

    public var aggregateMemberCount: Int {
        guard case let .smallObjectAggregate(item) = source else { return 0 }
        return item.memberCount
    }

    public var isIncomplete: Bool {
        switch source {
        case let .node(item):
            if item.record.lifecycle != .complete { return true }
            if case .incomplete = item.record.completeness { return true }
            return false
        case let .smallObjectAggregate(item):
            return item.incomplete || item.arithmeticOverflow
        }
    }

    public var hasArithmeticOverflow: Bool {
        switch source {
        case let .node(item):
            return item.record.flags.contains(.arithmeticOverflow)
        case let .smallObjectAggregate(item):
            return item.arithmeticOverflow
        }
    }
}

/// One revision-coherent, toolkit-neutral visualization projection.
public struct VisualizationProjectionPage: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let focusedNode: NodeID
    public let breadcrumbs: [HierarchyItem]
    public let items: [VisualizationProjectionItem]
    public let unaccountedSpace: UnaccountedSpaceRecord?
}

public enum VisualizationProjector {
    /// Projects the hierarchy as supplied, ordering each parent's children largest
    /// first. In particular, this does not infer small-object membership or
    /// aggregate a second frontend-owned tree.
    public static func make(from page: HierarchyPage) -> VisualizationProjectionPage {
        let nodeSources = page.items.map(VisualizationProjectionSource.node)
        let aggregateSources = page.smallObjectAggregates.map {
            VisualizationProjectionSource.smallObjectAggregate($0)
        }
        let sources = nodeSources + aggregateSources

        func id(of source: VisualizationProjectionSource) -> NodeID {
            switch source {
            case let .node(item): item.record.id
            case let .smallObjectAggregate(item): item.id
            }
        }

        func parent(of source: VisualizationProjectionSource) -> NodeID? {
            switch source {
            case let .node(item): item.record.parent
            case let .smallObjectAggregate(item): item.parent
            }
        }

        func makeItem(
            source: VisualizationProjectionSource,
            branchIndex: Int,
            ancestry: [NodeID]
        ) -> VisualizationProjectionItem {
            switch source {
            case let .node(item):
                return VisualizationProjectionItem(
                    source: source,
                    id: item.record.id,
                    parent: item.record.parent,
                    depth: item.depth,
                    branchIndex: branchIndex,
                    ancestry: ancestry,
                    weight: item.record.aggregateBytes,
                    hasHiddenDescendants: item.hasHiddenDescendants,
                    hiddenDescendantDepth: item.hiddenDescendantDepth
                )
            case let .smallObjectAggregate(item):
                return VisualizationProjectionItem(
                    source: source,
                    id: item.id,
                    parent: item.parent,
                    depth: item.depth,
                    branchIndex: branchIndex,
                    ancestry: ancestry,
                    weight: item.bytes,
                    hasHiddenDescendants: false,
                    hiddenDescendantDepth: 0
                )
            }
        }

        guard let root = sources.first(where: { id(of: $0) == page.focusedNode }) else {
            return VisualizationProjectionPage(
                scan: page.scan,
                revision: page.revision,
                focusedNode: page.focusedNode,
                breadcrumbs: page.breadcrumbs,
                items: [],
                unaccountedSpace: page.unaccountedSpace
            )
        }

        var childrenByParent: [NodeID: [VisualizationProjectionSource]] = [:]
        for source in sources where id(of: source) != page.focusedNode {
            guard let parent = parent(of: source) else { continue }
            childrenByParent[parent, default: []].append(source)
        }
        // Siblings run largest first, ties by node ID, as in the Treemap and Ranked
        // list; a parent's small-object aggregate stays last. Chart order, branch
        // colors and chart keyboard order all follow this order.
        func precedes(_ lhs: VisualizationProjectionSource, _ rhs: VisualizationProjectionSource) -> Bool {
            switch (lhs, rhs) {
            case let (.node(left), .node(right)):
                if left.record.aggregateBytes != right.record.aggregateBytes {
                    return left.record.aggregateBytes > right.record.aggregateBytes
                }
                return left.record.id < right.record.id
            case (.node, .smallObjectAggregate): return true
            case (.smallObjectAggregate, .node): return false
            case let (.smallObjectAggregate(left), .smallObjectAggregate(right)): return left.id < right.id
            }
        }
        for parent in childrenByParent.keys { childrenByParent[parent]?.sort(by: precedes) }

        var output = [makeItem(
            source: root,
            branchIndex: -1,
            ancestry: [page.focusedNode]
        )]
        var emitted = Set([page.focusedNode])

        func append(
            _ source: VisualizationProjectionSource,
            branchIndex: Int,
            parentAncestry: [NodeID]
        ) {
            let sourceID = id(of: source)
            guard emitted.insert(sourceID).inserted else { return }
            let ancestry = parentAncestry + [sourceID]
            output.append(makeItem(
                source: source,
                branchIndex: branchIndex,
                ancestry: ancestry
            ))
            for child in childrenByParent[sourceID] ?? [] {
                append(child, branchIndex: branchIndex, parentAncestry: ancestry)
            }
        }

        for (branchIndex, child) in (childrenByParent[page.focusedNode] ?? []).enumerated() {
            append(child, branchIndex: branchIndex, parentAncestry: [page.focusedNode])
        }

        return VisualizationProjectionPage(
            scan: page.scan,
            revision: page.revision,
            focusedNode: page.focusedNode,
            breadcrumbs: page.breadcrumbs,
            items: output,
            unaccountedSpace: page.unaccountedSpace
        )
    }
}
