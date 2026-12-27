import AppKit
import DiskitLocalization
import DiskitProductCore
import DiskitScanner
import SwiftUI
import UniformTypeIdentifiers

/// A region-specific .lproj can omit shared keys; retain the catalog's English
/// fallback instead of displaying semantic identifiers in native controls.
func workspaceText(_ key: String) -> String {
    let value = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
    guard value == key, let path = Bundle.main.path(forResource: "en", ofType: "lproj"),
          let fallback = Bundle(path: path) else { return value }
    return fallback.localizedString(forKey: key, value: nil, table: nil)
}

/// Resolves shared semantic metadata through native catalog resources. Format the
/// catalog's count before substituting values so filenames/diagnostics remain literal.
enum ProductText {
    /// Shared printf string contracts use C `%s`, not Foundation `%@`.
    /// Interpret only string placeholders; never pass filesystem/display text to varargs.
    static func volumeCapacity(used: String, free: String) -> String {
        let key = ProductMessageKey.volume_capacity
        let template = render(ProductMessage(key))
        let values = [used, free]
        return substituteStrings(template, values: values)
            ?? substituteStrings(key.english, values: values)!
    }

    /// A `%s` template, such as `size.bytes`, with its string values in order.
    static func strings(_ key: ProductMessageKey, _ values: [String]) -> String {
        substituteStrings(render(ProductMessage(key)), values: values)
            ?? substituteStrings(key.english, values: values)!
    }

    /// Accept sequential or reordered `%n$s` arguments and escaped percent signs.
    /// Reject malformed translations and missing arguments so callers can use English.
    private static func substituteStrings(_ template: String, values: [String]) -> String? {
        var result = ""
        var index = template.startIndex
        var sequential = 0
        var referenced = Set<Int>()
        while index < template.endIndex {
            guard template[index] == "%" else {
                result.append(template[index])
                index = template.index(after: index)
                continue
            }
            index = template.index(after: index)
            guard index < template.endIndex else { return nil }
            if template[index] == "%" {
                result.append("%")
                index = template.index(after: index)
                continue
            }
            let start = index
            while index < template.endIndex, template[index].isASCII,
                  template[index].isNumber {
                index = template.index(after: index)
            }
            let argument: Int
            if start != index {
                guard let position = Int(template[start..<index]), position > 0,
                      index < template.endIndex, template[index] == "$" else { return nil }
                argument = position - 1
                index = template.index(after: index)
            } else {
                argument = sequential
                sequential += 1
            }
            guard index < template.endIndex, template[index] == "s",
                  values.indices.contains(argument) else { return nil }
            result += values[argument]
            referenced.insert(argument)
            index = template.index(after: index)
        }
        return referenced.count == values.count ? result : nil
    }

    /// The placeholders whose values are user text, which `render` isolates.
    private static let isolatedPlaceholders: Set<String> = ["name", "path", "root", "type"]

    static func render(_ message: ProductMessage, locale: Locale = .current) -> String {
        let key = message.key.rawValue
        var template = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
        if template == key, let path = Bundle.main.path(forResource: "en", ofType: "lproj"),
           let english = Bundle(path: path) {
            template = english.localizedString(forKey: key, value: nil, table: nil)
        }
        if template == key {
            template = message.count == 1 ? message.key.englishSingular : message.key.english
        }
        if let count = message.count {
            template = String(format: template, locale: locale, arguments: [count])
        }
        let values = message.arguments.merging(message.messages?.mapValues {
            render($0, locale: locale)
        } ?? [:]) { _, nested in nested }
        var result = ""
        var index = template.startIndex
        while index < template.endIndex {
            if template[index] == "{", let end = template[index...].firstIndex(of: "}"),
               case let name = String(template[template.index(after: index)..<end]),
               let value = values[name] {
                // A value of user text, {name} (a file, folder or volume name), {path}, {root} (a volume's root path) or {type} (a file
                // type, an extension), is isolated from the text around
                // it, so right-to-left text in it stays one run.
                result += isolatedPlaceholders.contains(name) && !value.isEmpty
                    ? AppText.isolatedFilesystemText(value) : value
                index = template.index(after: end)
            } else {
                result.append(template[index])
                index = template.index(after: index)
            }
        }
        return result
    }
}

/// Executes the shared FileTypeState requests; no native query acceptance policy.
@MainActor
final class TreemapTypesModel: ObservableObject {
    @Published private(set) var state = FileTypeState() {
        didSet { typeColors = nil; selectedMembersCache = nil; summaryRowsCache = nil }
    }
    var didChange: (() -> Void)?
    @Published private(set) var graph: FileTypeGraphPage? {
        didSet { renderedItems = nil; nodeIndex = nil; selectedMembersCache = nil; didChange?() }
    }
    private(set) var sunburstSegments: [SunburstSegment] = []
    /// `items` as rendered for one graph and locale. A new graph
    /// empties it, and `items` renders again in another locale. The index's
    /// completeness `items` reads changes only with a new graph.
    private var renderedItems: (locale: Locale, items: [VisualizationItem])?
    /// Each graph node's position by ID, the first node of an ID, built when
    /// first asked for and emptied by a new graph.
    private var nodeIndex: [UInt32: Int]?
    /// `selectedMembers` of one selection, emptied by any change of the graph
    /// or of `state`, which holds the index it reads.
    private var selectedMembersCache: (selection: NodeID, members: Set<NodeID>)?
    /// Each histogram type's swatch colour, the first row of a type giving its
    /// family, built when first asked for and emptied by any change of `state`.
    private var typeColors: [String: Color]?
    /// The type pane's rows for the histogram, built when first asked for and
    /// emptied by any change of `state`.
    private var summaryRowsCache: [WorkspaceTypeRow]?
    /// `SunburstLayout.make`'s item lookup, held across layouts and emptied
    /// after each.
    private var sunburstOriginals: [NodeID: VisualizationItem] = [:]
    private var scanComplete = false
    private var projection: VisualizationProjectionPage?
    /// The file-type scope of `projection`'s own scan, root and revision:
    /// its represented nodes are made once per projection and held with it,
    /// for every synchronization that repeats them.
    private var projectionScope: FileTypeScope?
    /// What the graph reads while grouping is on and an index is held: the
    /// index, named by its scan, root and revision, and the selected type and
    /// page.
    private struct GraphInputs: Equatable {
        let scan: ScanID, root: NodeID, revision: Revision, type: String, page: Int
    }
    /// The graph inputs and locale the graph and its Sunburst segments were
    /// last made for. They follow those inputs, and the segments the locale
    /// too, so neither a new projection nor an emphasis or a phase
    /// change makes them again.
    private var graphSource: (inputs: GraphInputs?, locale: Locale)?
    @Published private(set) var regions: [NodeID: TreemapTypeRegion] = [:]
    private let service: ScanService
    /// The query on its way; the app tests read it.
    private(set) var task: Task<Void, Never>?
    init(service: ScanService) { self.service = service }

