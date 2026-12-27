import AppKit
import DiskitLocalization
import DiskitProductCore
import DiskitScanner
import SwiftUI

/// Native page storage and task delivery. All expansion, sorting, selection
/// reveal and reply acceptance decisions belong to TreeWorkspaceState.
@MainActor
final class TreemapTreeModel: ObservableObject {
    /// Each change, told whether the rows' IDs changed with it: the gathered
    /// coverage query reads them, and a selection or an expansion that loads
    /// no rows leaves them.
    var didChange: ((_ rowIDsChanged: Bool) -> Void)?
    @Published private(set) var version: UInt64 = 0 {
        didSet {
            visibleChildrenCache.removeAll(keepingCapacity: true); revealedIDs = nil
            let rowIDs = rowIDsChanged; rowIDsChanged = false; didChange?(rowIDs)
        }
    }
    private(set) var state = TreeWorkspaceState()
    /// Each write adds or replaces one row or keeps some of them, so the IDs
    /// change exactly when the count does.
    private(set) var rows: [NodeID: TreeRow] = [:] {
        didSet { if rows.count != rowCount { rowCount = rows.count; rowIDsChanged = true } }
    }
    private var rowCount = 0, rowIDsChanged = false
    private(set) var children: [NodeID: [NodeID]] = [:]
    private(set) var more: Set<NodeID> = []
    /// `visibleChildren(of:)` per parent for the current `version`:
    /// the outline asks for it once per child row. Every change to `children`
    /// or the revealed path bumps `version`, which empties it.
    private var visibleChildrenCache: [NodeID: [NodeID]] = [:]
    /// `revealedPathIDs` for the current `version`, built when first asked
    /// for. Every change to the revealed path bumps `version`, which
    /// empties it.
    private var revealedIDs: [NodeID]?
    /// `pruneRows`'s retained rows, held across calls and emptied after each.
    private var pruneRetained: Set<NodeID> = []
    /// Accepted failures, as people read them: a page or root-row query, and
    /// the selection's reveal. They stay until a retry or a reload of the scope.
    /// Neither is `@Published`, which sends a change for every write: the
    /// failure held, written again (each reload and sort writes `error` nil,
    /// each reveal `revealError`), sends nothing; a new one sends
    /// `objectWillChange` before it is stored. A reload, sort or reset that
    /// empties the rows advances `version` in the same call, and its send
    /// redraws the outline.
    private(set) var error: ProductMessage? {
        willSet { if newValue != error { objectWillChange.send() } }
    }
    private(set) var revealError: ProductMessage? {
        willSet { if newValue != revealError { objectWillChange.send() } }
    }
    private let service: ScanService
    private(set) var requests: [NodeID: Task<Void, Never>] = [:]
    private var revealTask: Task<Void, Never>?
    /// The page query `load` sends. The app tests wrap it to hold a page in flight.
    var childrenQuery: @Sendable (TreeChildrenQuery) async throws -> TreeChildrenPage

    init(service: ScanService) {
        self.service = service
        childrenQuery = { try await service.treeChildren($0) }
    }

    func suspend() {
        for task in requests.values { task.cancel() }
        revealTask?.cancel(); requests = [:]
        state.cancelRequests()
        rows = [:]; children = [:]; more = []; version &+= 1
    }

    func reset() {
        for task in requests.values { task.cancel() }
        revealTask?.cancel()
        requests = [:]; rows = [:]; children = [:]; more = []
        state.reset(); error = nil; revealError = nil; version &+= 1
    }

    /// The failure lines the tree pane shows.
    var failures: [String] {
        // Appended directly: no interim array of optionals, and none at all
        // without a failure.
        var lines: [String] = []
        if let error { lines.append(ProductText.render(ProductMessage(.tree_failed_detail, messages: ["detail": error]))) }
        if let revealError {
            lines.append(ProductText.render(ProductMessage(.tree_reveal_failed, messages: ["detail": revealError])))
        }
        return lines
    }

    func synchronize(scan: ScanID, root: NodeID, revision: Revision, selection: NodeID?) {
        let previous = (state.context, state.version)
        state.synchronize(scan: scan, root: root, revision: revision, selection: selection)
        // The scope's row on its way is not asked for again.
        let reload = previous.0 != state.context || (rows[root] == nil && requests[root] == nil)
        if reload {
            for task in requests.values { task.cancel() }
            requests = [:]; rows = [:]; children = [:]; more = []; error = nil
            if state.expanded.contains(root) { load(root) }
            else if let context = state.context {
                requests[root] = Task { [weak self, service] in
                    do {
                        let path = try await service.treeAncestors(scan: scan, root: root,
                            node: root, expectedRevision: revision)
                        guard let self, !Task.isCancelled, state.context == context else { return }
                        rows[root] = path.items.first
                        requests[root] = nil; version &+= 1
                        if state.expanded.contains(root) { load(root) }
                    } catch {
                        guard let self, !Task.isCancelled, state.context == context else { return }
                        requests[root] = nil
                        // A result the scan has moved past by ending (while
                        // it runs, it serves its newest state) is no
                        // failure: its next result reloads the tree.
                        if ![.querySnapshotExpired, .unavailableRevision].contains(error as? QueryError) {
                            self.error = ProductMessage(error: error)
                        }
                        version &+= 1
                    }
                }
            }
        }
        // The same scope and selection, with the scope's row held or on its
        // way, change nothing: no reveal again, no new version, so no redraw
        // and no emptied caches.
        guard reload || previous.1 != state.version else { return }
        revealSelection()
        version &+= 1
    }

    /// Reload the scope after a reported failure: cancel every request and
    /// query the root, its expanded pages and the selection's path again.
    func retry(scan: ScanID, root: NodeID, revision: Revision, selection: NodeID?) {
        suspend()
        synchronize(scan: scan, root: root, revision: revision, selection: selection)
    }

    func select(_ node: NodeID?) {
        guard state.selection != node else { return }
        state.select(node)
        revealSelection()
        version &+= 1
    }

    func expand(_ node: NodeID, _ expanded: Bool) {
        guard let context = state.context,
              state.setExpanded(node, expanded, context: context) else { return }
        if expanded { load(node) } else { requests.removeValue(forKey: node)?.cancel(); dropHiddenPages() }
        pruneRows()
        version &+= 1
    }

