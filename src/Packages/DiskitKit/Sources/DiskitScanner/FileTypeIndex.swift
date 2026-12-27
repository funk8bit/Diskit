public struct FileTypeMember: Sendable {
    public let id: NodeID
    public let parent: NodeID?
    public let name: String
    public let relativeParentPath: String
    public let incomplete: Bool
    public let bytes: UInt64
}
public struct FileTypeGroup: Sendable {
    public let type: String
    public let bytes: UInt64
    public let count: Int
}
/// Lazy retained-tree index. Actual identities and deterministic storage
/// ownership are preserved; no filesystem paths are reopened to classify files.
public struct FileTypeIndex: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let root: NodeID
    public let totalBytes: UInt64
    public let incomplete: Bool
    public let groups: [FileTypeGroup]
    /// The IDs above the snapshot's nodes that the file-type graph's synthetic
    /// nodes may take (`FileTypeGraphPage`: a root, and at most two for each
    /// of fewer than 400,000 types and one more). An index needs that room,
    /// and Smaller Objects display IDs start past it (`AggregateCatalog`).
    public static let syntheticCapacity: UInt32 = 1_000_000
    public let syntheticBase: UInt32
    private let snapshot: TreeSnapshot
    private let files: [String: [NodeID]]

    public func members(type: String, offset: Int, limit: Int) -> [FileTypeMember] {
        guard offset >= 0, limit > 0, let ids = files[type], offset < ids.count else { return [] }
        return ids.dropFirst(offset).prefix(min(1000, limit)).map { id in
            let record = snapshot.records[Int(id.rawValue)]
            var path: [String] = []
            var parent = record.parent
            while let value = parent, value != root {
                let ancestor = snapshot.records[Int(value.rawValue)]
                path.append(snapshot.displayName(for: ancestor.name) ?? "")
                parent = ancestor.parent
            }
            return FileTypeMember(id: id, parent: record.parent,
                name: snapshot.displayName(for: record.name) ?? "",
                relativeParentPath: path.reversed().joined(separator: "/"), incomplete: Self.isIncomplete(record), bytes: record.contributedBytes)
        }
    }
    /// Retained filesystem ancestry, independent of synthetic graph parents.
    public func contains(_ member: NodeID, inSubtree root: NodeID) -> Bool {
        guard snapshot.contains(member) else { return false }
        var current: NodeID? = member
        while let id = current {
            if id == root { return true }
            current = snapshot.records[Int(id.rawValue)].parent
        }
        return false
    }

    private static func isIncomplete(_ record: NodeRecord) -> Bool {
        if record.lifecycle != .complete { return true }
        if case .incomplete = record.completeness { return true }
        return false
    }
    static func build(snapshot: TreeSnapshot, root: NodeID) throws -> Self {
        guard snapshot.contains(root),
              snapshot.records.count < Int(UInt32.max) - Int(syntheticCapacity) else { throw QueryError.invalidQuery }
        try Task.checkCancellation()
        var files: [String: [NodeID]] = [:]
        var bytes: [String: UInt64] = [:]
        var total: UInt64 = 0
        var stack = [root]
        var visited = 0
        while let id = stack.popLast() {
            visited += 1
            if visited & 1023 == 0 { try Task.checkCancellation() }
            let record = snapshot.records[Int(id.rawValue)]
            snapshot.appendChildren(of: id, to: &stack) { $0 }
            guard record.kind == .regularFile else { continue }
            let type = FileTypeCanonicalizer.canonicalType(ofName: record.name, in: snapshot.nameArena)
            let sum = bytes[type, default: 0].addingReportingOverflow(record.contributedBytes)
            let all = total.addingReportingOverflow(record.contributedBytes)
            guard !sum.overflow, !all.overflow else { throw QueryError.arithmeticOverflow }
            bytes[type] = sum.partialValue; total = all.partialValue
            files[type, default: []].append(id)
        }
        for type in Array(files.keys) {
            try Task.checkCancellation()
            var comparisons = 0
            try files[type]?.sort {
                comparisons += 1
                if comparisons & 4095 == 0 { try Task.checkCancellation() }
                let left = snapshot.records[Int($0.rawValue)].contributedBytes
                let right = snapshot.records[Int($1.rawValue)].contributedBytes
                return left != right ? left > right : $0 < $1
            }
        }
        let groups = bytes.map { FileTypeGroup(type: $0.key, bytes: $0.value, count: files[$0.key]?.count ?? 0) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.type < $1.type }
        guard groups.count < 400_000 else { throw QueryError.invalidQuery }
        return Self(scan: snapshot.scan, revision: snapshot.revision, root: root,
            totalBytes: total, incomplete: isIncomplete(snapshot.records[Int(root.rawValue)]), groups: groups, syntheticBase: UInt32(snapshot.records.count),
            snapshot: snapshot, files: files)
    }
}
extension ScanService {
    public func fileTypeIndex(scan: ScanID, root: NodeID) async throws -> FileTypeIndex {
        let snapshot = try await queryTree(for: scan)
        let task = Task.detached { try FileTypeIndex.build(snapshot: snapshot, root: root) }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
}