    func reset() {
        task?.cancel(); task = nil
        state.reset(); state.setWorkspaceEnabled(false)
        projection = nil; regions = [:]; sunburstSegments = []; scanComplete = false
        // No graph to drop changes nothing the coverage query reads.
        if graph != nil { graph = nil }
        graphSource = nil; projectionScope = nil
    }

    func updateProjection(_ projection: VisualizationProjectionPage) {
        // A publication repeats its revision's projection: the scanner
        // advances the revision with every change of the tree, so the same
        // scan, revision and focus change nothing.
        if let current = self.projection, current.scan == projection.scan,
           current.revision == projection.revision, current.focusedNode == projection.focusedNode { return }
        self.projection = projection
        projectionScope = nil
        updateRegions()
    }

    func emphasize(_ type: String?, generation: UInt64? = nil) {
        guard state.emphasizedType != type else { return }
        let version = state.version
        state.emphasize(type: type, generation: generation ?? state.generation)
        // A refused emphasis leaves the regions as they are.
        if state.version != version { updateRegions() }
    }

    /// Clear a failed query so the next synchronization runs it again.
    func retry() { state.retry() }

    func setGrouping(_ enabled: Bool, generation: UInt64? = nil) {
        guard state.enabled != enabled else { return }
        state.setEnabled(enabled, generation: generation)
        guard let scope = state.scope else { return }
        synchronize(scan: scope.scan, root: scope.root, revision: scope.revision,
            complete: scanComplete)
    }

    func selectGroup(_ type: String, page: Int = 0, generation: UInt64? = nil) {
        guard state.selectedType != type || state.page != page else { return }
        let version = state.version
        state.select(type: type, page: page, generation: generation)
        // A refused page, or one past the last that is the page shown,
        // leaves the graph and regions as they are.
        if state.version != version { updateRegions() }
    }

    func selectedMembers(_ selection: NodeID) -> Set<NodeID> {
        guard let graph, let index = state.index else { return [] }
        if let selectedMembersCache, selectedMembersCache.selection == selection { return selectedMembersCache.members }
        let members = graph.selectedMembers(selection, index: index)
        selectedMembersCache = (selection, members)
        return members
    }

    /// The grouped chart's items, rendered once per graph and locale, not on
    /// each of a panel body's reads.
    var items: [VisualizationItem] {
        let locale = Locale.current
        if let renderedItems, renderedItems.locale == locale { return renderedItems.items }
        guard let graph else { return [] }
        let messages = Dictionary(uniqueKeysWithValues: graph.nodes.compactMap { node in
            node.nameMessage.map { (node.id, ProductText.render($0, locale: locale)) }
        })
        let items = graph.visualization.map { item in
            let name = messages[item.id.rawValue] ?? item.node.name
            return VisualizationItem(node: PresentedNode(id: item.id, parent: item.parent,
                name: name, kind: item.node.kind, bytes: item.weight, depth: item.node.depth,
                incomplete: state.index?.incomplete ?? false, hasHiddenDescendants: false,
                hiddenDescendantDepth: 0, relativeParentPath: ""), branch: item.branch, ancestry: item.ancestry)
        }
        renderedItems = (locale, items)
        return items
    }

    /// The graph's first node with this ID, found through an index built once
    /// per graph rather than by a search per call.
    func graphNode(_ id: UInt32) -> FileTypeGraphNode? {
        guard let graph else { return nil }
        if nodeIndex == nil {
            nodeIndex = Dictionary(graph.nodes.indices.lazy.map { (graph.nodes[$0].id, $0) },
                uniquingKeysWith: { first, _ in first })
        }
        return nodeIndex?[id].map { graph.nodes[$0] }
    }

    /// Found through `graphNode`'s index, not by a search per call.
    func member(_ id: NodeID) -> PresentedNode? {
        guard let member = graphNode(id.rawValue)?.member else { return nil }
        return PresentedNode(id: member.id, parent: member.parent, name: member.name,
            kind: .regularFile, bytes: member.bytes, depth: 0, incomplete: member.incomplete,
            hasHiddenDescendants: false, hiddenDescendantDepth: 0, relativeParentPath: member.relativeParentPath)
    }

    /// The retained diagnostic of an accepted failure, as the panes show it.
    var failure: String? {
        state.phase == .failed ? state.error.map { ProductText.render($0) } : nil
    }

    /// The type pane's table rows, one per type of the histogram's summary.
    var summaryRows: [WorkspaceTypeRow] {
        if let summaryRowsCache { return summaryRowsCache }
        let rows = (state.histogram?.summary?.rows ?? []).map { WorkspaceTypeRow(value: $0) }
        summaryRowsCache = rows
        return rows
    }

    func color(_ type: String) -> Color {
        if typeColors == nil {
            let rows = state.histogram?.rows ?? []
            typeColors = Dictionary(rows.indices.lazy.map {
                (rows[$0].type, TreemapHierarchyPalette.color(family: $0, depth: 1))
            }, uniquingKeysWith: { first, _ in first })
        }
        return typeColors?[type] ?? TreemapHierarchyPalette.color(family: 0, depth: 1)
    }

    private func updateRegions() {
        let inputs = state.enabled ? state.index.map { GraphInputs(scan: $0.scan, root: $0.root,
            revision: $0.revision, type: state.selectedType, page: state.page) } : nil
        let source = (inputs: inputs, locale: Locale.current)
        if graphSource?.inputs != source.inputs { graph = state.graph }
        if graphSource?.inputs != source.inputs || graphSource?.locale != source.locale {
            sunburstSegments = SunburstLayout.make(items: items, originals: &sunburstOriginals)
        }
        graphSource = source
        if let graph, let histogram = state.histogram {
            regions = Dictionary(uniqueKeysWithValues: TreemapTypeRegion.grouped(graph,
                histogram: histogram, type: state.emphasizedType).lazy.map { ($0.id, $0) })
            return
        }
        // No regions before or after sends nothing.
        guard let projection, let histogram = state.histogram else { if !regions.isEmpty { regions = [:] }; return }
        regions = Dictionary(uniqueKeysWithValues: TreemapTypeRegion.hierarchy(
            projection, histogram: histogram, type: state.emphasizedType).lazy.map { ($0.id, $0) })
    }

