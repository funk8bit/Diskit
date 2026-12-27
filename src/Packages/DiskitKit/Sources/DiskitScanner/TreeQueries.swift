/// Sibling sorting affects only the text tree. Size and percentage both use
/// aggregate contributed bytes, as the hierarchy map does; siblings share a
/// denominator. Equal values always sort by scan-local identity ascending.
public enum TreeSortField: Hashable, Sendable {
    case name
    case size
    case percentOfParent
}

public struct TreeSortDescriptor: Hashable, Sendable {
    public let field: TreeSortField
    public let ascending: Bool

    public init(_ field: TreeSortField = .size, ascending: Bool = false) {
        self.field = field
        self.ascending = ascending
    }
}

/// Continuations are valid only for their original scan, revision, scope,
/// parent and ordering; while the scan runs, also at its later revisions,
/// where a page may repeat or skip rows as sizes change. They
/// retain no tree snapshot or UI rows.
public struct TreePageCursor: Hashable, Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let root: NodeID
    public let parent: NodeID
    public let sort: TreeSortDescriptor
    public let after: NodeID
}

public struct TreeChildrenQuery: Sendable {
    public let scan: ScanID
    public let root: NodeID
    public let parent: NodeID
    public let sort: TreeSortDescriptor
    public let pageSize: Int
    public let cursor: TreePageCursor?
    public let expectedRevision: Revision?

    public init(
        scan: ScanID, root: NodeID, parent: NodeID,
        sort: TreeSortDescriptor = TreeSortDescriptor(),
        pageSize: Int = 200, cursor: TreePageCursor? = nil,
        expectedRevision: Revision? = nil
    ) {
        self.scan = scan
        self.root = root
        self.parent = parent
        self.sort = sort
        self.pageSize = pageSize
        self.cursor = cursor
        self.expectedRevision = expectedRevision
    }
}

public struct TreeRow: Sendable {
    /// Exact retained metrics, ownership and completeness. Reported bytes are
    /// for the scan's metric, not a fabricated logical/allocated pair.
    public let record: NodeRecord
    public let displayName: String
    public let hasChildren: Bool
    /// Exact denominator; the displayed root uses its own weight. Nil means
    /// arithmetic overflow makes the denominator unavailable.
    public let parentWeight: UInt64?

    /// Known contributed share in 0...1; incomplete/discovering accounting is
    /// disclosed by record.completeness. Zero/overflow denominators are nil.
    public var fractionOfParent: Double? {
        guard let parentWeight, parentWeight > 0,
              !record.flags.contains(.arithmeticOverflow) else { return nil }
        return Double(record.aggregateBytes) / Double(parentWeight)
    }
}

public struct TreeChildrenPage: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let root: NodeID
    public let parent: TreeRow
    public let sort: TreeSortDescriptor
    public let totalCount: Int
    public let items: [TreeRow]
    public let nextCursor: TreePageCursor?
}

public struct TreeAncestorPath: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let root: NodeID
    public let node: NodeID
    /// Displayed root through selected item, inclusive. No siblings or
    /// descendants are exported. Names are literal path components.
    public let items: [TreeRow]
}

extension ScanService {
    public func treeChildren(_ query: TreeChildrenQuery) async throws -> TreeChildrenPage {
        let page = try await store(for: query.scan).treeChildren(query)
        _ = try store(for: query.scan)
        return page
    }

    public func treeAncestors(
        scan: ScanID, root: NodeID, node: NodeID,
        expectedRevision: Revision? = nil
    ) async throws -> TreeAncestorPath {
        let path = try await store(for: scan).treeAncestors(
            root: root, node: node, expectedRevision: expectedRevision
        )
        _ = try store(for: scan)
        return path
    }
}