    /// Keeps the pages of the expanded folders shown and of no other, as GTK
    /// and Windows do: a collapsed folder's page and those of the folders
    /// inside it go, with their rows and requests, so expanding it again
    /// shows the loading row until its first page comes back,
    /// and so do those of a folder only a revealed path showed,
    /// once the path changes. The folders shown are those reached
    /// from the root through expanded folders' loaded pages and those on the
    /// revealed path, which all show. The root's row shows, collapsed or not,
    /// so its request stays: with the root collapsed, that is its row's
    /// query; a collapse cancels the collapsed folder's own request first.
    private func dropHiddenPages() {
        let root = state.context?.root
        var shown: Set<NodeID> = []
        var parents = (root.map { [$0] } ?? []) + (state.revealedPath?.items.map(\.record.id) ?? [])
        while let parent = parents.popLast() {
            guard state.expanded.contains(parent), shown.insert(parent).inserted else { continue }
            parents.append(contentsOf: children[parent] ?? [])
        }
        children = children.filter { shown.contains($0.key) }
        more.formIntersection(shown)
        for (parent, request) in requests where parent != root && !shown.contains(parent) {
            request.cancel()
            requests[parent] = nil
        }
    }

    func sort(_ descriptor: TreeSortDescriptor) {
        guard let context = state.context,
              state.setSort(descriptor, context: context), context != state.context else { return }
        for task in requests.values { task.cancel() }
        requests = [:]; children = [:]; more = []; error = nil
        // A new sort invalidates every child page. Retain only the scope row,
        // which must also remain visible when the root is collapsed.
        rows = rows[context.root].map { [context.root: $0] } ?? [:]
        load(context.root)
        revealSelection()
        version &+= 1
    }

    func load(_ parent: NodeID, next: Bool = false) {
        guard requests[parent] == nil, let context = state.context,
              let request = state.requestChildren(parent: parent, next: next, context: context) else { return }
        requests[parent] = Task { [weak self, childrenQuery] in
            do {
                let page = try await childrenQuery(request.query)
                guard let self, !Task.isCancelled, state.complete(request, page: page) else { return }
                requests[parent] = nil
                rows[parent] = page.parent
                for row in page.items { rows[row.record.id] = row }
                var ids = page.items.map(\.record.id)
                if next {
                    // A running scan's next page may repeat a row an earlier
                    // page loaded (TreeQueries): the row keeps its first place,
                    // with its newer value, so each item is listed once.
                    // simplified: the loaded IDs are hashed again for each next
                    // page, O(loaded) per page; keep a set per folder beside
                    // `children` if paging very large folders shows the cost.
                    var loaded = Set(children[parent] ?? [])
                    ids.removeAll { !loaded.insert($0).inserted }
                    // A next page appends in place rather than copying the folder's
                    // loaded children for each page.
                    children[parent, default: []].append(contentsOf: ids)
                } else { children[parent] = ids }
                if page.nextCursor == nil { more.remove(parent) } else { more.insert(parent) }
                pruneRows()
                version &+= 1
                for id in ids where state.expanded.contains(id) { load(id) }
            } catch {
                guard let self, !Task.isCancelled, state.fail(request) else { return }
                requests[parent] = nil
                // As for the root's row: no failure for a result the scan
                // has moved past by ending.
                if ![.querySnapshotExpired, .unavailableRevision].contains(error as? QueryError) {
                    self.error = ProductMessage(error: error)
                }
                version &+= 1
            }
        }
    }

    private func revealSelection() {
        revealTask?.cancel()
        revealError = nil
        guard let context = state.context,
              let request = state.requestReveal(context: context, automatically: true) else {
            // No path shows a folder now.
            dropHiddenPages(); pruneRows(); return
        }
        // The last path's pages stay until the new one comes back, since it
        // may show their folders again.
        pruneRows()
        revealTask = Task { [weak self, service] in
            do {
                let path = try await service.treeAncestors(scan: context.scan, root: context.root,
                    node: request.node, expectedRevision: context.revision)
                guard let self, !Task.isCancelled, state.complete(request, path: path) else { return }
                for row in path.items { rows[row.record.id] = row }
                dropHiddenPages()
                pruneRows()
                // Ancestors outside loaded sibling pages remain individually
                // reachable without eagerly materializing intervening pages.
                // A selected folder still expanded, whose page went with an
                // earlier path or a collapse, loads it again.
                for row in path.items where children[row.record.id] == nil {
                    load(row.record.id)
                }
                version &+= 1
            } catch {
                guard let self, !Task.isCancelled, state.fail(request) else { return }
                dropHiddenPages()
                pruneRows()
                // A selection outside the displayed root, such as a gathered
                // item, has no path here to show. Nor has a result the scan
                // has moved past by ending, until its next result.
                if ![.unknownNode, .invalidQuery, .querySnapshotExpired,
                     .unavailableRevision].contains(error as? QueryError) {
                    revealError = ProductMessage(error: error)
                }
                version &+= 1
            }
        }
    }

    /// Pages own their materialized records; only the current shared reveal
    /// owns additional ancestor/selected records outside those pages.
    /// The set is the model's held scratch, filled in its kept capacity and
    /// emptied after each use, and the rows are filtered only when some row
    /// goes.
    private func pruneRows() {
        pruneRetained.formUnion(children.keys)
        for ids in children.values { pruneRetained.formUnion(ids) }
        if let root = state.context?.root { pruneRetained.insert(root) }
        if let path = state.revealedPath { pruneRetained.formUnion(path.items.lazy.map(\.record.id)) }
        if !rows.keys.allSatisfy(pruneRetained.contains) { rows = rows.filter { pruneRetained.contains($0.key) } }
        pruneRetained.removeAll(keepingCapacity: true)
    }

    /// Resolve the scan-root path, including ancestors above the displayed root.
    /// TreeItemDetails owns scope/revision validation; the adapter drops late delivery.
    func details(for node: NodeID) async -> TreeItemDetails? {
        guard let context = state.context,
              let path = try? await service.treeAncestors(scan: context.scan, root: NodeID(rawValue: 0), node: node,
                  expectedRevision: context.revision),
              !Task.isCancelled, state.context == context else { return nil }
        return TreeItemDetails(path: path, context: context)
    }

    /// The revealed path's IDs, from the displayed root to the selection, as
    /// the map's selection outline takes them: built once per `version`, not
    /// on each of the map's content passes.
    var revealedPathIDs: [NodeID] {
        if let revealedIDs { return revealedIDs }
        let ids = state.revealedPath?.items.map(\.record.id) ?? []
        revealedIDs = ids
        return ids
    }

    func visibleChildren(of parent: NodeID) -> [NodeID] {
        if let cached = visibleChildrenCache[parent] { return cached }
        var result = children[parent] ?? []
        if let path = state.revealedPath?.items,
           let row = path.first(where: { $0.record.parent == parent }),
           !result.contains(row.record.id) { result.append(row.record.id) }
        visibleChildrenCache[parent] = result
        return result
    }

    /// The view folder while its row is read, or an expanded folder while its
    /// first page is, shows a loading row, never an empty folder.
    func isLoading(_ node: NodeID) -> Bool {
        requests[node] != nil && children[node] == nil
    }
}