    func synchronize(scan: ScanID, root: NodeID, revision: Revision, complete: Bool) {
        scanComplete = complete
        // `@Published` sends a change for each mutating call, even one that
        // changes nothing, as these mostly don't on a publication, and
        // `state`'s `didSet` empties three caches: change a copy and store it
        // only when its version advanced.
        var next = state
        next.setWorkspaceEnabled(true)
        let scope: FileTypeScope
        if let projection, projection.scan == scan, projection.focusedNode == root, projection.revision == revision {
            if let held = projectionScope, held.requiresIndex == next.enabled {
                scope = held
            } else {
                // Another index need keeps the projection's nodes.
                let represented: [NodeID]
                if let held = projectionScope { represented = held.representedNodes } else {
                    represented = projection.items.compactMap { $0.record?.id }
                }
                scope = FileTypeScope(scan: scan, root: root, revision: revision,
                    representedNodes: represented, requiresIndex: next.enabled)
                projectionScope = scope
            }
        } else {
            scope = FileTypeScope(scan: scan, root: root, revision: revision, representedNodes: [],
                requiresIndex: next.enabled)
        }
        next.synchronize(scope, scanState: complete ? .completed : .active)
        let request = next.takeRequest()
        guard next.version != state.version else { return }
        state = next
        updateRegions()
        // The changed state takes no reply to the query on its way, also
        // when it asks nothing again.
        task?.cancel(); task = nil
        guard let request else { return }
        task = Task { [weak self, service] in
            do {
                let histogram = try await service.fileTypeHistogram(FileTypeQuery(scan: scan, root: root, representedNodes: request.scope.representedNodes))
                guard let self, !Task.isCancelled else { return }
                let index = request.scope.requiresIndex
                    ? try await service.fileTypeIndex(scan: scan, root: root) : nil
                // A reply the state no longer takes changes nothing.
                guard !Task.isCancelled, state.accepts(request) else { return }
                state.complete(request, histogram: histogram, index: index)
                updateRegions()
            } catch {
                guard let self, !Task.isCancelled, state.accepts(request) else { return }
                state.fail(request, message: ProductMessage(.file_type_failed_detail,
                    messages: ["detail": ProductMessage(error: error)]))
            }
        }
    }
}

/// Native metadata only; a bounded cache never opens files or requests thumbnails.
@MainActor
final class WorkspaceTypeIcons {
    static let shared = WorkspaceTypeIcons()
    static let capacity = 256
    private var cache: [String: NSImage] = [:]
    private var insertionOrder: [String] = []
    private let load: (String) -> NSImage

    init(load: @escaping (String) -> NSImage = { key in
        NSWorkspace.shared.icon(for: UTType(filenameExtension: key) ?? .data)
    }) {
        self.load = load
    }

    func icon(_ key: String) -> NSImage {
        if let image = cache[key] { return image }
        let image = load(key)
        // Explicit FIFO eviction bounds retained keys/images across scans. Hits
        // do not add bookkeeping entries; NSCache's count limit is advisory.
        if insertionOrder.count == Self.capacity {
            cache.removeValue(forKey: insertionOrder.removeFirst())
        }
        insertionOrder.append(key)
        cache[key] = image
        return image
    }
    func description(_ key: String) -> String {
        UTType(filenameExtension: key)?.localizedDescription ?? key
    }
}

/// SwiftUI tables retain native horizontal scrolling when translated headings
/// require more room than the pane. Include cell margins and sort-indicator room.
@MainActor
enum NativeTableHeading {
    /// The header cell's font attributes, built once from one cell rather
    /// than from a new cell and a new dictionary per call.
    private static let attributes: [NSAttributedString.Key: Any] = [
        .font: NSTableHeaderCell().font ?? NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)]
    /// AppKit draws the sorted column's heading in that font's Semibold, so a
    /// column that sorts is measured in it, the weight its heading takes once
    /// sorted.
    private static let sortedAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(
        ofSize: (attributes[.font] as? NSFont)?.pointSize ?? NSFont.smallSystemFontSize, weight: .semibold)]

    /// Each title's measured width, kept by title: the font is the one
    /// above, so a title's width never changes, and a body measures its
    /// headings again only for a title not measured before.
    private static var measuredWidths: [String: CGFloat] = [:]
    private static var measuredSortedWidths: [String: CGFloat] = [:]

    /// The cells' font: the body's, with the monospaced digits the numeric
    /// columns use.
    private static let valueAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)]
    private static var measuredValues: [String: CGFloat] = [:]

    /// A column's minimum: its heading whole, sorted too where it `sorts`,
    /// and its widest value whole (M12). The same margin stands for the cell's.
    static func minimumWidth(_ title: String, values: [String] = [], sorts: Bool = false) -> CGFloat {
        let heading: CGFloat
        if let width = sorts ? measuredSortedWidths[title] : measuredWidths[title] { heading = width }
        else {
            heading = ceil((title as NSString).size(withAttributes: sorts ? sortedAttributes : attributes).width) + 32
            if sorts { measuredSortedWidths[title] = heading } else { measuredWidths[title] = heading }
        }
        return values.reduce(heading) { widest, value in
            if let width = measuredValues[value] { return max(widest, width) }
            let width = ceil((value as NSString).size(withAttributes: valueAttributes).width) + 32
            measuredValues[value] = width
            return max(widest, width)
        }
    }
}

/// What a native table needs to keep its columns between its sides and one
/// row in view (M12).
@MainActor
enum TableNeed {
    static func typeColumns(type: String, percentage: String, metric: String, files: String,
                            largestCount: UInt64) -> (type: CGFloat, percentage: CGFloat, metric: CGFloat,
                                                     files: CGFloat) {
        let type = NativeTableHeading.minimumWidth(type)
        let percentage = NativeTableHeading.minimumWidth(percentage, values: [FileTypeText.percentage(1, total: 1)])
        let metric = NativeTableHeading.minimumWidth(metric, values: ByteText.cachedWidthSamples())
        let files = NativeTableHeading.minimumWidth(files, values: [largestCount.formatted()])
        return (type, percentage, metric, files)
    }
}

extension View {
    /// A SwiftUI Table at least as large as the native table AppKit draws for
    /// it needs: its columns side by side at their minimums, and its heading
    /// and first row in view (M12). The need is read a run-loop turn
    /// after the table appears; `kept`, where given, holds it beyond this
    /// view, so a table made again starts with the need last read, not none.
    func keepsTableNeed(_ kept: Binding<CGSize>? = nil) -> some View { modifier(TableNeedFrame(kept: kept)) }
}

