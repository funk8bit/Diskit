import DiskitScanner

/// Synthetic chart regions describe a grouping, never a filesystem identity.
public struct ChartItemDetails: Sendable {
    public let name: String
    public let bytes: UInt64
    public let disclosureKey: String

    public static func synthetic(item: VisualizationItem, graph: FileTypeGraphPage?) -> Self? {
        if let node = graph?.nodes.first(where: { $0.id == item.id.rawValue }), node.synthetic {
            return Self(name: node.name, bytes: node.bytes, disclosureKey: "workspace.detail-type")
        }
        if item.aggregateMemberCount > 0 {
            return Self(name: item.node.name, bytes: item.weight, disclosureKey: "workspace.detail-aggregate")
        }
        return nil
    }
}
