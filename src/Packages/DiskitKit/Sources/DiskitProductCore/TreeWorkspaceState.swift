import DiskitScanner

/// A displayed filesystem scope. Generation also rejects replies after leaving
/// and returning to the same scope, or after a sibling-sort change.
public struct TreeWorkspaceContext: Hashable, Sendable {
    public let scan: ScanID
    public let root: NodeID
    public let revision: Revision
    public let generation: UInt64
}

public struct TreeChildrenRequest: Sendable {
    public let context: TreeWorkspaceContext
    public let serial: UInt64
    public let query: TreeChildrenQuery
}

public struct TreeRevealRequest: Hashable, Sendable {
    public let context: TreeWorkspaceContext
    public let serial: UInt64
    public let node: NodeID
}

/// Treemap-only state, independent of chart geometry, grouping and native focus.
/// NavigationState remains the navigation authority; synchronize its current
/// root/selection before issuing or accepting requests. Native views retain only
/// visible pages, and explicitly request continuations (never all descendants).
public struct TreeWorkspaceState: Sendable {
    /// Orders snapshots and asynchronous replies queued onto a native UI thread.
    public private(set) var version: UInt64 = 0
    public private(set) var context: TreeWorkspaceContext?
    public private(set) var selection: NodeID?
    /// Automatic native materialization may reveal a selection until a newer
    /// collapse overrides it. Keep this decision across sorting/revisions and
    /// chart suspension; an explicit reveal command is still available.
    public private(set) var revealSelection = false
    public private(set) var expanded: Set<NodeID> = []
    public private(set) var sort = TreeSortDescriptor()
    public private(set) var revealedPath: TreeAncestorPath?
    private var generation: UInt64 = 0
    private var serial: UInt64 = 0
    private var children: [NodeID: UInt64] = [:]
    private var continuations: [NodeID: TreePageCursor] = [:]
    private var reveal: TreeRevealRequest?

    public init() {}

    public mutating func reset() {
        version &+= 1
        generation &+= 1
        context = nil; selection = nil; expanded = []; revealSelection = false
        invalidateQueries()
    }

    /// Progressive revisions discard pages/cursors but retain scan-local
    /// expansion and selection. A new scan clears all identity-based state.
    public mutating func synchronize(scan: ScanID, root: NodeID, revision: Revision, selection: NodeID?) {
        let newScan = context?.scan != scan
        let newRoot = newScan || context?.root != root
        if newScan { expanded = [] }
        if newRoot { expanded.insert(root); revealSelection = selection != nil }
        if newRoot || context?.revision != revision {
            version &+= 1
            generation &+= 1
            context = TreeWorkspaceContext(scan: scan, root: root, revision: revision, generation: generation)
            invalidateQueries()
        }
        select(selection)
    }

    /// Repeat clicks retain selection and do not invalidate an in-flight reveal.
    public mutating func select(_ node: NodeID?) {
        guard selection != node else { return }
        version &+= 1
        selection = node; revealSelection = node != nil; reveal = nil; revealedPath = nil
    }

    @discardableResult public mutating func setExpanded(_ node: NodeID, _ value: Bool,
                                                        context expected: TreeWorkspaceContext) -> Bool {
        guard context == expected else { return false }
        // A call that changes nothing advances nothing; it is still accepted.
        // A collapse also ends a reveal, so it changes something
        // while one is held or may still start.
        guard value ? !expanded.contains(node) : expanded.contains(node) || children[node] != nil
                || continuations[node] != nil || reveal != nil || revealedPath != nil || revealSelection
        else { return true }
        version &+= 1
        if value { expanded.insert(node) }
        else {
            expanded.remove(node)
            children.removeValue(forKey: node); continuations.removeValue(forKey: node)
            // A late map reveal must not undo a more recent disclosure click.
            reveal = nil; revealedPath = nil
            revealSelection = false
        }
        return true
    }