private struct TableNeedFrame: ViewModifier {
    let kept: Binding<CGSize>?
    @State private var own = CGSize.zero
    func body(content: Content) -> some View {
        let need = kept ?? $own
        content
            .frame(minWidth: need.wrappedValue.width, minHeight: need.wrappedValue.height)
            .background(TableNeedReader(need: need))
    }
}

/// Reads what the native table of the SwiftUI Table it lies behind needs, as
/// AppKit draws that table: its columns at their minimum widths with the
/// table's own insets and column spacing and room for its vertical scroller,
/// and its heading over its first row.
private struct TableNeedReader: NSViewRepresentable {
    @Binding var need: CGSize
    func makeNSView(context: Context) -> ReaderView { ReaderView() }
    func updateNSView(_ view: ReaderView, context: Context) {
        let need = $need
        view.report = { if need.wrappedValue != $0 { need.wrappedValue = $0 } }
        view.measureSoon()
    }

    final class ReaderView: NSView {
        var report: (CGSize) -> Void = { _ in }
        private weak var table: NSTableView?
        private var scheduled = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            measureSoon()
        }

        /// On the run loop's next turn, once AppKit has laid out the table,
        /// whose rows take their heights as they load.
        func measureSoon() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.scheduled = false
                self?.measure()
            }
        }

        @objc private func tableChanged(_ notification: Notification) { measureSoon() }

        private func measure() {
            guard let table = findTable(), let scroll = table.enclosingScrollView else { return }
            let shown = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
            guard !shown.isEmpty else { return }
            // The columns as drawn, with their spacing, and the table's own
            // inset on each side of them.
            let drawn = shown.reduce(CGRect.null) { $0.union(table.rect(ofColumn: $1)) }
            let inset = max(0, min(drawn.minX, table.bounds.width - drawn.maxX))
            let beyondMinimum = shown.reduce(CGFloat(0)) {
                $0 + table.tableColumns[$1].width - table.tableColumns[$1].minWidth
            }
            let row = table.numberOfRows > 0 ? table.rect(ofRow: 0).maxY : table.rowHeight + table.intercellSpacing.height
            let content = CGSize(width: drawn.width + 2 * inset - beyondMinimum,
                                 height: (table.headerView?.frame.height ?? 0) + row)
            let scroller = scroll.verticalScroller
            let frame = NSScrollView.frameSize(forContentSize: content, horizontalScrollerClass: nil,
                verticalScrollerClass: scroller.map { type(of: $0) } ?? NSScroller.self,
                borderType: scroll.borderType, controlSize: scroller?.controlSize ?? .regular,
                scrollerStyle: scroll.scrollerStyle)
            report(CGSize(width: ceil(frame.width), height: ceil(frame.height)))
        }

        /// The table whose scroll view lies within this view, found once among
        /// the views around it and measured again whenever its frame or the
        /// scroller style changes.
        private func findTable() -> NSTableView? {
            if let table, covers(table) { return table }
            var ancestor = superview
            while let view = ancestor {
                if let found = search(view) {
                    NotificationCenter.default.removeObserver(self)
                    found.postsFrameChangedNotifications = true
                    NotificationCenter.default.addObserver(self, selector: #selector(tableChanged(_:)),
                        name: NSView.frameDidChangeNotification, object: found)
                    NotificationCenter.default.addObserver(self, selector: #selector(tableChanged(_:)),
                        name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
                    table = found
                    return found
                }
                ancestor = view.superview
            }
            return nil
        }

        private func search(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, covers(table) { return table }
            for subview in view.subviews { if let table = search(subview) { return table } }
            return nil
        }

        private func covers(_ table: NSTableView) -> Bool {
            guard let window, table.window === window, let scroll = table.enclosingScrollView else { return false }
            let frame = scroll.convert(scroll.bounds, to: nil)
            return convert(bounds, to: nil).contains(CGPoint(x: frame.midX, y: frame.midY))
        }
    }
}

struct WorkspaceTypeRow: Identifiable {
    let value: FileTypeTotal
    var id: String { value.type }
    var type: String { value.type }
    var bytes: UInt64 { value.bytes }
    var count: UInt64 { value.count }
}