/// The tree's retained failures, with a way to load the scope again.
struct TreemapTreeNotice: View {
    @ObservedObject var tree: TreemapTreeModel
    let retry: () -> Void

    var body: some View {
        // Read once per body, not once for the test and again for the lines.
        let failures = tree.failures
        if !failures.isEmpty {
            WorkspaceFailureNotice(title: ProductText.render(ProductMessage(.tree_failed_title)),
                lines: failures, retry: retry, identifier: "treemap.tree.failure")
                .padding(.horizontal, 10)
        }
    }
}

private final class TreeOutlineItem {
    let node: NodeID
    /// A row that is no scan item: a folder's next page, or its loading row.
    let continuation: Bool
    let loading: Bool
    init(_ node: NodeID, continuation: Bool = false, loading: Bool = false) {
        self.node = node; self.continuation = continuation || loading; self.loading = loading
    }
}

/// The chart keyboard on a focused Sunburst or map (D11 decision): the arrows
/// move to the next or previous keyboard stop, wrapping, and Home and End go to
/// the first and last; the caller selects the stop.
enum ChartMoveKeys {
    /// The stop an arrow, Home or End reaches from `current`; with no current
    /// stop, Right and Down reach the first and Left and Up the last. Nil for
    /// any other key, a Command, Control or Option chord, or no stops.
    static func target(for event: NSEvent, from current: NodeID?, in targets: [NodeID]) -> NodeID? {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              !targets.isEmpty else { return nil }
        // Only the arrows search for the current stop, not every other key.
        func index() -> Int? { current.flatMap { targets.firstIndex(of: $0) } }
        switch event.keyCode {
        case 123, 126: return targets[((index() ?? 0) + targets.count - 1) % targets.count]
        case 124, 125: return targets[index().map { ($0 + 1) % targets.count } ?? 0]
        case 115: return targets[0]
        case 119: return targets[targets.count - 1]
        default: return nil
        }
    }
}

/// Home, End, Page Up and Page Down move and select in a native list or tree,
/// as the arrows do; AppKit only scrolls for them (D15 decision).
@MainActor
enum ListMoveKeys {
    /// The row an unmodified Home, End, Page Up or Page Down selects; nil for
    /// any other key or an empty table. A page is the rows in view, less one.
    static func row(for event: NSEvent, in table: NSTableView) -> Int? {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              table.numberOfRows > 0 else { return nil }
        let last = table.numberOfRows - 1
        let page = max(1, table.rows(in: table.visibleRect).length - 1)
        switch event.keyCode {
        case 115: return 0
        case 119: return last
        case 116: return max(0, table.selectedRow - page)
        case 121: return min(last, max(0, table.selectedRow + page))
        default: return nil
        }
    }

    /// Selects and reveals that row through the table's own selection
    /// notification, as an arrow key does; false leaves the key to AppKit.
    static func move(_ event: NSEvent, in table: NSTableView) -> Bool {
        guard let row = row(for: event, in: table) else { return false }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        return true
    }
}

/// Gives a SwiftUI Table's native table the list move keys. Placed behind the
/// Table, it acts while the focused table lies within its frame.
struct ListMoveKeysMonitor: NSViewRepresentable {
    /// Escape on the list: closes an open member page, true when it did (D6 decision).
    var escape: () -> Bool = { false }
    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.escape = escape }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    /// Whether a shown monitor guards `table`, so the window's other Escape
    /// meanings can defer to the list's (D6 decision).
    static func guards(_ table: NSTableView) -> Bool {
        MonitorView.shown.allObjects.contains { $0.guards(table) }
    }

    final class MonitorView: NSView {
        static let shown = NSHashTable<MonitorView>.weakObjects()
        var escape: () -> Bool = { false }
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        func guards(_ table: NSTableView) -> Bool {
            guard let window, table.window === window, !isHiddenOrHasHiddenAncestor,
                  let scroll = table.enclosingScrollView else { return false }
            let frame = scroll.convert(scroll.bounds, to: nil)
            return convert(bounds, to: nil).contains(CGPoint(x: frame.midX, y: frame.midY))
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            Self.shown.add(self)
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      let table = window.firstResponder as? NSTableView, self.guards(table) else { return event }
                if event.keyCode == 53,
                   event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                   self.escape() { return nil }
                return ListMoveKeys.move(event, in: table) ? nil : event
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            Self.shown.remove(self)
        }
    }
}

/// A plain click on the selected Results or tree row, which unselects it once
/// the double-click interval has passed, so opening the row never shows it
/// unselected first. Any later press or key cancels it.
@MainActor
final class PendingDeselect {
    private var work: DispatchWorkItem?
    private var monitor: Any?

