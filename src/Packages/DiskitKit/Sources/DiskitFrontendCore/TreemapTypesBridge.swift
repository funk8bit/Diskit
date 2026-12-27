import DiskitScanner
import DiskitProductCore

struct BridgeTreemapTypes: Codable, Sendable {
    struct Row: Codable, Sendable {
        let type: String
        let bytes: String
        let count: String
        let fraction: Double?
    }
    struct Region: Codable, Sendable, Equatable {
        let id: UInt32
        let match: String
        let matchingBytes: String
        let fileBytes: String
        /// No client reads the file counts; set only with `omitsUnread` off.
        var matchingFiles: String? = nil
        var fileCount: String? = nil
    }
    let scan: String
    let root: UInt32
    let revision: String
    let generation: String
    let version: String
    let phase: String
    let emphasizedType: String?
    let fileBytes: String?
    let hierarchyBytes: String?
    let incomplete: Bool?
    let rows: [Row]
    /// Absent where no client reads them.
    var regions: [Region]?

    /// `graph` is `state.graph`, made once by the caller for every reader of
    /// its publication. Off, `omitsUnread` makes every region in
    /// every state, as before 2026-12-08.
    init?(_ state: FileTypeState, graph: FileTypeGraphPage?, projection: VisualizationProjectionPage,
          catalog: AggregateCatalog, omitsUnread: Bool = true) {
        guard state.workspaceEnabled, let scope = state.scope,
              scope.scan == projection.scan, scope.root == projection.focusedNode,
              scope.revision == projection.revision else { return nil }
        scan = String(scope.scan.rawValue); root = scope.root.rawValue; revision = String(scope.revision.rawValue)
        generation = String(state.generation); version = String(state.version); phase = state.phase.rawValue
        emphasizedType = state.emphasizedType
        fileBytes = state.histogram.map { String($0.totalAllocatedBytes) }
        hierarchyBytes = state.histogram?.summary.map { String($0.hierarchyBytes) }
        incomplete = state.histogram?.summary?.incomplete
        rows = state.histogram?.summary?.rows.map { row in
            let total = state.histogram?.totalAllocatedBytes ?? 0
            return Row(type: row.type, bytes: String(row.bytes), count: String(row.count),
                fraction: total > 0 ? Double(row.bytes) / Double(total) : nil)
        } ?? []
        // Clients read the regions only while a type is emphasized in a ready
        // summary; with none, every region is inactive.
        guard !omitsUnread || (state.phase == .ready && state.emphasizedType != nil) else { return }
        let values = state.histogram.map { histogram in
            graph.map { TreemapTypeRegion.grouped($0, histogram: histogram, type: state.emphasizedType) }
                ?? TreemapTypeRegion.hierarchy(projection, histogram: histogram, type: state.emphasizedType)
        } ?? []
        // The chart draws a hierarchy aggregate under its catalog display ID,
        // not the scanner's ID, which is that of a member the chart never shows.
        // Grouped graph regions keep their own IDs.
        var displayIDs: [NodeID: UInt32] = [:]
        if graph == nil {
            for item in projection.items {
                guard case let .smallObjectAggregate(source) = item.source else { continue }
                displayIDs[item.id] = catalog.descriptor(id: source.id, parent: source.parent, origin: .hierarchy)?.displayID
            }
        }
        regions = values.map { Region(id: displayIDs[$0.id] ?? $0.id.rawValue, match: $0.match.rawValue,
            matchingBytes: String($0.matchingBytes), fileBytes: String($0.fileBytes),
            matchingFiles: omitsUnread ? nil : String($0.matchingFiles),
            fileCount: omitsUnread ? nil : String($0.fileCount)) }
    }
}