struct TreemapTypesPane: View {
    @ObservedObject var model: TreemapTypesModel
    let metric: String
    let retry: () -> Void
    /// Where the table's need is kept beyond this pane, if anywhere (`keepsTableNeed`).
    var tableNeed: Binding<CGSize>? = nil
    var body: some View {
        let generation = model.state.generation
        VStack(alignment: .leading, spacing: 6) {
            let title = Text(ProductText.render(ProductMessage(.workspace_types_title))).font(.headline)
            let clear = Button { model.emphasize(nil) } label: {
                Text(workspaceText("workspace.clear-emphasis"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(model.state.emphasizedType == nil)
            .accessibilityIdentifier("treemap.types.clear")
            ViewThatFits(in: .horizontal) {
                HStack {
                    title.fixedSize()
                    Spacer()
                    clear.fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    title
                    clear
                }
            }.padding(.horizontal, 10)
            if let histogram = model.state.histogram {
                // Each heading rendered once per body, for its column and its width.
                let typeTitle = ProductText.render(ProductMessage(.file_type_column_type))
                let percentageTitle = ProductText.render(ProductMessage(.file_type_column_percentage))
                let filesTitle = ProductText.render(ProductMessage(.file_type_files))
                let widths = TableNeed.typeColumns(type: typeTitle, percentage: percentageTitle, metric: metric,
                    files: filesTitle, largestCount: model.summaryRows.lazy.map(\.count).max() ?? 0)
                // The model's rows for this histogram, made once per state, not per body.
                Table(model.summaryRows,
                      selection: Binding(get: { model.state.emphasizedType }, set: { type in
                          // AppKit can normalize a Table selection during hosting updates.
                          DispatchQueue.main.async { model.emphasize(type, generation: generation) }
                      })) {
                    TableColumn(typeTitle) { row in
                        HStack(spacing: 5) {
                            Rectangle().fill(model.color(row.type)).frame(width: 10, height: 10)
                                .accessibilityHidden(true)
                            Image(nsImage: WorkspaceTypeIcons.shared.icon(row.type))
                                .resizable().frame(width: 16, height: 16).accessibilityHidden(true)
                            Text(row.type.isEmpty ? ProductText.render(ProductMessage(.file_type_no_extension)) : row.type)
                                .lineLimit(1)
                        }.help(WorkspaceTypeIcons.shared.description(row.type))
                            .accessibilityIdentifier("treemap.type.\(row.type)")
                            .accessibilityCustomContent(Text(metric), Text(ByteText.exact(row.bytes)))

                    }.width(min: widths.type, ideal: widths.type)
                    TableColumn(percentageTitle) { row in
                        Text(FileTypeText.percentage(row.bytes, total: histogram.totalAllocatedBytes)).monospacedDigit()
                    }.width(min: widths.percentage, ideal: widths.percentage)
                    TableColumn(metric) { row in Text(ByteText.format(row.bytes)).monospacedDigit() }
                        .width(min: widths.metric, ideal: widths.metric)
                    TableColumn(filesTitle) { row in Text(row.count.formatted()).monospacedDigit() }
                        .width(min: widths.files, ideal: widths.files)
                }
                // The table's columns side by side at their minimums, where
                // they start, and one row under its heading (M12).
                .keepsTableNeed(tableNeed)
                if model.state.emphasizedType != nil {
                    Text(workspaceText("workspace.type-legend")).font(.caption2).padding(.horizontal, 10)
                }
                Text(workspaceText("treemap.types.scope")).font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 10)
            } else if let failure = model.failure {
                WorkspaceFailureNotice(title: ProductText.render(ProductMessage(.file_type_unavailable_title)),
                    lines: [failure], retry: retry, identifier: "treemap.types.failure")
                    .padding(10)
                Spacer()
            } else {
                Text(ProductText.render(ProductMessage(.file_type_waiting_description)))
                    .foregroundStyle(.secondary).padding(10)
                Spacer()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("treemap.types")
    }
}

/// A workspace query failure: its retained diagnostic and a way to run it again.
struct WorkspaceFailureNotice: View {
    let title: String
    let lines: [String]
    let retry: () -> Void
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "exclamationmark.triangle").font(.headline)
            ForEach(lines, id: \.self) { line in
                Text(line).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button(ProductText.render(ProductMessage(.workspace_retry)), action: retry)
                .accessibilityIdentifier("\(identifier).retry")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// Menu shortcuts must work across the workspace's separate NSHostingViews.
/// Scope native key translation to this workspace's window and reuse menu actions.
struct WorkspaceResizeKeys: NSViewRepresentable {
    let command: (UInt16) -> Void
    func makeNSView(context: Context) -> KeyView { KeyView(command: command) }
    func updateNSView(_ view: KeyView, context: Context) { view.command = command }
    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.stop() }

    final class KeyView: NSView {
        var command: (UInt16) -> Void
        private var monitor: Any?
        init(command: @escaping (UInt16) -> Void) {
            self.command = command
            super.init(frame: .zero)
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      !self.isHiddenOrHasHiddenAncestor,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.control, .option],
                      (123...126).contains(event.keyCode) else { return event }
                self.command(event.keyCode)
                return nil
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// Native pane geometry only. Ratios persist independently of scan/product state.
/// Each pane keeps its own minimum, which the owner measures and passes in;
/// the owner also states the split's minimum, since a split view does not
/// take its panes' minimums itself (M12).
struct WorkspaceSplit<First: View, Second: View>: NSViewRepresentable {
    let vertical: Bool
    @Binding var fraction: Double
    let first: First
    let second: Second
    /// The length along the split each pane keeps, whatever the fraction.
    let firstMinimum: CGFloat
    let secondMinimum: CGFloat
    init(vertical: Bool, fraction: Binding<Double>, firstMinimum: CGFloat = 0, secondMinimum: CGFloat = 0,
         @ViewBuilder first: () -> First, @ViewBuilder second: () -> Second) {
        self.vertical = vertical; _fraction = fraction
        self.firstMinimum = firstMinimum; self.secondMinimum = secondMinimum
        self.first = first(); self.second = second()
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSplitView {
        let split = NSSplitView()
        split.isVertical = vertical; split.dividerStyle = .thin
        let firstHost = NSHostingView(rootView: Pane(content: first, dynamicTypeSize: context.environment.dynamicTypeSize))
        let secondHost = NSHostingView(rootView: Pane(content: second, dynamicTypeSize: context.environment.dynamicTypeSize))
        firstHost.sizingOptions = []; secondHost.sizingOptions = []
        // AppKit's split view lays its panes out left to right in either text
        // direction, so right to left the first (leading) pane goes last, on
        // the right, where HSplitView puts its first pane.
        // simplified: the order is set when the split is made; a direction
        // changed while it shows applies once SwiftUI makes it again. The
        // app's direction follows its launch language.
        let mirrored = vertical && context.environment.layoutDirection == .rightToLeft
        for host in mirrored ? [secondHost, firstHost] as [NSView] : [firstHost, secondHost] {
            split.addArrangedSubview(host)
        }
        split.delegate = context.coordinator
        context.coordinator.first = firstHost; context.coordinator.second = secondHost
        context.coordinator.mirrored = mirrored
        return split
    }
    func updateNSView(_ split: NSSplitView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        // A hosted pane does not inherit the split's environment; the text
        // size reaches it here.
        let size = context.environment.dynamicTypeSize
        coordinator.first?.rootView = Pane(content: first, dynamicTypeSize: size)
        coordinator.second?.rootView = Pane(content: second, dynamicTypeSize: size)
        coordinator.position(split)
    }

    struct Pane<Content: View>: View {
        let content: Content
        let dynamicTypeSize: DynamicTypeSize
        var body: some View { content.dynamicTypeSize(dynamicTypeSize) }
    }

    @MainActor final class Coordinator: NSObject, NSSplitViewDelegate {
        var parent: WorkspaceSplit
        var first: NSHostingView<Pane<First>>?
        var second: NSHostingView<Pane<Second>>?
        /// Whether the first pane is the right one, last in the split (right to left).
        var mirrored = false
        var positioning = false
        init(_ parent: WorkspaceSplit) { self.parent = parent }
        /// The first pane's length for `available`: the fraction's, within
        /// 20% to 80%, and then within both panes' minimums.
        func firstLength(available: CGFloat) -> CGFloat {
            let wanted = min(available * min(0.8, max(0.2, parent.fraction)), available - parent.secondMinimum)
            return max(parent.firstMinimum, wanted)
        }
        func position(_ split: NSSplitView) {
            let length = parent.vertical ? split.bounds.width : split.bounds.height
            guard length > 0 else { return }
            positioning = true
            let available = max(0, length - split.dividerThickness)
            // Whole points: a fractional pane origin (789.15 pt) reached
            // accessibility as 999.1500244 for the Gather pane and
            // 999.1500000000001 for its heading.
            let firstLength = firstLength(available: available).rounded()
            if split.arrangedSubviews.count == 2 {
                let frames = split.arrangedSubviews.map(\.frame)
                if parent.vertical {
                    // The left pane's width: the second pane's where the first is on the right.
                    let left = mirrored ? available - firstLength : firstLength
                    split.arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: left, height: split.bounds.height)
                    split.arrangedSubviews[1].frame = NSRect(x: left + split.dividerThickness, y: 0,
                        width: available - left, height: split.bounds.height)
                } else {
                    split.arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: split.bounds.width, height: firstLength)
                    split.arrangedSubviews[1].frame = NSRect(x: 0, y: firstLength + split.dividerThickness,
                        width: split.bounds.width, height: available - firstLength)
                }
                // The split view draws its divider where its layout last put
                // it, so panes moved here, as when a minimum arrives, lay it
                // out again: it stayed as a line through File Types.
                if split.arrangedSubviews.map(\.frame) != frames { split.needsLayout = true }
            }
            positioning = false
        }
        func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
            position(splitView)
        }
        /// The divider's range, as the first pane's length.
        func firstRange(_ split: NSSplitView) -> (min: CGFloat, max: CGFloat) {
            let length = parent.vertical ? split.bounds.width : split.bounds.height
            return (max(length * 0.2, parent.firstMinimum),
                    max(parent.firstMinimum, length * 0.2,
                        min(length * 0.8, length - split.dividerThickness - parent.secondMinimum)))
        }
        // The divider's coordinate is the left pane's length: mirrored, the second pane's.
        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            mirrored ? splitView.bounds.width - splitView.dividerThickness - firstRange(splitView).max
                : firstRange(splitView).min
        }
        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            mirrored ? splitView.bounds.width - splitView.dividerThickness - firstRange(splitView).min
                : firstRange(splitView).max
        }
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard !positioning, let split = notification.object as? NSSplitView, let first else { return }
            let length = (parent.vertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
            guard length > 0 else { return }
            let value = (parent.vertical ? first.frame.width : first.frame.height) / length
            // Do not publish a SwiftUI preference while AppKit is laying out hosts.
            let binding = parent.$fraction
            DispatchQueue.main.async { binding.wrappedValue = min(0.8, max(0.2, value)) }
        }
    }
}

struct TreemapGroupingControls: View {
    @ObservedObject var types: TreemapTypesModel
    var identifierPrefix = "treemap"
    let retry: () -> Void
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                groupingMode
                memberControls
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    groupingMode
                    Spacer(minLength: 0)
                }
                HStack {
                    memberControls
                    Spacer(minLength: 0)
                }
            }
        }.padding(.horizontal, 18).padding(.top, 8)
    }

    @ViewBuilder
    private var groupingMode: some View {
        ViewThatFits(in: .horizontal) {
            HStack { groupingLabel; groupingPicker }
            VStack(alignment: .leading, spacing: 6) { groupingLabel; groupingPicker }
        }
    }

    private var groupingLabel: some View {
        Text(workspaceText("graph.grouping"))
            .fixedSize()
            .accessibilityIdentifier("\(identifierPrefix).group.label")
    }

    private var groupingPicker: some View {
        let generation = types.state.generation
        return Picker(workspaceText("graph.grouping"), selection: Binding(
                get: { types.state.enabled }, set: { enabled in
                    DispatchQueue.main.async { types.setGrouping(enabled, generation: generation) }
                })) {
                Text(ProductText.render(ProductMessage(.treemap_colors_hierarchy))).tag(false).accessibilityIdentifier("\(identifierPrefix).group.hierarchy")
                Text(ProductText.render(ProductMessage(.graph_grouping_file_type))).tag(true).accessibilityIdentifier("\(identifierPrefix).group.file-type")
            }.pickerStyle(.segmented).labelsHidden()
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("\(identifierPrefix).group.mode")
    }

    @ViewBuilder
    private var memberControls: some View {
        let generation = types.state.generation
        if types.graph != nil {
            let title = ProductText.render(ProductMessage(.graph_grouping_file_type))
            let picker = LabeledContent(title) {
                FileTypeGroupPicker(histogram: types.state.histogram, selection: types.state.selectedType,
                    allTitle: workspaceText("graph.all-types"), title: title, identifierPrefix: identifierPrefix) { type in
                    DispatchQueue.main.async { types.selectGroup(type, generation: generation) }
                }
                // SwiftUI's element for the hosted pop-up carries no AppKit identifier.
                .accessibilityIdentifier("\(identifierPrefix).group.type")
            }
            ViewThatFits(in: .horizontal) {
                HStack { picker; memberPaging }
                VStack(alignment: .leading, spacing: 6) { picker; memberPaging }
            }
        } else if types.state.enabled, let failure = types.failure {
            Text(failure).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(identifierPrefix).group.failure")
            Button(ProductText.render(ProductMessage(.workspace_retry)), action: retry)
                .accessibilityIdentifier("\(identifierPrefix).group.retry")
        } else if types.state.enabled {
            Text(workspaceText(types.state.phase == .unavailable ? "file-type.unavailable" : "file-type.computing"))
        }
    }

    @ViewBuilder
    private var memberPaging: some View {
        if let graph = types.graph, !graph.selectedType.isEmpty {
            HStack {
                    Button { types.selectGroup(graph.selectedType, page: graph.page - 1) } label: {
                        Image(systemName: "chevron.left")
                    }.disabled(graph.page == 0).help(workspaceText("graph.page.previous"))
                        .accessibilityLabel(workspaceText("graph.page.previous"))
                        .accessibilityIdentifier("\(identifierPrefix).group.previous")
                    Text(ProductText.render(ProductMessage(.graph_page_position, arguments: [
                        "page": (graph.page + 1).formatted(), "pages": graph.pages.formatted()])))
                        .monospacedDigit().fixedSize()
                    Button { types.selectGroup(graph.selectedType, page: graph.page + 1) } label: {
                        Image(systemName: "chevron.right")
                    }.disabled(graph.page + 1 >= graph.pages).help(workspaceText("graph.page.next"))
                        .accessibilityLabel(workspaceText("graph.page.next"))
                        .accessibilityIdentifier("\(identifierPrefix).group.next")
            }
        }
    }
}

