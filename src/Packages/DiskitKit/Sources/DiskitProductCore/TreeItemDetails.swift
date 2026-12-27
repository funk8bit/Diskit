import DiskitScanner

/// Read-only retained details. Display paths are descriptive, never operation
/// targets; native operations still resolve and validate retained identities.
public struct TreeItemDetails: Sendable {
    public let row: TreeRow
    public let components: [String]

    public init?(path: TreeAncestorPath, context: TreeWorkspaceContext) {
        guard path.scan == context.scan, path.revision == context.revision,
              path.root == NodeID(rawValue: 0), path.items.first?.record.id == path.root,
              let row = path.items.last, row.record.id == path.node,
              path.items.contains(where: { $0.record.id == context.root }) else { return nil }
        self.row = row
        components = path.items.dropFirst().map(\.displayName)
    }

    public func displayPath(root: String, separator: String) -> String {
        guard !components.isEmpty else { return root }
        return root + (root.hasSuffix(separator) ? "" : separator) + components.joined(separator: separator)
    }
}
