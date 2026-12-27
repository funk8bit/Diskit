import DiskitLocalization

public enum QueryError: Error, Equatable, Sendable {
    case unknownScan
    case unknownNode
    case unavailableRevision
    case querySnapshotExpired
    case invalidQuery
    case inspectionTargetUnavailable
    case arithmeticOverflow
}

extension QueryError: ProductMessageError {
    public var productMessage: ProductMessage {
        switch self {
        case .unknownScan: ProductMessage(.query_error_scan_unavailable)
        case .unknownNode, .inspectionTargetUnavailable: ProductMessage(.query_error_item_unavailable)
        case .unavailableRevision, .querySnapshotExpired: ProductMessage(.query_error_result_changed)
        case .arithmeticOverflow: ProductMessage(.query_error_size_overflow)
        case .invalidQuery: ProductMessage(.error_internal, arguments: ["code": String(describing: self)])
        }
    }
}

/// Memory-pressure severity forwarded by a platform frontend.
public enum MemoryPressureLevel: Sendable {
    case warning
    case critical
}

/// Reproducible query state discarded in response to memory pressure.
public struct CacheEvictionResult: Equatable, Sendable {
    public let listSnapshots: Int
    public let fileTypeHistograms: Int
    public let treeSnapshot: Bool

    init(listSnapshots: Int, fileTypeHistograms: Int, treeSnapshot: Bool) {
        self.listSnapshots = listSnapshots
        self.fileTypeHistograms = fileTypeHistograms
        self.treeSnapshot = treeSnapshot
    }
}

public struct QuerySnapshotID: RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }
}

public struct ScanSummary: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let state: CoreScanState
    public let root: NodeRecord
    /// The entries in the result; after a folder rescan, without those it removed.
    public let nodeCount: Int
    /// Above every node ID the result has given out, so display IDs may start here.
    package let nodeIDLimit: Int
    public let unaccountedSpace: UnaccountedSpaceRecord?
}

/// A retained result as a whole, for a client that shows it again after a
/// folder rescan, whose own events describe only the folder.
public struct ScanOverview: Sendable {
    public let summary: ScanSummary
    /// Why the result is stale; nil unless `summary.state` is `.stale`.
    public let staleCause: SnapshotStaleCause?
    /// The whole result's counts, its known bytes and its issues.
    public let progress: ScanProgress
    public let warnings: [EntryIssue]
}

public struct HierarchyQuery: Sendable {
    public let scan: ScanID
    public let focusedNode: NodeID
    public let visibleDepth: Int
    public let minimumBytes: UInt64
    public let includeReferences: Bool

    public init(
        scan: ScanID,
        focusedNode: NodeID,
        visibleDepth: Int,
        minimumBytes: UInt64 = 0,
        includeReferences: Bool = true
    ) {
        self.scan = scan
        self.focusedNode = focusedNode
        self.visibleDepth = visibleDepth
        self.minimumBytes = minimumBytes
        self.includeReferences = includeReferences
    }
}

public struct HierarchyItem: Sendable {
    public let record: NodeRecord
    public let displayName: String
    /// The name's raw bytes as the adapter delivered them
    /// (`DiscoveredEntry.comparisonName`), never repaired for display.
    public let comparisonName: [UInt8]
    public let depth: Int
    public let hasHiddenDescendants: Bool
    public let hiddenDescendantDepth: Int
}

/// A parent-local render item that replaces small real siblings in a bounded
/// hierarchy projection. `id` is only the stable key for the synthetic item;
/// callers must use `smallObjectMembers` to obtain real nodes for inspection.
public struct SmallObjectAggregateItem: Sendable {
    public let id: NodeID
    public let parent: NodeID
    public let depth: Int
    public let memberCount: Int
    public let bytes: UInt64
    public let incomplete: Bool
    public let arithmeticOverflow: Bool
}

public struct HierarchyPage: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let focusedNode: NodeID
    public let breadcrumbs: [HierarchyItem]
    public let items: [HierarchyItem]
    public let smallObjectAggregates: [SmallObjectAggregateItem]
    public let unaccountedSpace: UnaccountedSpaceRecord?
}