/// The type-page selector, kept native. A SwiftUI menu picker lays out
/// every option to size itself, and the grouping bar's ViewThatFits holds
/// several instances of it; with a home folder's thousands of types that held
/// the main thread for minutes. NSPopUpButton also works across every item
/// whenever its menu or selection changes. So the closed control holds only the
/// selected item: the complete type list is filled in when the menu opens and
/// dropped after it closes, and the control is sized from the selected title.
struct FileTypeGroupPicker: NSViewRepresentable {
    let histogram: FileTypeHistogram?
    let selection: String
    let allTitle: String
    let title: String
    let identifierPrefix: String
    let select: (String) -> Void

    @MainActor final class Coordinator: NSObject, NSMenuDelegate {
        weak var button: NSPopUpButton?
        var rows: [FileTypeRow] = []
        var allTitle = ""
        var identifierPrefix = ""
        var select: (String) -> Void = { _ in }
        private var open = false

        func item(_ type: String) -> NSMenuItem {
            let item = NSMenuItem(title: type.isEmpty ? allTitle : type, action: #selector(choose(_:)),
                keyEquivalent: "")
            item.target = self
            item.representedObject = type
            if !type.isEmpty {
                item.identifier = NSUserInterfaceItemIdentifier("\(identifierPrefix).group.type.\(type)")
            }
            return item
        }

