import DiskitScanner

public struct NavigationContext: Hashable, Sendable {
    public let scan: ScanID?
    public let focus: NodeID
    public let generation: UInt64
}

/// Scan-local navigation and selection. Native adapters resolve node metadata;
/// asynchronous results must match the context that requested them.
public struct NavigationState: Sendable {
    public private(set) var scan: ScanID?
    public private(set) var focus = NodeID(rawValue: 0)
    public private(set) var selection: NodeID?
    public private(set) var history = [NodeID(rawValue: 0)]
    public private(set) var historyIndex = 0
    public private(set) var breadcrumbs = [NodeID(rawValue: 0)]
    private var generation: UInt64 = 0
    private var initialHomeFocusConsidered = false
    public init() {}
    public var context: NavigationContext { NavigationContext(scan: scan, focus: focus, generation: generation) }
    public var canGoBack: Bool { scan != nil && historyIndex > 0 }
    public var canGoForward: Bool { scan != nil && historyIndex + 1 < history.count }
    public var canGoToParent: Bool { scan != nil && breadcrumbs.count > 1 }

    public mutating func reset(scan: ScanID? = nil) {
        self.scan = scan; focus = NodeID(rawValue: 0); selection = nil
        history = [focus]; historyIndex = 0; breadcrumbs = [focus]; generation &+= 1
        initialHomeFocusConsidered = false
    }
    /// Preserve the Linux clients' initial /home presentation: once its completed
    /// root has one displayed direct directory, open that directory. The bridge
    /// resolves concrete hierarchy metadata; files and synthetic groups are not
    /// directory candidates. Consider even an empty/ambiguous result only once,
    /// so Back and later publications cannot force the user into it again.
    @discardableResult public mutating func focusSoleHomeDirectory(
        rootPath: String, complete: Bool, directDirectories: @autoclosure () -> [NodeID], context expected: NavigationContext
    ) -> Bool {
        guard scan != nil, context == expected, !initialHomeFocusConsidered,
              rootPath == "/home", complete, focus.rawValue == 0 else { return false }
        initialHomeFocusConsidered = true
        let directDirectories = directDirectories()
        guard directDirectories.count == 1, let directory = directDirectories.first else { return false }
        return navigate(to: directory)
    }
    /// The selection already held changes nothing, so a host's mirror of a
    /// click's or navigation's selection doesn't advance the generation again.
    public mutating func select(_ node: NodeID?) {
        guard selection != node else { return }
        selection = node; generation &+= 1
    }
    /// Pointer selection selects without changing focus or navigation history;
    /// a repeat click keeps the selection (D2).
    public mutating func click(_ node: NodeID) {
        select(node)
    }
    public static func directDirectoryCandidates(in page: HierarchyPage) -> [NodeID] {
        page.items.compactMap { item in
            guard item.record.parent == page.focusedNode, item.depth == 1,
                  item.record.kind == .directory else { return nil }
            return item.record.id
        }
    }
    @discardableResult public mutating func navigate(to node: NodeID, retainingSelection: NodeID? = nil) -> Bool {
        guard scan != nil, node != focus else { return false }
        if historyIndex + 1 < history.count { history.removeSubrange((historyIndex + 1)...) }
        history.append(node); historyIndex = history.count - 1
        applyFocus(node, selection: retainingSelection)
        return true
    }
    @discardableResult public mutating func back() -> Bool {
        guard canGoBack else { return false }
        historyIndex -= 1; applyFocus(history[historyIndex], selection: nil); return true
    }
    @discardableResult public mutating func forward() -> Bool {
        guard canGoForward else { return false }
        historyIndex += 1; applyFocus(history[historyIndex], selection: nil); return true
    }
    @discardableResult public mutating func parent() -> Bool {
        guard canGoToParent else { return false }
        return navigate(to: breadcrumbs[breadcrumbs.count - 2])
    }
    /// Every node the state names, to look up after a folder rescan.
    public var nodes: Set<NodeID> { Set(history).union(selection.map { [$0] } ?? []) }
    /// After `folder` was read again: drops the history entries and selection
    /// that are not `present` any more. A focus that is gone, opened in the
    /// folder meanwhile, becomes the folder.
    public mutating func retain(_ present: Set<NodeID>, rescanned folder: NodeID) {
        var kept: [NodeID] = []
        var index = 0
        for (offset, node) in history.enumerated() {
            let node = present.contains(node) ? node : offset == historyIndex ? folder : nil
            // Two entries that meet across a dropped one are one place.
            if let node, kept.last != node { kept.append(node) }
            if offset == historyIndex { index = kept.count - 1 }
        }
        history = kept; historyIndex = index
        let keptSelection = selection.flatMap { present.contains($0) ? $0 : nil }
        if focus != history[index] { applyFocus(history[index], selection: keptSelection) }
        else { select(keptSelection) }
    }
    @discardableResult public mutating func updateBreadcrumbs(_ nodes: [NodeID], context expected: NavigationContext) -> Bool {
        guard scan != nil, context == expected, nodes.first == NodeID(rawValue: 0), nodes.last == focus,
              Set(nodes).count == nodes.count else { return false }
        breadcrumbs = nodes; return true
    }
    @discardableResult public mutating func activate(node: NodeID, parent: NodeID?, kind: NodeKind,
                                                    context expected: NavigationContext) -> Bool {
        guard scan != nil, context == expected else { return false }
        guard let target = Self.activationTarget(node: node, parent: parent, kind: kind) else { return false }
        return navigate(to: target, retainingSelection: kind == .directory || kind == .packageDirectory ? nil : node)
    }
    /// Presentation eligibility uses the same destination as activation. Synthetic
    /// groups keep their separate expansion action; unknown metadata fails closed.
    public static func canOpenView(node: NodeID, parent: NodeID?, kind: NodeKind?,
                                   focus: NodeID, synthetic: Bool) -> Bool {
        guard !synthetic, let kind,
              let target = activationTarget(node: node, parent: parent, kind: kind) else { return false }
        return target != focus
    }
    private static func activationTarget(node: NodeID, parent: NodeID?, kind: NodeKind) -> NodeID? {
        switch kind {
        case .directory, .packageDirectory: return node
        case .regularFile, .symbolicLink, .other: return parent
        }
    }
    private mutating func applyFocus(_ node: NodeID, selection: NodeID?) {
        focus = node; self.selection = selection; generation &+= 1
        // A prior focus's parent must never remain actionable while the new
        // breadcrumb query is in flight.
        breadcrumbs = node.rawValue == 0 ? [node] : []
    }
}
