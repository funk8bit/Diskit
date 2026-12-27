import DiskitLocalization
import DiskitScanner
import DiskitProductCore

/// All UInt64 quantities use decimal strings, including context tokens. Native
/// JSON consumers must never round retained bytes or generations through Double.
struct BridgeTreeWorkspace: Codable, Sendable {
    let scan: String
    let root: UInt32
    let revision: String
    let version: String
    let generation: String
    let selected: UInt32?
    let revealSelection: Bool
    let expanded: [UInt32]
    let sort: String
    let ascending: Bool

    init?(_ state: TreeWorkspaceState) {
        guard let context = state.context else { return nil }
        scan = String(context.scan.rawValue); root = context.root.rawValue
        revision = String(context.revision.rawValue); generation = String(context.generation)
        version = String(state.version)
        selected = state.selection?.rawValue
        revealSelection = state.revealSelection
        expanded = state.expanded.sorted().map(\.rawValue)
        switch state.sort.field {
        case .name: sort = "name"
        case .size: sort = "size"
        case .percentOfParent: sort = "percentOfParent"
        }
        ascending = state.sort.ascending
    }
}

struct BridgeTreeRow: Codable, Sendable {
    let id: UInt32
    let parent: UInt32?
    let name: String
    let kind: String
    let hasChildren: Bool
    let reportedBytes: String?
    let contributedBytes: String
    let aggregateBytes: String
    let parentWeight: String?
    let fractionOfParent: Double?
    let completeness: String
    let knownBytes: String?
    let reasons: UInt16
    let lifecycle: UInt8
    let flags: UInt16
    let storageOwner: UInt32?

    init(_ row: TreeRow) {
        let record = row.record
        id = record.id.rawValue; parent = record.parent?.rawValue; name = row.displayName
        switch record.kind {
        case .directory: kind = "directory"
        case .packageDirectory: kind = "package"
        case .regularFile: kind = "file"
        case .symbolicLink: kind = "link"
        case .other: kind = "other"
        }
        hasChildren = row.hasChildren
        reportedBytes = record.reportedBytes.map { String($0) }
        contributedBytes = String(record.contributedBytes); aggregateBytes = String(record.aggregateBytes)
        parentWeight = row.parentWeight.map { String($0) }; fractionOfParent = row.fractionOfParent
        switch record.completeness {
        case .discovering: completeness = "discovering"; knownBytes = nil; reasons = 0
        case .complete: completeness = "complete"; knownBytes = nil; reasons = 0
        case let .incomplete(bytes, summary):
            completeness = "incomplete"; knownBytes = String(bytes); reasons = summary.rawValue
        }
        lifecycle = record.lifecycle.rawValue; flags = record.flags.rawValue
        storageOwner = record.storageOwner?.rawValue
    }
}

struct BridgeTreeReply: Codable, Sendable {
    let request: String
    let workspace: BridgeTreeWorkspace
    let parent: BridgeTreeRow?
    let rows: [BridgeTreeRow]
    let totalCount: Int?
    let hasNext: Bool
    let reveal: Bool
    /// Diagnostic description; people read `errorMessage`.
    let error: String?
    var errorMessage: ProductMessage? = nil
}

struct BridgeTreeItemActions: Codable, Sendable {
    let request: String
    let workspace: BridgeTreeWorkspace
    let node: UInt32
    let flags: UInt32
    let openView: Bool
    let item: BridgeTreeRow?
}

struct BridgeTreeItemDetails: Codable, Sendable {
    let request: String
    let workspace: BridgeTreeWorkspace
    let node: UInt32
    let path: String?
    let item: BridgeTreeRow?
}