        /// Shows `type` as the only item while the menu is closed.
        func show(_ type: String) {
            guard !open, let button, let menu = button.menu else { return }
            if menu.items.count == 1, let shown = menu.items.first,
               shown.representedObject as? String == type, shown.title == (type.isEmpty ? allTitle : type) {
                return
            }
            menu.items = [item(type)]
            button.selectItem(at: 0)
            button.invalidateIntrinsicContentSize()
        }

        func menuWillOpen(_ menu: NSMenu) { open = true }

        func menuNeedsUpdate(_ menu: NSMenu) {
            guard menu.items.count != rows.count + 1 else { return }
            // Keep the shown item object, so the pop-up keeps it selected.
            let shown = button?.selectedItem
            let shownType = shown?.representedObject as? String
            var items: [NSMenuItem] = []
            items.reserveCapacity(rows.count + 1)
            // All types, then each row's type, with no interim arrays.
            func add(_ type: String) { items.append(type == shownType ? shown ?? item(type) : item(type)) }
            add("")
            for row in rows { add(row.type) }
            menu.items = items
        }

        func menuDidClose(_ menu: NSMenu) {
            // The chosen item's action follows the close; shrink after it.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                open = false
                show(button?.selectedItem?.representedObject as? String ?? "")
            }
        }

        @objc func choose(_ sender: NSMenuItem) {
            button?.select(sender)
            button?.invalidateIntrinsicContentSize()
            select(sender.representedObject as? String ?? "")
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SelectedTitlePopUpButton {
        let button = SelectedTitlePopUpButton(frame: .zero, pullsDown: false)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        button.menu = menu
        context.coordinator.button = button
        button.setAccessibilityIdentifier("\(identifierPrefix).group.type")
        return button
    }

    /// Between the minimum title's width and the selected title's, as proposed.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView button: SelectedTitlePopUpButton,
                      context: Context) -> CGSize? {
        let ideal = button.intrinsicContentSize
        let width = min(ideal.width, max(button.minimumWidth, proposal.width ?? ideal.width))
        return CGSize(width: width, height: ideal.height)
    }

    func updateNSView(_ button: SelectedTitlePopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.select = select
        coordinator.rows = histogram?.rows ?? []
        coordinator.allTitle = allTitle
        coordinator.identifierPrefix = identifierPrefix
        button.setAccessibilityLabel(title)
        button.userInterfaceLayoutDirection = context.environment.layoutDirection == .rightToLeft
            ? .rightToLeft : .leftToRight
        button.minimumTitle = allTitle
        // The shared state keeps the selection to a listed type or All types.
        coordinator.show(selection)
    }
}

/// NSPopUpButton measures every menu item for its intrinsic size, and the
/// type menu holds every type while it is open. This one measures only the
/// selected title and a minimum title, so opening the menu neither measures
/// every item nor resizes the control. Its layout may narrow it to the
/// minimum title's width, eliding a longer selected title (M12).
final class SelectedTitlePopUpButton: NSPopUpButton {
    var minimumTitle = "" { didSet { if minimumTitle != oldValue { invalidateIntrinsicContentSize() } } }

    /// The sizes measured for these inputs, kept until one of them changes,
    /// so a layout pass makes no probe button while they stay the same.
    private var measured: (font: NSFont?, controlSize: NSControl.ControlSize, minimumTitle: String,
        selectedTitle: String?, size: NSSize, minimumWidth: CGFloat)?

    private func measure() -> (size: NSSize, minimumWidth: CGFloat) {
        let selectedTitle = titleOfSelectedItem
        if let measured, measured.font == font, measured.controlSize == controlSize,
           measured.minimumTitle == minimumTitle, measured.selectedTitle == selectedTitle {
            return (measured.size, measured.minimumWidth)
        }
        let probe = NSPopUpButton(frame: .zero, pullsDown: false)
        probe.font = font
        probe.controlSize = controlSize
        probe.addItems(withTitles: [minimumTitle])
        let minimumWidth = probe.intrinsicContentSize.width
        probe.addItems(withTitles: [selectedTitle ?? ""])
        let size = probe.intrinsicContentSize
        measured = (font, controlSize, minimumTitle, selectedTitle, size, minimumWidth)
        return (size, minimumWidth)
    }

    override var intrinsicContentSize: NSSize { measure().size }

    /// The width that shows the minimum title whole.
    var minimumWidth: CGFloat { measure().minimumWidth }
}

