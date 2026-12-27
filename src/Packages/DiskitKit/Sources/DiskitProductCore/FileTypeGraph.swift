import DiskitLocalization
import DiskitScanner
import Foundation

public struct FileTypeGraphNode: Sendable {
    public let id: UInt32
    public let parent: UInt32?
    public let name: String
    public let bytes: UInt64
    public let depth: Int
    public let branch: Int
    public let type: String?
    public let member: FileTypeMember?
    public var nameMessage: ProductMessage? = nil
    public var synthetic: Bool { member == nil }
}
public struct FileTypeGraphPage: Sendable {
    public let nodes: [FileTypeGraphNode]
    public let selectedType: String
    public let page: Int
    public let pages: Int
    public let totalMembers: Int
    public let members: [FileTypeMember]
    public static let pageSize = 200
    public static let overviewGroupLimit = 128
    public static func make(index: FileTypeIndex, selectedType: String = "", page: Int = 0) -> Self {
        madeLock.withLock { madeCount += 1 }
        let base = index.syntheticBase
        let selected = index.groups.firstIndex { $0.type == selectedType }
        let rootBytes = selected.map { index.groups[$0].bytes } ?? index.totalBytes
        var nodes = [FileTypeGraphNode(id: base, parent: nil,
            name: selected == nil ? ProductMessage(.graph_all_types).english : selectedType, bytes: rootBytes,
            depth: 0, branch: 0, type: nil, member: nil,
            nameMessage: selected == nil ? ProductMessage(.graph_all_types) : nil)]
        var pageMembers: [FileTypeMember] = []
        var pageNumber = 0
        var pages = 1
        func appendFiles(group: FileTypeGroup, groupIndex: Int, parent: UInt32, depth: Int, offset: Int, limit: Int) {
            let members = index.members(type: group.type, offset: offset, limit: limit)
            if selected != nil { pageMembers = members }
            for member in members {
                nodes.append(FileTypeGraphNode(id: member.id.rawValue, parent: parent,
                    name: member.name, bytes: member.bytes, depth: depth, branch: groupIndex,
                    type: group.type, member: member))
            }
            let shown = members.reduce(UInt64(0)) { $0 + $1.bytes }
            if members.count < group.count {
                nodes.append(FileTypeGraphNode(id: base + 1 + UInt32(index.groups.count + groupIndex), parent: parent,
                    name: ProductMessage(.graph_other_files, count: UInt64(group.count - members.count)).english, bytes: group.bytes - shown,
                    depth: depth, branch: groupIndex, type: group.type, member: nil,
                    nameMessage: ProductMessage(.graph_other_files, count: UInt64(group.count - members.count))))
            }
        }
        if let selected {
            let group = index.groups[selected]
            pages = max(1, (group.count + pageSize - 1) / pageSize)
            pageNumber = min(max(0, page), pages - 1)
            appendFiles(group: group, groupIndex: selected, parent: base, depth: 1,
                offset: pageNumber * pageSize, limit: pageSize)
        } else {
            // The full type list remains available for groups outside this
            // bounded overview. Their bytes stay represented by one remainder.
            for (position, group) in index.groups.prefix(overviewGroupLimit).enumerated() {
                let id = base + 1 + UInt32(position)
                nodes.append(FileTypeGraphNode(id: id, parent: base, name: group.type,
                    bytes: group.bytes, depth: 1, branch: position, type: group.type, member: nil))
                appendFiles(group: group, groupIndex: position, parent: id, depth: 2, offset: 0, limit: 4)
            }
            if index.groups.count > overviewGroupLimit {
                let remainder = index.groups.dropFirst(overviewGroupLimit)
                nodes.append(FileTypeGraphNode(id: base + 1 + UInt32(index.groups.count * 2), parent: base,
                    name: ProductMessage(.graph_other_types).english, bytes: remainder.reduce(0) { $0 + $1.bytes },
                    depth: 1, branch: overviewGroupLimit, type: nil, member: nil, nameMessage: ProductMessage(.graph_other_types)))
            }
        }
        return Self(nodes: nodes, selectedType: selected == nil ? "" : selectedType,
            page: pageNumber, pages: pages, totalMembers: selected.map { index.groups[$0].count } ?? 0, members: pageMembers)
    }
}

// Common graph-to-chart projection. Native consumers only convert presentation types.
extension FileTypeGraphPage {
    private static let madeLock = NSLock()
    nonisolated(unsafe) private static var madeCount = 0
    /// How many graphs `make` has made in this process. Tests read it to see
    /// that a graph is made only when what it reads changes.
    public static var made: Int { madeLock.withLock { madeCount } }

    /// The type a file-type group node of this page opens: "" for the
    /// remainder of other types; nil for the root, a file or another ID.
    public func groupTarget(_ id: UInt32) -> String? {
        guard let node = nodes.first(where: { $0.id == id && $0.synthetic && $0.depth > 0 }) else { return nil }
        return node.type ?? ""
    }

    public var visualization: [VisualizationItem] {
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        return nodes.map { node in
            var ancestry = [NodeID(rawValue: node.id)]
            var parent = node.parent
            while let id = parent {
                ancestry.append(NodeID(rawValue: id)); parent = byID[id]?.parent
            }
            return VisualizationItem(node: PresentedNode(id: NodeID(rawValue: node.id),
                parent: node.parent.map { NodeID(rawValue: $0) }, name: node.name,
                kind: node.synthetic ? .directory : .regularFile, bytes: node.bytes, depth: node.depth),
                branch: node.branch, ancestry: ancestry.reversed())
        }
    }

    /// Files represented on this page that belong to the selected filesystem subtree.
    /// Synthetic type/remainder nodes never stand in for a filesystem identity.
    public func selectedMembers(_ selection: NodeID, index: FileTypeIndex) -> Set<NodeID> {
        Set(nodes.compactMap { node in
            guard let member = node.member, index.contains(member.id, inSubtree: selection) else { return nil }
            return member.id
        })
    }
}