    func start(_ deselect: @escaping () -> Void) {
        cancel()
        let click = NSApp.currentEvent?.timestamp
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            if event.timestamp != click { self?.cancel() }
            return event
        }
        let work = DispatchWorkItem { [weak self] in
            self?.cancel()
            deselect()
        }
        self.work = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    func cancel() {
        work?.cancel()
        work = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

final class TreeActionOutline: NSOutlineView {
    var actionMenu: ((Int) -> NSMenu?)?
    var showDetails: ((Int) -> Void)?
    var dismissDetails: (() -> Void)?
    private var detailTracking: NSTrackingArea?
    /// True while a click is tracked; `click()` owns that path, so the
    /// selection delegate leaves it alone.
    private(set) var tracking = false
    override func mouseDown(with event: NSEvent) {
        tracking = true
        defer { tracking = false }
        super.mouseDown(with: event)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let detailTracking { removeTrackingArea(detailTracking) }
        let area = NSTrackingArea(rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self)
        addTrackingArea(area); detailTracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        showDetails?(row(at: convert(event.locationInWindow, from: nil)))
    }
    override func mouseMoved(with event: NSEvent) {
        showDetails?(row(at: convert(event.locationInWindow, from: nil)))
        super.mouseMoved(with: event)
    }
    override func mouseExited(with event: NSEvent) { /* The coordinator monitors pane handoff. */ }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { dismissDetails?(); return }
        if !ListMoveKeys.move(event, in: self) { super.keyDown(with: event) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        dismissDetails?()
        return actionMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

struct TreemapTree: NSViewRepresentable {
    /// Keep native headings readable; narrow panes use the existing horizontal
    /// scroller instead of squeezing translated titles beneath their text width.
    /// A column keeps its heading whole and its widest value whole (M12).
    static func updateHeading(_ title: String, column: NSTableColumn, values: [String] = []) {
        guard column.title != title || column.headerToolTip != title else { return }
        column.title = title
        column.headerToolTip = title
        // Each tree column sorts on a click of its heading.
        column.minWidth = NativeTableHeading.minimumWidth(title, values: values, sorts: true)
        column.width = max(column.width, column.minWidth)
    }

    /// The widest value each numeric column shows.
    static func columnValues(_ key: String) -> [String] {
        switch key {
        case "percent": [Double(1).formatted(.percent.precision(.fractionLength(1)))]
        case "size": ByteText.cachedWidthSamples()
        default: []
        }
    }

    @ObservedObject var tree: TreemapTreeModel
    let selection: NodeID?
    let metricLabel: String
    let rootPath: String
    let select: (NodeID) -> Void
    let deselect: () -> Void
    let open: (NodeID) -> Void
    let quickLook: (NodeID) -> Void
    let reveal: (NodeID) -> Void
    let openInApplication: (NodeID) -> Void
    /// Binds a toggle to the collection as it is now (`bindGather`).
    let gather: (NodeID) -> () -> Bool
    let canGather: (NodeID) -> Bool
    let isGathered: (NodeID) -> Bool
    /// Gathered, or inside a gathered folder: the Gather entry's label (D4 decision).
    var isInGatheredSubtree: (NodeID) -> Bool = { _ in false }
    /// Gather Items mode: a click on a row is a Gather click, as a Command-click is.
    var gatherModeEnabled = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        host.setAccessibilityElement(true)
        host.setAccessibilityRole(.group)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        let outline = TreeActionOutline()
        outline.actionMenu = { [weak coordinator = context.coordinator] row in
            coordinator?.menu(for: row)
        }
        outline.showDetails = { [weak coordinator = context.coordinator] row in
            coordinator?.showDetails(row: row)
        }
        outline.dismissDetails = { [weak coordinator = context.coordinator] in
            coordinator?.dismissDetails()
        }
        outline.identifier = NSUserInterfaceItemIdentifier("treemap.tree")
        outline.setAccessibilityIdentifier("treemap.tree")
        for (key, title) in [("name", workspaceText("tree.name")), ("percent", workspaceText("tree.percent-parent")), ("size", metricLabel)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            // Each column starts at its own minimum; the name column takes the rest.
            column.width = 0
            Self.updateHeading(title, column: column, values: Self.columnValues(key))
            column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: key == "name")
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns.first
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.rowSizeStyle = .small
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsEmptySelection = true
        outline.delegate = context.coordinator; outline.dataSource = context.coordinator
        outline.target = context.coordinator
        outline.action = #selector(Coordinator.click)
        outline.doubleAction = #selector(Coordinator.activate)
        scroll.documentView = outline
        context.coordinator.outline = outline
        scroll.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: host.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        return host
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.dismissDetails()
        coordinator.cancelPendingGather()
        coordinator.pendingDeselect.cancel()
    }

    /// As proposed, and at least the heading and one row in height; the tree
    /// scrolls inside itself, sideways too (M12).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        guard let outline = context.coordinator.outline else { return nil }
        let legacy = NSScroller.preferredScrollerStyle == .legacy
        let scroller = legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let minimum = ceil((outline.headerView?.frame.height ?? 0) + outline.rowHeight
            + outline.intercellSpacing.height + scroller)
        let columns = outline.tableColumns.reduce(0) { $0 + $1.minWidth + outline.intercellSpacing.width }
        return CGSize(width: proposal.width ?? columns, height: max(proposal.height ?? minimum, minimum))
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.owner = self
        if let shared = context.environment.latestGatherClick { context.coordinator.latestGatherClick = shared }
        context.coordinator.update()
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var owner: TreemapTree
        weak var outline: NSOutlineView?
        private var items: [NodeID: TreeOutlineItem] = [:]
        private var continuations: [NodeID: TreeOutlineItem] = [:]
        private var loadingRows: [NodeID: TreeOutlineItem] = [:]
        private var updating = false
        private var version: UInt64?
        private var lastSelection: NodeID?
        private var detailTask: Task<Void, Never>?
        private var detailDismissTask: Task<Void, Never>?
        private var detailNode: NodeID?
        private var detailContext: TreeWorkspaceContext?
        private var detailView: NSScrollView?
        private var detailMonitor: Any?
        private var detailObservers: [NSObjectProtocol] = []

        func dismissDetails() {
            detailDismissTask?.cancel(); detailDismissTask = nil
            detailTask?.cancel(); detailTask = nil; detailNode = nil
            detailView?.removeFromSuperview(); detailView = nil
            if let detailMonitor { NSEvent.removeMonitor(detailMonitor) }
            detailMonitor = nil
            for observer in detailObservers { NotificationCenter.default.removeObserver(observer) }
            detailObservers = []
        }

        /// The details of the row under the pointer, after the hover delay;
        /// focus and the keyboard selection show none.
        func showDetails(row index: Int) {
            if let detailView, let window = detailView.window,
               detailView.bounds.contains(detailView.convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
                detailDismissTask?.cancel(); detailDismissTask = nil
                return
            }
            guard let outline, let item = outline.item(atRow: index) as? TreeOutlineItem,
                  !item.continuation else {
                if detailDismissTask == nil {
                    detailDismissTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        self?.dismissDetails()
                    }
                }
                return
            }
            detailDismissTask?.cancel(); detailDismissTask = nil
            guard detailNode != item.node else { return }
            dismissDetails()
            NotificationCenter.default.post(name: TreemapDetailSurface.claim, object: self)
            detailNode = item.node
            detailContext = owner.tree.state.context
            monitorDetails()
            detailTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self,
                      let details = await owner.tree.details(for: item.node),
                      !Task.isCancelled, detailNode == item.node else { return }
                present(details)
            }
        }

        private func present(_ details: TreeItemDetails) {
            guard let outline, let scroll = outline.enclosingScrollView,
                  scroll.bounds.width > 100, scroll.bounds.height > 80 else { return }
            let index = outline.row(forItem: item(details.row.record.id))
            guard index >= 0, outline.visibleRect.intersects(outline.rect(ofRow: index)) else { return }
            let text = TreemapTreeDetailText.make(details, root: owner.rootPath, metric: owner.metricLabel)
            let width = TreemapDetailSurface.width(of: text, maximumWidth: scroll.bounds.width - 16)
            let (textView, textHeight) = TreemapDetailSurface.textView(text: text, width: width)
            let row = scroll.convert(outline.rect(ofRow: index), from: outline)
            // Stay inside the tree pane and on the side with room, leaving the
            // source row operable. Native scrolling exposes arbitrarily long paths.
            let above = max(0, row.minY - scroll.bounds.minY - 8)
            let below = max(0, scroll.bounds.maxY - row.maxY - 8)
            let height = min(textHeight, max(above, below))
            guard height >= 30 else { return }
            let y = above > below ? row.minY - height - 4 : row.maxY + 4
            let popup = NSScrollView(frame: NSRect(x: scroll.bounds.maxX - width - 8,
                y: y, width: width, height: height))
            popup.hasVerticalScroller = true
            popup.autohidesScrollers = true
            popup.borderType = .lineBorder
            popup.drawsBackground = true; popup.backgroundColor = .controlBackgroundColor
            popup.documentView = textView
            popup.setAccessibilityIdentifier("treemap.tree.details")
            textView.setAccessibilityIdentifier("treemap.tree.details.text")
            guard let host = scroll.superview else { return }
            popup.frame = host.convert(popup.frame, from: scroll)
            host.addSubview(popup, positioned: .above, relativeTo: scroll)
            detailView = popup
            TreemapDetailSurface.shown = popup
        }

        private func monitorDetails() {
            detailObservers.append(NotificationCenter.default.addObserver(forName: TreemapDetailSurface.claim,
                object: nil, queue: .main) { [weak self] note in
                let source = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated {
                    guard let self, source != ObjectIdentifier(self) else { return }
                    self.dismissDetails()
                }
            })
            if let scroll = outline?.enclosingScrollView {
                scroll.postsFrameChangedNotifications = true
                detailObservers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                    object: scroll, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.dismissDetails() }
                })
            }
            if let window = outline?.window {
                for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification] {
                    detailObservers.append(NotificationCenter.default.addObserver(forName: name,
                        object: window, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.dismissDetails() }
                    })
                }
            }
            // The overlay remains scrollable; entering another pane, scrolling
            // the source tree, a click or changing window clears it
            // immediately; focus leaving the tree does not.
            detailMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .scrollWheel, .leftMouseDown, .keyDown]) { [weak self] event in
                guard let self, let outline = self.outline else { return event }
                let inPopup = self.detailView.map { popup in
                    event.window === popup.window && popup.bounds.contains(popup.convert(event.locationInWindow, from: nil))
                } ?? false
                if inPopup { self.detailDismissTask?.cancel(); self.detailDismissTask = nil }
                let inTree = event.window === outline.window && outline.visibleRect.contains(outline.convert(event.locationInWindow, from: nil))
                if (event.type == .mouseMoved && !inPopup && !inTree)
                    || (event.type == .scrollWheel && !inPopup)
                    || (event.type == .leftMouseDown && !inPopup)
                    || (event.type == .keyDown && event.keyCode == 53) {
                    // A shown popup takes Escape before any other meaning,
                    // such as cancelling a scan (D10 decision).
                    let consumed = event.type == .keyDown && event.keyCode == 53 && self.detailView != nil
                    self.dismissDetails()
                    if consumed { return nil }
                }
                return event
            }
        }
        init(_ owner: TreemapTree) { self.owner = owner }
        /// The three columns' cell identifiers, made once rather than per cell.
        private static let cellIdentifiers = Dictionary(uniqueKeysWithValues: ["name", "percent", "size"].map {
            ($0, NSUserInterfaceItemIdentifier("treemap.tree.cell.\($0)"))
        })
        private func item(_ id: NodeID) -> TreeOutlineItem {
            if let item = items[id] { return item }
            let item = TreeOutlineItem(id); items[id] = item; return item
        }
        private func loadingRow(_ id: NodeID) -> TreeOutlineItem {
            if let row = loadingRows[id] { return row }
            let row = TreeOutlineItem(id, loading: true); loadingRows[id] = row; return row
        }
        func update() {
            guard let outline else { return }
            if let metric = outline.tableColumns.first(where: { $0.identifier.rawValue == "size" }) {
                TreemapTree.updateHeading(owner.metricLabel, column: metric, values: TreemapTree.columnValues("size"))
            }
            if detailContext != owner.tree.state.context { dismissDetails() }
            updating = true
            defer { updating = false }
            // The headers show the shared sort, so the active header reverses on
            // its first press as on the other frontends.
            let sort = owner.tree.state.sort
            let key = sort.field == .name ? "name" : sort.field == .percentOfParent ? "percent" : "size"
            if outline.sortDescriptors.first.map({ $0.key != key || $0.ascending != sort.ascending }) ?? true {
                outline.sortDescriptors = [NSSortDescriptor(key: key, ascending: sort.ascending)]
            }
            if version != owner.tree.version {
                // Preserve identity for current materialized rows, but never retain
                // wrappers from discarded pages, older roots or scan revisions.
                items = items.filter { owner.tree.rows[$0.key] != nil }
                continuations = continuations.filter { owner.tree.more.contains($0.key) }
                loadingRows = loadingRows.filter { owner.tree.isLoading($0.key) }
                version = owner.tree.version
                outline.reloadData()
                // Expand only materialized rows, avoiding recursive export of a scan.
                var index = 0
                while index < outline.numberOfRows {
                    if let row = outline.item(atRow: index) as? TreeOutlineItem, !row.continuation {
                        if owner.tree.state.expanded.contains(row.node) { outline.expandItem(row) }
                        else { outline.collapseItem(row) }
                    }
                    index += 1
                }
            }
            if let selected = owner.selection, owner.tree.rows[selected] != nil {
                let row = outline.row(forItem: item(selected))
                if row >= 0 {
                    outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    if lastSelection != selected { outline.scrollRowToVisible(row); lastSelection = selected }
                } else { outline.deselectAll(nil) }
            } else { outline.deselectAll(nil); lastSelection = nil }
        }
        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let item = item as? TreeOutlineItem else {
                guard let root = owner.tree.state.context?.root else { return 0 }
                return owner.tree.rows[root] != nil || owner.tree.isLoading(root) ? 1 : 0
            }
            guard !item.continuation else { return 0 }
            return owner.tree.visibleChildren(of: item.node).count + (owner.tree.more.contains(item.node) ? 1 : 0)
                + (owner.tree.isLoading(item.node) ? 1 : 0)
        }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem parent: Any?) -> Any {
            guard let parent = parent as? TreeOutlineItem else {
                let root = owner.tree.state.context!.root
                return owner.tree.rows[root] != nil ? item(root) : loadingRow(root)
            }
            let children = owner.tree.visibleChildren(of: parent.node)
            if index < children.count { return item(children[index]) }
            if owner.tree.isLoading(parent.node) { return loadingRow(parent.node) }
            if let row = continuations[parent.node] { return row }
            let row = TreeOutlineItem(parent.node, continuation: true)
            continuations[parent.node] = row; return row
        }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let item = item as? TreeOutlineItem, !item.continuation else { return false }
            return owner.tree.rows[item.node]?.hasChildren == true
        }
        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let item = item as? TreeOutlineItem else { return nil }
            let key = tableColumn?.identifier.rawValue ?? "name"
            let identifier = Self.cellIdentifiers[key] ?? NSUserInterfaceItemIdentifier("treemap.tree.cell.\(key)")
            let cell: NSTableCellView
            if let reused = outlineView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView()
                cell.identifier = identifier
                let label = NSTextField(labelWithString: "")
                label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                label.lineBreakMode = .byTruncatingMiddle
                label.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(label)
                cell.textField = label
                // Let the row occupy its native height, while the text retains
                // its intrinsic height and shares the disclosure button's center.
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                    label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                    label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }
            guard let label = cell.textField else { return cell }
            label.setAccessibilityIdentifier(item.loading ? "treemap.tree.loading.\(item.node.rawValue).\(key)"
                : item.continuation ? "treemap.tree.more.\(item.node.rawValue).\(key)"
                : "treemap.tree.node.\(item.node.rawValue).\(key)")
            label.stringValue = ""
            label.toolTip = nil
            label.alignment = key == "name" ? .left : .right
            if item.continuation {
                label.stringValue = key == "name" ? workspaceText(item.loading ? "tree.loading" : "tree.next-page") : ""
            } else if let row = owner.tree.rows[item.node] {
                switch key {
                case "percent":
                    label.stringValue = row.fractionOfParent.map { $0.formatted(.percent.precision(.fractionLength(1))) }
                        ?? ProductText.render(ProductMessage(.tree_unavailable))
                    label.alignment = .right
                case "size":
                    label.stringValue = ByteText.format(row.record.aggregateBytes)
                    label.alignment = .right
                default: label.stringValue = row.displayName
                }
            }
            return cell
        }
        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !updating, let item = notification.userInfo?["NSObject"] as? TreeOutlineItem else { return }
            owner.tree.expand(item.node, true)
        }
        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard !updating, let item = notification.userInfo?["NSObject"] as? TreeOutlineItem else { return }
            owner.tree.expand(item.node, false)
        }
        func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating, let sort = outlineView.sortDescriptors.first else { return }
            owner.tree.sort(TreeSortDescriptor(sort.key == "name" ? .name : sort.key == "percent" ? .percentOfParent : .size,
                                                ascending: sort.ascending))
        }
        /// Keyboard and assistive selection: every change that is neither
        /// `update()`'s synchronization nor a tracked click.
        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let outline = outline as? TreeActionOutline, !outline.tracking,
                  let item = outline.item(atRow: outline.selectedRow) as? TreeOutlineItem else { return }
            if item.continuation { owner.tree.load(item.node, next: true) }
            else if owner.selection != item.node { owner.select(item.node) }
        }
        func menu(for index: Int) -> NSMenu? {
            guard let outline, let item = outline.item(atRow: index) as? TreeOutlineItem,
                  !item.continuation, let context = owner.tree.state.context,
                  let row = owner.tree.rows[item.node] else { return nil }
            let eligibility = ItemActionEligibility(node: item.node, kind: row.record.kind,
                synthetic: false, gathering: false)
            guard eligibility.inspect else { return nil }
            commitPendingGather(beforeClickOn: item.node)
            // A right-click or Control-click (M2) selects the row, never
            // clearing the selection, before its menu opens (D3 decision).
            owner.select(item.node)
            // As the charts' item menu (D4 decision): entries that cannot apply
            // are disabled, never hidden, and each entry selects its row first.
            let menu = NSMenu()
            menu.autoenablesItems = false
            func add(_ title: String, enabled: Bool = true, identifier: String? = nil,
                     _ action: @escaping (NodeID) -> Void) {
                let entry = TreeMenuAction(title: title) { [weak self] in
                    guard let self, self.owner.tree.state.context == context else { return }
                    self.owner.select(item.node)
                    action(item.node)
                }
                entry.isEnabled = enabled
                entry.identifier = identifier.map { NSUserInterfaceItemIdentifier($0) }
                menu.addItem(entry)
            }
            add(ProductText.render(ProductMessage(.navigation_open_view)),
                enabled: NavigationState.canOpenView(node: item.node, parent: row.record.parent,
                    kind: row.record.kind, focus: context.root, synthetic: false),
                identifier: "tree.menu.open-view", owner.open)
            add(ProductText.render(ProductMessage(.open_label)), owner.openInApplication)
            add(ProductText.render(ProductMessage(.inspection_quick_look)), owner.quickLook)
            add(ProductText.render(ProductMessage(.inspection_reveal_in_finder)), owner.reveal)
            menu.addItem(.separator())
            // The Gather entry is definitive, as on the
            // charts: a Gather click still pending on the row is cancelled
            // rather than toggling it again; one whose toggle ran while the
            // menu was open already gave the state the label named.
            let click = pendingGather?.node == item.node ? pendingGather?.work : nil
            add(GatherMenuEntry.title(gathered: owner.isGathered(item.node),
                                      inGatheredSubtree: owner.isInGatheredSubtree(item.node)),
                enabled: owner.canGather(item.node), identifier: "tree.menu.gather") { [weak self] node in
                guard let self else { return }
                if let click {
                    guard self.pendingGather?.work === click else { return }
                    self.cancelPendingGather(node)
                }
                _ = self.owner.gather(node)()
            }
            return menu
        }

        /// The click that began this multi-click loaded a page. Its later
        /// clicks may land on the page's new rows, so they neither select nor
        /// open: a double-click loads the page once (D13 decision).
        private var pagingClicks = false

        @objc func click() {
            // clickCount is defined only for mouse events.
            let multiClick = NSApp.currentEvent.map {
                ($0.type == .leftMouseDown || $0.type == .leftMouseUp) && $0.clickCount > 1
            } ?? false
            if !multiClick { pagingClicks = false }
            guard !pagingClicks else { update(); return }
            // A click on no row changes nothing, but AppKit's empty selection
            // has cleared the selected row's highlight: show it again.
            guard let outline, let item = outline.item(atRow: outline.clickedRow) as? TreeOutlineItem else { update(); return }
            commitPendingGather(beforeClickOn: item.node)
            if item.continuation { pagingClicks = true; owner.tree.load(item.node, next: true); return }
            let selected = owner.selection
            owner.select(item.node)
            // The press closed any details; the row the pointer stays over
            // shows its own again after the hover delay, not at once.
            showDetails(row: outline.clickedRow)
            // A Command-click is a Gather click, which keeps its row selected;
            // the native single-selection outline clears the selected row on
            // it instead, so the clicked row is selected again (D2 decision).
            if outline.selectedRow != outline.clickedRow {
                updating = true
                outline.selectRowIndexes(IndexSet(integer: outline.clickedRow), byExtendingSelection: false)
                updating = false
            }
            // Command, the macOS form of Ctrl, is the Gather modifier, as on
            // the charts (M1); a multi-click's later presses are the row's
            // double-click.
            let gathers = owner.gatherModeEnabled || NSApp.currentEvent?.modifierFlags.contains(.command) == true
            if !gathers, !multiClick, selected == item.node, NSApp.currentEvent?.type == .leftMouseUp {
                pendingDeselect.start { [weak self] in
                    guard let self, self.owner.selection == item.node else { return }
                    self.owner.deselect()
                }
            }
            if !multiClick, gathers {
                // A Gather click that adds its row gathers a gatherable, ungathered
                // selection with it, but never the latest Gather click's row,
                // whose own toggle may still be on its way; one that removes
                // its row keeps it selected.
                let companion = owner.isGathered(item.node) ? nil : selected.flatMap {
                    $0 != item.node && $0 != latestGatherClick.node && owner.canGather($0) && !owner.isGathered($0) ? $0 : nil
                }
                latestGatherClick.node = item.node
                requestGather(item.node, with: companion)
            }
        }
        @objc func activate() {
            guard !pagingClicks else { update(); return }
            guard let outline, let item = outline.item(atRow: outline.clickedRow) as? TreeOutlineItem, !item.continuation else { return }
            // A double-click opens with Gather input too and leaves the row's
            // gathered state unchanged.
            cancelPendingGather(item.node)
            owner.open(item.node)
        }

        /// The Gather click whose toggle waits out the double-click interval:
        /// it selects its row at once, and a double-click cancels the toggle
        /// to open instead (D1 decision, "Select now, toggle after").
        private var pendingGather: (node: NodeID, work: DispatchWorkItem)?
        let pendingDeselect = PendingDeselect()
        /// The latest pointer Gather click's row, which never joins a later
        /// one: the window's, which its charts share, else the tree's own.
        var latestGatherClick = LatestGatherClick()
        /// Watches the window for the mouse Back and Forward buttons while a
        /// Gather click is pending; either press cancels it, as on the charts.
        private var pendingGatherMonitor: Any?

        /// `companion`, the selection a click that adds `node` takes with it,
        /// is gathered first.
        func requestGather(_ node: NodeID, with companion: NodeID? = nil) {
            cancelPendingGather()
            guard owner.canGather(node) else { return }
            // Bound now, run after the double-click interval.
            let toggleCompanion = companion.map(owner.gather), toggle = owner.gather(node)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.cancelPendingGather()
                _ = toggleCompanion?()
                _ = toggle()
            }
            pendingGather = (node, work)
            pendingGatherMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
                if let self, event.window === self.outline?.window, event.isMouseHistoryButton {
                    self.cancelPendingGather()
                }
                return event
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
        }

        /// A click of either button on another row commits the pending Gather
        /// at once, as the charts do, so the newer click neither cancels it
        /// nor loses its selection when it fires.
        private func commitPendingGather(beforeClickOn node: NodeID) {
            guard let pendingGather, pendingGather.node != node else { return }
            pendingGather.work.perform()
            pendingGather.work.cancel() // Skips the scheduled run.
        }

        /// Cancels the pending Gather, or only `node`'s when given.
        func cancelPendingGather(_ node: NodeID? = nil) {
            if let pendingGather, node == nil || node == pendingGather.node {
                pendingGather.work.cancel()
                self.pendingGather = nil
            }
            if self.pendingGather == nil, let pendingGatherMonitor {
                NSEvent.removeMonitor(pendingGatherMonitor)
                self.pendingGatherMonitor = nil
            }
        }
    }
}