public struct SmallObjectMemberPage: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let aggregateID: NodeID
    public let parent: NodeID
    public let pageIndex: Int
    public let totalCount: Int
    public let items: [ListItem]
}

public enum ListSortField: Hashable, Sendable {
    case aggregateBytes
    case contributedBytes
    case reportedBytes
    case name
    case kind
}

public struct ListSortDescriptor: Hashable, Sendable {
    public let field: ListSortField
    public let ascending: Bool

    public init(_ field: ListSortField, ascending: Bool = false) {
        self.field = field
        self.ascending = ascending
    }
}

public struct ListQuery: Sendable {
    public let scan: ScanID
    public let representedNodes: [NodeID]
    public let sort: [ListSortDescriptor]
    public let nameContains: String?
    public let pageSize: Int
    public let pageIndex: Int
    public let snapshot: QuerySnapshotID?

    public init(
        scan: ScanID,
        representedNodes: [NodeID],
        sort: [ListSortDescriptor] = [ListSortDescriptor(.contributedBytes)],
        nameContains: String? = nil,
        pageSize: Int = 200,
        pageIndex: Int = 0,
        snapshot: QuerySnapshotID? = nil
    ) {
        self.scan = scan
        self.representedNodes = representedNodes
        self.sort = sort
        self.nameContains = nameContains
        self.pageSize = pageSize
        self.pageIndex = pageIndex
        self.snapshot = snapshot
    }
}

public struct ListItem: Sendable {
    public let record: NodeRecord
    public let displayName: String
    public let presentationDepth: Int
    public let relativeParentPath: String

    public init(
        record: NodeRecord,
        displayName: String,
        presentationDepth: Int = 0,
        relativeParentPath: String = ""
    ) {
        self.record = record
        self.displayName = displayName
        self.presentationDepth = presentationDepth
        self.relativeParentPath = relativeParentPath
    }
}

/// A bounded ranked-list entry produced alongside the hierarchy projection.
/// Synthetic aggregates participate in the same global ordering as real nodes
/// so frontends never need to prepend them or sort an incomplete page locally.
public enum PresentationListEntry: Sendable {
    case item(ListItem)
    case smallObjectAggregate(SmallObjectAggregateItem)
}

public struct ListPage: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let snapshot: QuerySnapshotID
    public let pageIndex: Int
    public let totalCount: Int
    public let items: [ListItem]
}

/// One revision-coherent presentation result for frontends that display a
/// summary, hierarchy, and ranked list together.
public struct ScanPresentationPage: Sendable {
    public let summary: ScanSummary
    public let hierarchy: HierarchyPage
    public let totalListCount: Int
    public let listEntries: [PresentationListEntry]
    public let listItems: [ListItem]
    public let projectionDuration: Duration
    /// What the page was projected with, for its reuse.
    let arguments: PresentationArguments

    /// Whether `other` is this page: projected by the same scan's store at
    /// the same revision with the same arguments, so whatever is made from
    /// one holds for the other.
    public func isSame(as other: ScanPresentationPage) -> Bool {
        summary.scan == other.summary.scan && summary.revision == other.summary.revision
            && arguments == other.arguments
    }
}

/// The arguments of `TreeStore.presentationPage`, past the store itself.
struct PresentationArguments: Equatable, Sendable {
    let focusedNode: NodeID
    let visibleDepth: Int
    let listVisibleDepth: Int
    let hierarchySmallObjectFractionThreshold: Double
    let listPageSize: Int
    let listAscending: Bool
}

public struct NodeDetails: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let record: NodeRecord
    public let displayName: String
    public let ancestry: [NodeID]
}

public struct InspectionTarget: Sendable {
    public let scan: ScanID
    public let node: NodeID
    public let relativePathComponents: [[UInt8]]
    /// The scanned record's identity, for adapters that bind a path they
    /// resolve themselves back to this exact object.
    package let inspectionIdentity: AdapterInspectionIdentity
    private let adapterTarget: AdapterInspectionTarget

    init(
        scan: ScanID,
        node: NodeID,
        relativePathComponents: [[UInt8]],
        inspectionIdentity: AdapterInspectionIdentity,
        adapterTarget: AdapterInspectionTarget
    ) {
        self.scan = scan
        self.node = node
        self.relativePathComponents = relativePathComponents
        self.inspectionIdentity = inspectionIdentity
        self.adapterTarget = adapterTarget
    }