struct TreemapMembersPane: View {
    @ObservedObject var model: ScanViewModel
    @ObservedObject var types: TreemapTypesModel
    /// A row's height, measured from the first row.
    @State private var rowHeight: CGFloat = 0
    var body: some View {
        if let graph = types.graph, !graph.selectedType.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(graph.members, id: \.id) { member in
                        Button { model.clickTreemapNode(member.id) } label: {
                            HStack {
                                Text(verbatim: member.name).lineLimit(1)
                                Text(verbatim: member.relativeParentPath).foregroundStyle(.secondary).lineLimit(1)
                                Spacer()
                                Text(ByteText.format(member.bytes))
                            }.padding(4).background(model.selectedNode == member.id ? Color.accentColor.opacity(0.2) : .clear)
                        }.buttonStyle(.plain).accessibilityIdentifier("treemap.member.\(member.id.rawValue)")
                        .overlay {
                            // Reuse the AppKit menu: SwiftUI context menus can disappear when
                            // linked selection updates the split view's hosting roots.
                            ItemInteractionOverlay(resolve: { _ in member.id },
                                select: { model.clickTreemapNode($0) },
                                activate: { model.openView(at: $0) },
                                gather: { model.bindGather(at: $0) },
                                canGather: { model.canGather(at: $0)
                                    && (!model.isInGatheredSubtree($0) || model.isGathered($0)) },
                                isGathered: { model.isGathered($0) },
                                gatherModeEnabled: model.gatherModeEnabled,
                                quickLook: { model.selectedNode = $0; model.quickLookSelection() },
                                canOpenView: { model.canOpenView(at: $0) },
                                openView: { model.openView(at: $0) },
                                reveal: { model.selectedNode = $0; model.revealSelection() },
                                openInApplication: model.openInApplication,
                                isInGatheredSubtree: { model.isInGatheredSubtree($0) })
                                .accessibilityHidden(true)
                        }
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                            if member.id == graph.members.first?.id, rowHeight != height { rowHeight = height }
                        }
                    }
                }.padding(.horizontal, 18)
            }
            // At most all its rows, once the first is measured; it shares the rest with the map (M12).
            .frame(maxHeight: rowHeight > 0 ? rowHeight * CGFloat(graph.members.count) : nil)
            .accessibilityIdentifier("treemap.members")
            // At least one row, from its own layout: the lazy stack lays out no
            // row in a pane of no height, so a minimum measured from the first
            // row left the pane at zero height.
            .needing(OneLine().padding(4))
        }
    }
}

/// Native render scheduling only. A generation prevents an older idle timer from
/// settling a newer size or resurrecting a frame from a replaced scan/projection.
struct ChartResizeState<Context: Equatable> {
    private(set) var context: Context?
    private(set) var settledSize: CGSize = .zero
    private(set) var targetSize: CGSize = .zero
    private(set) var generation: UInt64 = 0
    private(set) var isResizing = false
    private(set) var image: CGImage?

    mutating func update(size: CGSize, context: Context, snapshot: () -> CGImage?) {
        guard size != targetSize || self.context != context else { return }
        generation &+= 1
        guard self.context == context, settledSize.width > 0, settledSize.height > 0,
              size.width > 0, size.height > 0 else {
            self.context = context
            settledSize = size
            targetSize = size
            isResizing = false
            image = nil
            return
        }
        if !isResizing { image = snapshot() }
        targetSize = size
        isResizing = true
    }

    /// A new context draws live at the current size, so its input matches what
    /// shows even before update sees it.
    func acceptsInput(size: CGSize, context: Context) -> Bool {
        guard self.context == context else { return size.width > 0 && size.height > 0 }
        return size == settledSize && !isResizing
    }

    mutating func settle(generation: UInt64) {
        guard generation == self.generation else { return }
        settledSize = targetSize
        isResizing = false
        image = nil
    }

    mutating func cancel() {
        generation &+= 1
        context = nil
        settledSize = .zero
        targetSize = .zero
        isResizing = false
        image = nil
    }
}

enum ChartResizePreview {
    case scaled
    case fixed
}

/// Snapshot only at the first size change; reuse that image until settlement.
/// Keep the native input view mounted but disabled so resize preserves focus.
/// A fixed preview needs no snapshot: the live content stays at its settled
/// size and position, disabled and hidden from accessibility, which shows the
/// same pixels without rendering the chart a second time offscreen.
struct ChartResizeSurface<Context: Equatable, Content: View>: View {
    let context: Context
    var preview: ChartResizePreview = .scaled
    @ViewBuilder let content: (CGSize, Bool, Bool) -> Content
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @State private var state = ChartResizeState<Context>()
    /// A state object, so it is made once, not at each creation of the view.
    @StateObject private var follower = Follower()

    private struct Request: Equatable {
        let size: CGSize
        let context: Context
    }

    /// The last size and context laid out, the task that applies them, and
    /// whether that task has yet to apply them.
    private final class Follower: ObservableObject {
        var request: Request?
        var task: Task<Void, Never>?
        var due = false
    }

    var body: some View {
        GeometryReader { proxy in
            let request = Request(size: proxy.size, context: context)
            let _ = follow(request)
            let currentContext = state.context == context
            let size = currentContext ? state.settledSize : proxy.size
            let previewing = currentContext && state.isResizing
            ZStack(alignment: .topLeading) {
                // Sunburst (fixed) stays anchored at its old size. The outer clip
                // reveals more background on growth and crops on shrink.
                content(size, state.acceptsInput(size: proxy.size, context: context), false)
                    .frame(width: size.width, height: size.height)
                    .opacity(previewing && preview == .scaled ? 0 : 1)
                    .accessibilityHidden(previewing)
                if previewing, preview == .scaled {
                    if let image = state.image {
                        Image(decorative: image, scale: displayScale)
                            .resizable().frame(width: proxy.size.width, height: proxy.size.height)
                    } else {
                        // A failed raster must never leave obsolete hit targets active.
                        Color.clear
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .clipped()
            // The first size and context apply as the surface appears, so a
            // resize right after it previews from them.
            .onAppear { _ = apply() }
            .onDisappear {
                follower.task?.cancel()
                follower.request = nil
                state.cancel()
            }
        }
    }

    /// Each later size or context the surface lays out applies on the main
    /// actor's next turn, then a resize settles after the idle wait, which a
    /// newer request cancels. SwiftUI drops a watched value's later changes in
    /// one frame for good, onChange and task(id:) alike, which left the chart
    /// drawn at an old size with input off; layout sees every change.
    private func follow(_ request: Request) {
        guard request != follower.request else { return }
        let first = follower.request == nil
        follower.request = request
        // A task that has yet to apply takes the latest request.
        guard !first, !follower.due else { return }
        follower.due = true
        follower.task?.cancel()
        follower.task = Task {
            guard apply() else { return }
            let generation = state.generation
            do { try await Task.sleep(for: .milliseconds(180)) }
            catch { return }
            guard !Task.isCancelled else { return }
            state.settle(generation: generation)
        }
    }

    /// Applies the last size and context laid out; returns whether they resize.
    private func apply() -> Bool {
        follower.due = false
        guard let request = follower.request else { return false }
        let previousSize = state.settledSize
        state.update(size: request.size, context: request.context) {
            guard preview == .scaled else { return nil }
            let renderer = ImageRenderer(content: content(previousSize, false, true)
                .frame(width: previousSize.width, height: previousSize.height)
                .environment(\.colorScheme, colorScheme)
                .environment(\.locale, locale))
            renderer.scale = displayScale
            return renderer.cgImage
        }
        return state.isResizing
    }
}
