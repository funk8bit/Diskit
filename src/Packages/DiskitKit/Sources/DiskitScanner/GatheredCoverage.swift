extension ScanService {
    /// Bounded membership projection for the visible graph and ranked page,
    /// of the gathered and the operated collections in one walk, each list in
    /// the iteration order of `nodes`, taken as the caller holds it.
    /// Uses retained parent identities, never display-path prefix matching.
    public func gatheredCoverage(
        scan: ScanID, nodes: Set<NodeID>,
        gathered: (exact: Set<NodeID>, directories: Set<NodeID>),
        operated: (exact: Set<NodeID>, directories: Set<NodeID>)
    ) async throws -> (gathered: [NodeID], operated: [NodeID]) {
        await suspensionProbe?(.gatheredCoverage)
        let store = try store(for: scan)
        guard !nodes.isEmpty, !(gathered.exact.isEmpty && gathered.directories.isEmpty
                                && operated.exact.isEmpty && operated.directories.isEmpty) else { return ([], []) }
        return await store.coverage(of: nodes, gathered: gathered, operated: operated)
    }
}