/// Each menu item retains its exact target; opening a menu never toggles selection.
private final class TreeMenuAction: NSMenuItem {
    private let performAction: () -> Void
    init(title: String, perform: @escaping () -> Void) {
        performAction = perform
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func run() { performAction() }
}

/// Literal native text formatting only; retained metrics and paths are shared results.
/// Tree and Treemap details (D14 decision): the name, the kind and size, then
/// the full path, or for a group the line saying it has no path.
enum TreemapTreeDetailText {
    static func synthetic(_ details: ChartItemDetails, metric: String, incomplete: Bool) -> String {
        let kind = ProductMessage(details.disclosureKey == "workspace.detail-type" ? .item_kind_fileTypeGroup : .item_kind_aggregate)
        var lines = [details.name, kindAndSize(ProductText.render(kind), bytes: details.bytes, metric: metric),
         workspaceText(details.disclosureKey)]
        if incomplete { lines.append(workspaceText("tree.incomplete")) }
        return lines.joined(separator: "\n")
    }
    static func make(_ details: TreeItemDetails, root: String, metric: String) -> String {
        var lines = [details.row.displayName,
            kindAndSize(ScanViewModel.kindText(details.row.record.kind), bytes: details.row.record.aggregateBytes, metric: metric),
            details.displayPath(root: root, separator: "/")]
        if details.row.record.completeness != .complete { lines.append(workspaceText("tree.incomplete")) }
        return lines.joined(separator: "\n")
    }
    private static func kindAndSize(_ kind: String, bytes: UInt64, metric: String) -> String {
        ProductText.render(ProductMessage(.list_join_bullet, arguments: ["first": kind,
            "second": ProductText.render(ProductMessage(.workspace_detail_size, arguments: [
                "metric": metric, "size": ByteText.format(bytes)]))]))
    }
}

/// Shared native text surface for tree and chart; product details arrive already resolved.
@MainActor
enum TreemapDetailSurface {
    static let claim = Notification.Name("diskit.treemap.details.claim")
    /// The details popup last shown; while it is in a window, Escape closes it
    /// before cancelling a scan (D10 decision).
    static weak var shown: NSView?
    /// The popup's width for `text`: its widest line, with the text view's
    /// insets and room for its scroller, at most `maximumWidth`; it takes its
    /// content's size, capped at its pane (M12).
    static func width(of text: String, maximumWidth: CGFloat) -> CGFloat {
        let storage = NSTextStorage(string: text, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)])
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                     height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(manager); manager.addTextContainer(container)
        manager.ensureLayout(for: container)
        return min(maximumWidth, ceil(manager.usedRect(for: container).width) + 32)
    }
    static func textView(text: String, width: CGFloat) -> (NSTextView, CGFloat) {
        let documentWidth = max(1, width - 16)
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: max(1, documentWidth - 16), height: 1_000_000))
        storage.addLayoutManager(manager); manager.addTextContainer(container)
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: 200),
            textContainer: container)
        // Detail text is immutable and the popup is dismissed when its host resizes.
        // Keep one measured document size: automatic NSTextView resizing can feed
        // back through the clip view/scroller and repeatedly reflow mixed-script text.
        textView.isVerticallyResizable = false; textView.isHorizontallyResizable = false
        textView.autoresizingMask = []
        textView.maxSize = NSSize(width: documentWidth, height: 1_000_000)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        textView.string = text
        textView.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        textView.textColor = .labelColor
        textView.backgroundColor = .controlBackgroundColor
        textView.isEditable = false; textView.isSelectable = true
        manager.ensureLayout(for: container)
        let textHeight = ceil(manager.usedRect(for: container).maxY) + 16
        textView.setFrameSize(NSSize(width: documentWidth, height: textHeight))
        return (textView, textHeight)
    }
}

