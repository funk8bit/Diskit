import DiskitScanner

public enum AggregateOrigin: String, Hashable, Sendable { case hierarchy, ranked }

public struct AggregateDescriptor: Hashable, Sendable {
    public let displayID: UInt32
    public let aggregateID: NodeID
    public let parent: NodeID
    public let origin: AggregateOrigin
    public let fraction: Double
    public let totalCount: Int
}

/// Display-only group IDs occupy a range beyond every actual node in this
/// revision and beyond the file-type graph's synthetic IDs, which start at the
/// node count too (`FileTypeIndex.syntheticCapacity`), so no ID names an item
/// of both graphs. The scanner's aggregate ID is a member ID and
/// cannot itself serve as an unambiguous action target in a frontend
/// displaying expanded members.
public struct AggregateCatalog: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let focus: NodeID
    public let descriptors: [AggregateDescriptor]

    public init(page: ScanPresentationPage, hierarchyFraction: Double) {
        scan = page.summary.scan; revision = page.summary.revision; focus = page.hierarchy.focusedNode
        let groups = page.hierarchy.smallObjectAggregates.map { ($0, AggregateOrigin.hierarchy, hierarchyFraction) }
            + page.listEntries.compactMap { entry -> (SmallObjectAggregateItem, AggregateOrigin, Double)? in
                if case let .smallObjectAggregate(group) = entry {
                    return (group, .ranked, SmallObjectAggregator.defaultFractionThreshold)
                }
                return nil
            }
        descriptors = groups.enumerated().compactMap { index, value in
            let id = UInt64(page.summary.nodeIDLimit) + UInt64(FileTypeIndex.syntheticCapacity) + UInt64(index)
            guard id <= UInt64(UInt32.max) else { return nil }
            return AggregateDescriptor(displayID: UInt32(id), aggregateID: value.0.id,
                parent: value.0.parent, origin: value.1, fraction: value.2, totalCount: value.0.memberCount)
        }
    }

    public func descriptor(id: NodeID, parent: NodeID, origin: AggregateOrigin) -> AggregateDescriptor? {
        descriptors.first { $0.aggregateID == id && $0.parent == parent && $0.origin == origin }
    }
}

public struct AggregatePageContext: Hashable, Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let focus: NodeID
    public let group: AggregateDescriptor
}

public struct AggregatePageRequest: Hashable, Sendable {
    public let context: AggregatePageContext
    public let page: Int
    public let generation: UInt64
}

/// One bounded expansion, invalidated by scope/revision changes. Async results
/// may only commit against their exact request, including close/reopen epochs.
public struct AggregateExpansion: Sendable {
    public enum State: String, Sendable { case closed, loading, ready, failed }
    public static let pageSize = 200
    public private(set) var context: AggregatePageContext?
    public private(set) var page = 0
    public private(set) var members: [ListItem] = []
    public private(set) var state: State = .closed
    private var catalog: AggregateCatalog?
    private var generation: UInt64 = 0
    private var inFlight = false
    public init() {}

    public var pages: Int { context.map { max(1, ($0.group.totalCount - 1) / Self.pageSize + 1) } ?? 0 }

    public mutating func update(_ catalog: AggregateCatalog, enabled: Bool) {
        self.catalog = enabled ? catalog : nil
        guard enabled else { close(); return }
        guard let previous = context else { return }
        guard previous.scan == catalog.scan, previous.focus == catalog.focus,
              let group = catalog.descriptor(id: previous.group.aggregateID,
                  parent: previous.group.parent, origin: previous.group.origin) else { close(); return }
        let current = AggregatePageContext(scan: catalog.scan, revision: catalog.revision, focus: catalog.focus, group: group)
        if current != previous {
            context = current; page = min(page, pages - 1); invalidate()
        }
    }

    @discardableResult public mutating func open(displayID: UInt32, page requested: Int = 0) -> Bool {
        guard let catalog, let group = catalog.descriptors.first(where: { $0.displayID == displayID }) else { return false }
        let shown = (context, page)
        context = AggregatePageContext(scan: catalog.scan, revision: catalog.revision, focus: catalog.focus, group: group)
        page = min(max(0, requested), pages - 1)
        // The page shown, or on its way, keeps its members and its request;
        // a failed page is asked for again.
        if (context, page) != shown || state == .failed { invalidate() }
        return true
    }

    public mutating func close() {
        context = nil; page = 0; members = []; state = .closed; inFlight = false; generation &+= 1
    }

    private mutating func invalidate() {
        members = []; state = .loading; inFlight = false; generation &+= 1
    }

    public mutating func takeRequest() -> AggregatePageRequest? {
        guard state == .loading, !inFlight, let context else { return nil }
        inFlight = true
        return AggregatePageRequest(context: context, page: page, generation: generation)
    }

    @discardableResult public mutating func complete(_ request: AggregatePageRequest, result: SmallObjectMemberPage?) -> Bool {
        guard request.context == context, request.page == page, request.generation == generation, inFlight else { return false }
        inFlight = false
        guard let result, result.scan == request.context.scan, result.revision == request.context.revision,
              result.parent == request.context.group.parent, result.aggregateID == request.context.group.aggregateID,
              result.pageIndex == page, result.totalCount == request.context.group.totalCount else {
            members = []; state = .failed; return true
        }
        members = result.items; state = .ready; return true
    }
}