    public func revalidate() async throws { try await adapterTarget.validate() }
}

struct CachedListSnapshot: Sendable {
    let scan: ScanID
    let revision: Revision
    let items: [ListItem]
}

private enum ValueOrder {
    case ascending
    case same
    case descending
}

extension ScanService {
    /// Evicts only reproducible query state. The primary scan store and retained
    /// terminal result are never discarded by this operation.
    @discardableResult
    public func handleMemoryPressure(
        _ level: MemoryPressureLevel
    ) -> CacheEvictionResult {
        let listSnapshotCount = querySnapshots.count
        querySnapshots.removeAll(keepingCapacity: false)
        let fileTypeHistogramCount = fileTypeHistograms.count
        discardFileTypeQueries()

        let evictedTreeSnapshot: Bool
        switch level {
        case .warning:
            evictedTreeSnapshot = false
        case .critical:
            evictedTreeSnapshot = treeSnapshotCache != nil
            treeSnapshotCache = nil
        }
        return CacheEvictionResult(
            listSnapshots: listSnapshotCount,
            fileTypeHistograms: fileTypeHistogramCount,
            treeSnapshot: evictedTreeSnapshot
        )
    }

    /// Point queries read the store actor directly; copying the arena into a
    /// `TreeSnapshot` would cost memory proportional to the whole tree.
    public func summary(_ id: ScanID) async throws -> ScanSummary {
        try await store(for: id).summary()
    }

    /// `previous`, a page an earlier call returned, comes back unchanged when
    /// it was made with the same arguments and its scan has not changed since.
    public func presentation(
        scan id: ScanID,
        focusedNode: NodeID,
        visibleDepth: Int,
        listVisibleDepth: Int? = nil,
        hierarchySmallObjectFractionThreshold: Double = SmallObjectAggregator.defaultFractionThreshold,
        listPageSize: Int = 1_000,
        listAscending: Bool = false,
        reusing previous: ScanPresentationPage? = nil
    ) async throws -> ScanPresentationPage {
        let resolvedListDepth = listVisibleDepth ?? visibleDepth
        guard (0...64).contains(visibleDepth),
              (0...64).contains(resolvedListDepth),
              hierarchySmallObjectFractionThreshold.isFinite,
              (0...1).contains(hierarchySmallObjectFractionThreshold),
              listPageSize > 0 else {
            throw QueryError.invalidQuery
        }
        let store = try store(for: id)
        return try await store.presentationPage(
            focusedNode: focusedNode,
            visibleDepth: visibleDepth,
            listVisibleDepth: resolvedListDepth,
            hierarchySmallObjectFractionThreshold: hierarchySmallObjectFractionThreshold,
            listPageSize: min(listPageSize, 1_000),
            listAscending: listAscending,
            reusing: previous
        )
    }

    public func smallObjectMembers(
        scan id: ScanID,
        focusedNode: NodeID,
        parent: NodeID,
        aggregateID: NodeID,
        pageSize: Int = 200,
        pageIndex: Int = 0,
        fractionThreshold: Double = SmallObjectAggregator.defaultFractionThreshold,
        expectedRevision: Revision? = nil
    ) async throws -> SmallObjectMemberPage {
        guard pageSize > 0, pageIndex >= 0, fractionThreshold.isFinite,
              fractionThreshold > 0, fractionThreshold <= 1 else { throw QueryError.invalidQuery }
        return try await store(for: id).smallObjectMemberPage(
            focusedNode: focusedNode,
            parent: parent,
            aggregateID: aggregateID,
            pageSize: min(pageSize, 1_000),
            pageIndex: pageIndex,
            fractionThreshold: fractionThreshold,
            expectedRevision: expectedRevision
        )
    }

    public func projection(_ query: HierarchyQuery) async throws -> HierarchyPage {
        guard (0...64).contains(query.visibleDepth) else { throw QueryError.invalidQuery }
        let snapshot = try await queryTree(for: query.scan)
        return try await Task.detached {
            try QueryBuilder.projection(query, from: snapshot)
        }.value
    }