@MainActor
final class TreemapChartDetails {
    weak var view: ItemInteractionNSView?
    var targets: [NodeID] = []
    var rect: (NodeID) -> CGRect? = { _ in nil }
    var focusRect: CGRect? { keyboardAnchor == nil ? nil : cursor.flatMap(rect) }
    var text: (NodeID) async -> String? = { _ in nil }
    var context = "" {
        didSet { if oldValue != context { dismiss(); cursor = nil } }
    }
    private(set) var popup: NSScrollView?
    private(set) var cursor: NodeID?
    /// The chart keys' current item: the selection while the map shows it,
    /// else the cursor (D11 decision).
    var current: NodeID? {
        view?.selection().flatMap { targets.contains($0) ? $0 : nil } ?? cursor
    }
    /// The pending details delivery.
    private var task: Task<Void, Never>?
    private var exitTask: Task<Void, Never>?
    private var node: NodeID?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var keyboardAnchor: NSPoint?

    init(view: ItemInteractionNSView) {
        self.view = view
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            // A shown popup takes Escape before any other meaning, such as
            // cancelling a scan (D10 decision), except that an open member
            // page closes first while the map has focus (D6 decision).
            let consumed = MainActor.assumeIsolated {
                if event.type == .keyDown, event.keyCode == 53, let view = self?.view,
                   event.window === view.window, view.window?.firstResponder === view,
                   event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                   view.escape() { return true }
                let shown = self?.popup != nil
                self?.event(event)
                return shown && event.type == .keyDown && event.keyCode == 53 && self?.popup == nil
            }
            return consumed ? nil : event
        }
        for name in [TreemapDetailSurface.claim, NSWindow.didResignKeyNotification, NSWindow.didResizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let source = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == TreemapDetailSurface.claim {
                        if source != ObjectIdentifier(self) { self.dismiss() }
                    } else if source == self.view?.window.map(ObjectIdentifier.init) { self.dismiss() }
                }
            })
        }
    }
    func dismantle() {
        dismiss()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }
    func dismiss() {
        task?.cancel(); task = nil
        exitTask?.cancel(); exitTask = nil
        popup?.removeFromSuperview(); popup = nil; node = nil; keyboardAnchor = nil
        view?.needsDisplay = true
    }
    func contains(_ event: NSEvent) -> Bool {
        guard let popup, event.window === popup.window else { return false }
        return popup.bounds.contains(popup.convert(event.locationInWindow, from: nil))
    }
    private func event(_ event: NSEvent) {
        guard let view, view.inputEnabled, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { dismiss(); return }
        if event.type == .keyDown {
            if event.keyCode == 53 || event.keyCode == 48 { dismiss() }
            return
        }
        if contains(event) { exitTask?.cancel(); exitTask = nil; return }
        let point = view.convert(event.locationInWindow, from: nil)
        let inside = event.window === view.window && view.bounds.contains(point)
        if event.type == .mouseMoved {
            if let anchor = keyboardAnchor, hypot(NSEvent.mouseLocation.x - anchor.x, NSEvent.mouseLocation.y - anchor.y) < 1 { return }
            if inside, let id = view.resolve(point) { show(id, at: point, keyboard: false) }
            else if exitTask == nil {
                exitTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    if !Task.isCancelled { self?.dismiss() }
                }
            }
        } else if !inside || event.type == .scrollWheel { dismiss() }
    }
    func show(_ id: NodeID, at point: CGPoint? = nil, keyboard: Bool) {
        guard view?.inputEnabled == true else { return }
        exitTask?.cancel(); exitTask = nil
        if keyboard { cursor = id }
        guard node != id else {
            keyboardAnchor = keyboard ? NSEvent.mouseLocation : nil
            view?.needsDisplay = true
            return
        }
        dismiss()
        NotificationCenter.default.post(name: TreemapDetailSurface.claim, object: self)
        node = id
        if keyboard { keyboardAnchor = NSEvent.mouseLocation }
        view?.needsDisplay = true
        task = Task { [weak self] in
            if !keyboard { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled, let self, let value = await text(id), !Task.isCancelled,
                  node == id, let view, view.window != nil else { return }
            guard view.bounds.width - 16 > 100, view.bounds.height > 90 else { return }
            let width = TreemapDetailSurface.width(of: value, maximumWidth: view.bounds.width - 16)
            let (textView, textHeight) = TreemapDetailSurface.textView(text: value, width: width)
            let target = rect(id)
            let anchor = point ?? target.map { CGPoint(x: $0.midX, y: $0.midY) }
                ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            let above = max(0, anchor.y - 12)
            let below = max(0, view.bounds.height - anchor.y - 12)
            let height = min(textHeight, max(above, below) - 8)
            let y = above > below ? anchor.y - height - 12 : anchor.y + 12
            let popup = NSScrollView(frame: NSRect(x: min(max(8, anchor.x - width / 2), view.bounds.width - width - 8),
                y: y, width: width, height: height))
            popup.hasVerticalScroller = true; popup.autohidesScrollers = true
            popup.borderType = .lineBorder; popup.drawsBackground = true
            popup.backgroundColor = .controlBackgroundColor; popup.documentView = textView
            popup.setAccessibilityIdentifier("treemap.chart.details")
            textView.setAccessibilityIdentifier("treemap.chart.details.text")
            view.addSubview(popup)
            self.popup = popup
            TreemapDetailSurface.shown = popup
        }
    }
    func key(_ event: NSEvent) -> Bool {
        // Modified arrows belong to native commands (including pane sizing),
        // not to the chart keys.
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let view, !targets.isEmpty else { return false }
        // The arrows, Home and End move and select (D11 decision).
        if let id = ChartMoveKeys.target(for: event, from: current, in: targets) {
            view.select(id); show(id, keyboard: true)
            return true
        }
        switch event.keyCode {
        // Return opens, as a double-click; the menu's Open Selection takes it
        // first while an item is selected. Space stays Quick Look, which the
        // window takes first (D11 decision, M4).
        case 36: view.activate(current ?? targets[0])
        case 53: dismiss()
        default: return false
        }
        return true
    }
}