    @discardableResult public mutating func setSort(_ value: TreeSortDescriptor,
                                                    context expected: TreeWorkspaceContext) -> Bool {
        guard context == expected else { return false }
        guard sort != value else { return true }
        version &+= 1
        sort = value; generation &+= 1
        context = TreeWorkspaceContext(scan: expected.scan, root: expected.root,
                                       revision: expected.revision, generation: generation)
        invalidateQueries()
        return true
    }

    public mutating func requestChildren(parent: NodeID, next: Bool = false, pageSize: Int = 200,
                                        context expected: TreeWorkspaceContext) -> TreeChildrenRequest? {
        guard context == expected, expanded.contains(parent),
              !next || continuations[parent] != nil else { return nil }
        serial &+= 1; children[parent] = serial
        let query = TreeChildrenQuery(scan: expected.scan, root: expected.root, parent: parent,
            sort: sort, pageSize: min(1_000, max(1, pageSize)), cursor: next ? continuations[parent] : nil,
            expectedRevision: expected.revision)
        return TreeChildrenRequest(context: expected, serial: serial, query: query)
    }

    public func accepts(_ request: TreeChildrenRequest) -> Bool {
        context == request.context && children[request.query.parent] == request.serial
            && expanded.contains(request.query.parent)
    }

    /// A page or path may be newer than its context: the scanner serves a
    /// running scan's newest state for the displayed result's revision,
    /// and an ended scan's only at that revision.
    @discardableResult public mutating func complete(_ request: TreeChildrenRequest, page: TreeChildrenPage) -> Bool {
        guard accepts(request), page.scan == request.context.scan, page.root == request.context.root,
              page.revision >= request.context.revision, page.parent.record.id == request.query.parent,
              page.sort == sort, page.items.count <= request.query.pageSize else { return false }
        children.removeValue(forKey: request.query.parent)
        continuations[request.query.parent] = page.nextCursor
        return true
    }

    @discardableResult public mutating func fail(_ request: TreeChildrenRequest) -> Bool {
        guard accepts(request) else { return false }
        children.removeValue(forKey: request.query.parent)
        return true
    }

    public mutating func requestReveal(context expected: TreeWorkspaceContext,
                                       automatically: Bool = false) -> TreeRevealRequest? {
        guard context == expected, let selection, !automatically || revealSelection else { return nil }
        serial &+= 1
        let request = TreeRevealRequest(context: expected, serial: serial, node: selection)
        reveal = request
        return request
    }

    public func accepts(_ request: TreeRevealRequest) -> Bool {
        context == request.context && reveal == request && selection == request.node
    }

    @discardableResult public mutating func complete(_ request: TreeRevealRequest, path: TreeAncestorPath) -> Bool {
        guard accepts(request), path.scan == request.context.scan, path.revision >= request.context.revision,
              path.root == request.context.root, path.node == request.node,
              path.items.first?.record.id == path.root, path.items.last?.record.id == path.node,
              Set(path.items.map(\.record.id)).count == path.items.count else { return false }
        for (parent, child) in zip(path.items, path.items.dropFirst()) {
            guard child.record.parent == parent.record.id else { return false }
        }
        version &+= 1
        expanded.formUnion(path.items.dropLast().map(\.record.id))
        revealSelection = true
        revealedPath = path; reveal = nil
        return true
    }

    @discardableResult public mutating func fail(_ request: TreeRevealRequest) -> Bool {
        guard accepts(request) else { return false }
        version &+= 1
        reveal = nil; revealedPath = nil
        return true
    }

    /// Suspend an adapter without discarding same-scan expansion/selection.
    public mutating func cancelRequests() {
        version &+= 1
        generation &+= 1
        if let old = context {
            context = TreeWorkspaceContext(scan: old.scan, root: old.root,
                                           revision: old.revision, generation: generation)
        }
        invalidateQueries()
    }

    private mutating func invalidateQueries() {
        children = [:]; continuations = [:]; reveal = nil; revealedPath = nil
    }
}