    public func listPage(_ query: ListQuery) async throws -> ListPage {
        guard query.pageIndex >= 0 else { throw QueryError.invalidQuery }
        let pageSize = max(1, min(query.pageSize, 1_000))
        let cached: CachedListSnapshot
        let snapshotID: QuerySnapshotID
        if let requested = query.snapshot {
            _ = try store(for: query.scan)
            guard let existing = querySnapshots[requested], existing.scan == query.scan else {
                throw QueryError.querySnapshotExpired
            }
            cached = existing
            snapshotID = requested
        } else {
            let source = try store(for: query.scan)
            let tree = try await queryTree(for: query.scan)
            let values = try await Task.detached {
                try QueryBuilder.listItems(query, from: tree)
            }.value
            await suspensionProbe?(.listPageBuilt)
            // The scan, or a folder in it, may have been replaced during the build.
            guard try store(for: query.scan) === source else { throw QueryError.querySnapshotExpired }
            snapshotID = QuerySnapshotID(rawValue: nextQuerySnapshotValue)
            nextQuerySnapshotValue &+= 1
            precondition(nextQuerySnapshotValue != 0, "query snapshot space exhausted")
            cached = CachedListSnapshot(scan: query.scan, revision: tree.revision, items: values)
            if querySnapshots.count >= 8, let oldest = querySnapshots.keys.min(by: {
                $0.rawValue < $1.rawValue
            }) {
                querySnapshots.removeValue(forKey: oldest)
            }
            querySnapshots[snapshotID] = cached
        }

        let start = query.pageIndex.multipliedReportingOverflow(by: pageSize)
        guard !start.overflow else { throw QueryError.invalidQuery }
        let lower = min(start.partialValue, cached.items.count)
        let upper = min(lower + pageSize, cached.items.count)
        return ListPage(
            scan: query.scan,
            revision: cached.revision,
            snapshot: snapshotID,
            pageIndex: query.pageIndex,
            totalCount: cached.items.count,
            items: Array(cached.items[lower..<upper])
        )
    }

    public func details(scan id: ScanID, node: NodeID) async throws -> NodeDetails {
        try await store(for: id).details(for: node)
    }

    /// Where `node` lies, without looking whether it is still there: for a
    /// folder rescan, whose own scan finds out.
    public func unverifiedTarget(scan id: ScanID, node: NodeID) async throws -> InspectionTarget {
        let slot = try capabilities(for: id)
        let descriptor = try await slot.store.inspectionDescriptor(for: node)
        return InspectionTarget(
            scan: id,
            node: node,
            relativePathComponents: descriptor.path,
            inspectionIdentity: descriptor.identity,
            adapterTarget: AdapterInspectionTarget {
                guard let resolver = slot.inspection else { throw QueryError.inspectionTargetUnavailable }
                try await resolver.resolve(path: descriptor.path, identity: descriptor.identity).validate()
            }
        )
    }

    public func inspectionTarget(scan id: ScanID, node: NodeID) async throws -> InspectionTarget {
        let slot = try capabilities(for: id)
        guard let resolver = slot.inspection else { throw QueryError.inspectionTargetUnavailable }
        let descriptor = try await slot.store.inspectionDescriptor(for: node)
        do {
            let target = try await resolver.resolve(
                path: descriptor.path,
                identity: descriptor.identity
            )
            try await target.validate()
            return InspectionTarget(
                scan: id,
                node: node,
                relativePathComponents: descriptor.path,
                inspectionIdentity: descriptor.identity,
                adapterTarget: target
            )
        } catch {
            throw QueryError.inspectionTargetUnavailable
        }
    }

}

