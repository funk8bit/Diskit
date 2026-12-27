import DiskitScanner

/// Paint metadata only: never changes hierarchy, geometry, selection or grouping.
public struct TreemapTypeRegion: Sendable {
    public enum Match: String, Sendable { case inactive, unknown, none, partial, match }
    public let id: NodeID
    public let match: Match
    public let matchingBytes: UInt64
    public let matchingFiles: UInt64
    public let fileBytes: UInt64
    public let fileCount: UInt64

    private init(id: NodeID, weight: UInt64, rows: [FileTypeTotal]?, type: String?) {
        self.id = id
        fileBytes = rows?.reduce(0) { $0 + $1.bytes } ?? 0
        fileCount = rows?.reduce(0) { $0 + $1.count } ?? 0
        let selected = rows?.first { $0.type == type }
        matchingBytes = selected?.bytes ?? 0; matchingFiles = selected?.count ?? 0
        if type == nil { match = .inactive }
        else if rows == nil { match = .unknown }
        else if matchingFiles == 0 { match = .none }
        else if matchingFiles == fileCount && matchingBytes == weight { match = .match }
        else { match = .partial }
    }

    public static func hierarchy(_ projection: VisualizationProjectionPage,
                                 histogram: FileTypeHistogram, type: String?) -> [Self] {
        guard projection.scan == histogram.scan, projection.revision == histogram.revision,
              projection.focusedNode == histogram.root else { return [] }
        let summaries = Dictionary(histogram.regionSummaries.map { ($0.node, $0.rows) },
                                   uniquingKeysWith: { first, _ in first })
        let children = Dictionary(grouping: projection.items.filter { $0.record != nil && $0.id != projection.focusedNode }, by: \.parent)
        return projection.items.map { item in
            var rows = summaries[item.id]
            if case .smallObjectAggregate = item.source, let parent = item.parent {
                // A scanner aggregate is the remainder of its parent's real children.
                // Subtract whole sibling subtrees, never individual descendant rows.
                rows = summaries[parent]
                for child in children[parent] ?? [] {
                    rows = subtract(summaries[child.id], from: rows)
                }
            }
            return Self(id: item.id, weight: item.weight, rows: rows, type: type)
        }
    }

    public static func grouped(_ graph: FileTypeGraphPage, histogram: FileTypeHistogram,
                               type: String?) -> [Self] {
        let totals = histogram.summary?.rows
        let shownByType = Dictionary(grouping: graph.nodes.filter { $0.member != nil }, by: \.type)
        return graph.nodes.map { node in
            let rows: [FileTypeTotal]?
            if let key = node.type, let group = totals?.first(where: { $0.type == key }) {
                if node.member != nil {
                    rows = [FileTypeTotal(type: key, bytes: node.bytes, count: 1)]
                } else if node.depth == 1 && graph.selectedType.isEmpty {
                    rows = [group]
                } else {
                    let shown = shownByType[key] ?? []
                    rows = subtract([FileTypeTotal(type: key, bytes: shown.reduce(0) { $0 + $1.bytes },
                        count: UInt64(shown.count))], from: [group])
                }
            } else if node.depth == 0 {
                rows = graph.selectedType.isEmpty ? totals : totals.map { $0.filter { $0.type == graph.selectedType } }
            } else {
                rows = totals.map { Array($0.dropFirst(FileTypeGraphPage.overviewGroupLimit)) }
            }
            return Self(id: NodeID(rawValue: node.id), weight: node.bytes, rows: rows, type: type)
        }
    }

    private static func subtract(_ removed: [FileTypeTotal]?, from rows: [FileTypeTotal]?) -> [FileTypeTotal]? {
        guard let rows, let removed else { return nil }
        var result = Dictionary(rows.map { ($0.type, $0) }, uniquingKeysWith: { first, _ in first })
        for value in removed {
            guard let old = result[value.type], old.bytes >= value.bytes, old.count >= value.count else { return nil }
            result[value.type] = FileTypeTotal(type: value.type, bytes: old.bytes - value.bytes, count: old.count - value.count)
        }
        return result.values.filter { $0.count > 0 }.sorted { $0.type < $1.type }
    }
}