private enum QueryBuilder {
    static func projection(
        _ query: HierarchyQuery,
        from snapshot: TreeSnapshot
    ) throws -> HierarchyPage {
        guard snapshot.contains(query.focusedNode) else { throw QueryError.unknownNode }
        var items: [HierarchyItem] = []
        var queue: [(NodeID, Int)] = [(query.focusedNode, 0)]
        var cursor = 0
        while cursor < queue.count {
            let (id, depth) = queue[cursor]
            cursor += 1
            let record = snapshot.records[Int(id.rawValue)]
            let visible = depth == 0
                || (record.aggregateBytes >= query.minimumBytes
                    && (query.includeReferences || !record.flags.contains(.storageReference)))
            if visible {
                items.append(makeHierarchyItem(
                    record: record,
                    depth: depth,
                    snapshot: snapshot,
                    maxDepth: query.visibleDepth
                ))
            }
            if depth < query.visibleDepth {
                snapshot.appendChildren(of: id, to: &queue) { ($0, depth + 1) }
            }
        }
        var breadcrumbRecords: [NodeRecord] = []
        var ancestor: NodeID? = query.focusedNode
        while let id = ancestor {
            let record = snapshot.records[Int(id.rawValue)]
            breadcrumbRecords.append(record)
            ancestor = record.parent
        }
        let breadcrumbs = breadcrumbRecords.reversed().enumerated().map { offset, record in
            makeHierarchyItem(
                record: record,
                depth: offset,
                snapshot: snapshot,
                maxDepth: Int.max
            )
        }
        return HierarchyPage(
            scan: query.scan,
            revision: snapshot.revision,
            focusedNode: query.focusedNode,
            breadcrumbs: breadcrumbs,
            items: items,
            smallObjectAggregates: [],
            unaccountedSpace: snapshot.unaccountedSpace
        )
    }

    static func listItems(_ query: ListQuery, from tree: TreeSnapshot) throws -> [ListItem] {
        var values: [ListItem] = []
        values.reserveCapacity(query.representedNodes.count)
        let needle = query.nameContains?.lowercased()
        for id in Set(query.representedNodes) {
            let index = Int(id.rawValue)
            guard tree.contains(id) else { throw QueryError.unknownNode }
            let record = tree.records[index]
            let name = tree.displayName(for: record.name) ?? ""
            if let needle, !name.lowercased().contains(needle) { continue }
            values.append(ListItem(record: record, displayName: name))
        }
        values.sort { compare($0, $1, descriptors: query.sort) }
        return values
    }

    private static func makeHierarchyItem(
        record: NodeRecord,
        depth: Int,
        snapshot: TreeSnapshot,
        maxDepth: Int
    ) -> HierarchyItem {
        HierarchyItem(
            record: record,
            displayName: snapshot.displayName(for: record.name) ?? "",
            comparisonName: Array(snapshot.nameArena.comparison(Int(record.name.rawValue))),
            depth: depth,
            hasHiddenDescendants: depth >= maxDepth && snapshot.firstChildren[Int(record.id.rawValue)] != nil,
            hiddenDescendantDepth: depth >= maxDepth
                ? maximumDepthBelow(record.id, snapshot: snapshot)
                : 0
        )
    }

    private static func maximumDepthBelow(
        _ node: NodeID,
        snapshot: TreeSnapshot
    ) -> Int {
        var maximum = 0
        var stack: [(NodeID, Int)] = []
        snapshot.appendChildren(of: node, to: &stack) { ($0, 1) }
        while let (current, depth) = stack.popLast() {
            maximum = max(maximum, depth)
            snapshot.appendChildren(of: current, to: &stack) { ($0, depth + 1) }
        }
        return maximum
    }

    private static func compare(
        _ lhs: ListItem,
        _ rhs: ListItem,
        descriptors: [ListSortDescriptor]
    ) -> Bool {
        for descriptor in descriptors {
            let order: ValueOrder
            switch descriptor.field {
            case .aggregateBytes:
                order = compareValues(lhs.record.aggregateBytes, rhs.record.aggregateBytes)
            case .contributedBytes:
                order = compareValues(lhs.record.contributedBytes, rhs.record.contributedBytes)
            case .reportedBytes:
                order = compareValues(lhs.record.reportedBytes ?? 0, rhs.record.reportedBytes ?? 0)
            case .name:
                order = compareValues(lhs.displayName, rhs.displayName)
            case .kind:
                order = compareValues(lhs.record.kind.rawValue, rhs.record.kind.rawValue)
            }
            if order != .same {
                return descriptor.ascending ? order == .ascending : order == .descending
            }
        }
        return lhs.record.id < rhs.record.id
    }

    private static func compareValues<T: Comparable>(_ lhs: T, _ rhs: T) -> ValueOrder {
        if lhs < rhs { return .ascending }
        if lhs > rhs { return .descending }
        return .same
    }
}
