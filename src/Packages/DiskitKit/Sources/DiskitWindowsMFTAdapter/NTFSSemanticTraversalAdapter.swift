import Dispatch
import Foundation
import DiskitScanner
import DiskitWindowsMFT

public enum NTFSSemanticTraversalAdapterError: Error, Equatable, Sendable {
    case missingRoot
    case rootIsNotDirectory
    case invalidIndex
}

public struct NTFSSemanticTraversalAdapter: Sendable {
    private let model: Model

    public init(
        index: NTFSSemanticIndex,
        root: NTFSFileReference,
        volumeSerialNumber: UInt64,
        invalidation: (@Sendable () -> SnapshotInvalidationSource?)? = nil
    ) throws {
        model = try Model(
            index: index,
            root: root,
            volumeSerialNumber: volumeSerialNumber,
            invalidation: invalidation,
            edgeAttribution: nil,
            usesContiguousDisplayNameDecoding: true,
            reconciliation: nil,
            inspection: nil
        )
    }

    package init(
        index: NTFSSemanticIndex,
        root: NTFSFileReference,
        volumeSerialNumber: UInt64,
        invalidation: (@Sendable () -> SnapshotInvalidationSource?)? = nil,
        edgeAttribution: NTFSEdgeMaterializationAttribution?,
        usesContiguousDisplayNameDecoding: Bool = true,
        reconciliation: VolumeReconciliationSource? = nil,
        inspection: InspectionResolver? = nil
    ) throws {
        model = try Model(
            index: index,
            root: root,
            volumeSerialNumber: volumeSerialNumber,
            invalidation: invalidation,
            edgeAttribution: edgeAttribution,
            usesContiguousDisplayNameDecoding:
                usesContiguousDisplayNameDecoding,
            reconciliation: reconciliation,
            inspection: inspection
        )
    }

    public func scanRootToken(displayName: String) -> ScanRootToken {
        scanRootToken(displayName: displayName, usesTreeImport: false)
    }

    package func importScanRootToken(displayName: String) -> ScanRootToken {
        scanRootToken(displayName: displayName, usesTreeImport: true)
    }

    package func traversalScanRootToken(displayName: String) -> ScanRootToken {
        scanRootToken(displayName: displayName, usesTreeImport: false)
    }

    private func scanRootToken(
        displayName: String,
        usesTreeImport: Bool
    ) -> ScanRootToken {
        let use = RootTokenUse()
        return ScanRootToken {
            try await use.consume {
                try model.resolvedRoot(
                    displayName: displayName,
                    usesTreeImport: usesTreeImport
                )
            }
        }
    }
}

package struct NTFSEdgeMaterializationAttributionSnapshot: Sendable {
    package let edgeCount: UInt64
    package let clockReadCount: UInt64
    package let childNodeLookupNanoseconds: UInt64
    package let classificationNanoseconds: UInt64
    package let displayNameNanoseconds: UInt64
    package let comparisonNameNanoseconds: UInt64
    package let entryConstructionNanoseconds: UInt64
}

package final class NTFSEdgeMaterializationAttribution:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var value = NTFSEdgeMaterializationAttributionSnapshot(
        edgeCount: 0,
        clockReadCount: 0,
        childNodeLookupNanoseconds: 0,
        classificationNanoseconds: 0,
        displayNameNanoseconds: 0,
        comparisonNameNanoseconds: 0,
        entryConstructionNanoseconds: 0
    )

    package init() {}

    fileprivate func record(
        _ sample: NTFSEdgeMaterializationAttributionSnapshot
    ) {
        lock.lock()
        value = NTFSEdgeMaterializationAttributionSnapshot(
            edgeCount: value.edgeCount &+ sample.edgeCount,
            clockReadCount: value.clockReadCount &+ sample.clockReadCount,
            childNodeLookupNanoseconds:
                value.childNodeLookupNanoseconds
                &+ sample.childNodeLookupNanoseconds,
            classificationNanoseconds:
                value.classificationNanoseconds
                &+ sample.classificationNanoseconds,
            displayNameNanoseconds:
                value.displayNameNanoseconds &+ sample.displayNameNanoseconds,
            comparisonNameNanoseconds:
                value.comparisonNameNanoseconds
                &+ sample.comparisonNameNanoseconds,
            entryConstructionNanoseconds:
                value.entryConstructionNanoseconds
                &+ sample.entryConstructionNanoseconds
        )
        lock.unlock()
    }

    package func snapshot()
        -> NTFSEdgeMaterializationAttributionSnapshot
    {
        lock.lock()
        let snapshot = value
        lock.unlock()
        return snapshot
    }
}

private actor RootTokenUse {
    private var consumed = false

    func consume(
        _ operation: @Sendable () throws -> ResolvedScanRoot
    ) throws -> ResolvedScanRoot {
        guard !consumed else {
            throw ScanStartError.invalidOrExpiredRootToken
        }
        consumed = true
        return try operation()
    }
}

private struct Model: Sendable {
    let index: NTFSSemanticIndex
    let root: NTFSFileReference
    let volumeSerialNumber: UInt64
    /// Opens the scan root's change watch when the root is resolved.
    let invalidation: (@Sendable () -> SnapshotInvalidationSource?)?
    let edgeAttribution: NTFSEdgeMaterializationAttribution?
    let usesContiguousDisplayNameDecoding: Bool
    // Volume totals, supplied only when the root is the volume root.
    let reconciliation: VolumeReconciliationSource?
    /// Resolves an entry back to a shell path for Reveal and Open; entries
    /// carry their NTFS file reference as their inspection identity.
    let inspection: InspectionResolver?

    init(
        index: NTFSSemanticIndex,
        root: NTFSFileReference,
        volumeSerialNumber: UInt64,
        invalidation: (@Sendable () -> SnapshotInvalidationSource?)?,
        edgeAttribution: NTFSEdgeMaterializationAttribution?,
        usesContiguousDisplayNameDecoding: Bool,
        reconciliation: VolumeReconciliationSource?,
        inspection: InspectionResolver?
    ) throws {
        guard let rootNode = index.node(for: root) else {
            throw NTFSSemanticTraversalAdapterError.missingRoot
        }
        guard rootNode.isDirectory else {
            throw NTFSSemanticTraversalAdapterError.rootIsNotDirectory
        }
        // The index established this when it grouped its edges.
        guard index.hasNodesForAllEdgeEndpoints else {
            throw NTFSSemanticTraversalAdapterError.invalidIndex
        }
        // An unprojected index can hold same-name pairs; only one under the
        // scanned tree fails the scan.
        try index.validateNamespace(under: root)
        self.index = index
        self.root = root
        self.volumeSerialNumber = volumeSerialNumber
        self.invalidation = invalidation
        self.edgeAttribution = edgeAttribution
        self.usesContiguousDisplayNameDecoding =
            usesContiguousDisplayNameDecoding
        self.reconciliation = reconciliation
        self.inspection = inspection
    }

    func resolvedRoot(
        displayName: String,
        usesTreeImport: Bool
    ) throws -> ResolvedScanRoot {
        guard let node = index.node(for: root) else {
            throw NTFSSemanticTraversalAdapterError.missingRoot
        }
        let record = DiscoveredEntry(
            name: DiscoveredName(display: displayName),
            kind: .directory,
            // As a listed folder, and as the ordinary scan's root.
            reportedBytes: adaptedReportedBytes(node),
            storageIdentity: storageIdentity(node),
            inspectionIdentity: ntfsInspectionIdentity(node)
        )
        guard usesTreeImport else {
            var resolved = ResolvedScanRoot(
                record: record,
                directory: directory(root),
                metric: .allocatedBytes,
                mediaClass: .localUnknown,
                reconciliation: reconciliation,
                invalidation: invalidationSource(),
                inspection: inspection,
                traversalIdentity: storageIdentity(node)
            )
            // A listing reports only the metadata time attribution splits
            // out; the scanner times it (as on macOS
            // and Linux).
            resolved.scannerTimesListings = true
            return resolved
        }
        var resolved = ResolvedScanRoot(
            record: record,
            directory: directory(root),
            metric: .allocatedBytes,
            mediaClass: .localUnknown,
            reconciliation: reconciliation,
            invalidation: invalidationSource(),
            inspection: inspection,
            traversalIdentity: storageIdentity(node),
            treeImportSource: ScannerTreeImportSource {
                linkPolicy,
                mountPolicy in
                try treeImport(
                    linkPolicy: linkPolicy,
                    mountPolicy: mountPolicy
                )
            }
        )
        // As above, for a listing when the import declines the policies.
        resolved.scannerTimesListings = true
        return resolved
    }

    func treeImport(
        linkPolicy: LinkPolicy,
        mountPolicy: MountPolicy
    ) throws -> ScannerTreeImport? {
        guard linkPolicy == .doNotFollow,
              mountPolicy == .stayInRootScope
        else {
            return nil
        }

        struct PendingDirectory {
            let identity: NTFSFileReference
            let importedID: UInt32
        }
        // One imported node, planned without building its strings.
        struct PlannedNode {
            let parent: UInt32
            let position: Int
            let repeated: Bool
        }

        // Pass 1, in import order: parents, issues and repeated directories.
        var planned: [PlannedNode] = []
        planned.reserveCapacity(index.edges.count)
        var pending = [PendingDirectory(identity: root, importedID: 0)]
        var pendingIndex = 0
        var traversedContainerCount: UInt64 = 1
        var visitedTraversalIdentities: Set<StorageIdentity> = []
        if let rootNode = index.node(for: root),
           let identity = storageIdentity(rootNode) {
            visitedTraversalIdentities.insert(identity)
        }
        var issueCount: UInt64 = 0
        var issueCounts: [ScanIssueCategory: UInt64] = [:]
        var warnings: [EntryIssue] = []
        var warningSet: Set<EntryIssue> = []

        while pendingIndex < pending.count {
            if pendingIndex & 0x0FFF == 0, Task.isCancelled {
                throw CancellationError()
            }
            let parent = pending[pendingIndex]
            pendingIndex += 1
            let children = index.childEntries(of: parent.identity)
            for position in children.indices {
                if planned.count & 0x0FFF == 0, Task.isCancelled {
                    throw CancellationError()
                }
                if planned.count >= Int(UInt32.max) {
                    throw NTFSSemanticTraversalAdapterError.invalidIndex
                }
                guard let node = children[position].node else {
                    throw NTFSSemanticTraversalAdapterError.invalidIndex
                }
                let classified = classifyEdgeNode(
                    node,
                    volumeSerialNumber: volumeSerialNumber
                )
                issueCount &+= UInt64(classified.issues.count)
                for issue in classified.issues {
                    issueCounts[issue.category, default: 0] &+= 1
                    if warningSet.insert(issue).inserted {
                        warnings.append(issue)
                    }
                }
                let repeated = classified.traverses &&
                    classified.traversalIdentity.map {
                        !visitedTraversalIdentities.insert($0).inserted
                    } ?? false
                planned.append(PlannedNode(
                    parent: parent.importedID,
                    position: position,
                    repeated: repeated
                ))
                if classified.traverses, !repeated {
                    pending.append(PendingDirectory(
                        identity: node.identity,
                        importedID: UInt32(planned.count)
                    ))
                    traversedContainerCount &+= 1
                }
            }
        }

        // Pass 2, concurrently: names and entries for each planned slot.
        let plan = planned
        let model = self
        let importedNodes = [ScannerTreeImportNode](
            unsafeUninitializedCapacity: plan.count
        ) { buffer, initializedCount in
            // Each stripe initializes only its own slots.
            nonisolated(unsafe) let output = buffer
            let count = plan.count
            let stripes = min(count, 64)
            if stripes > 0 {
                DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                    let lower = count * stripe / stripes
                    let upper = count * (stripe + 1) / stripes
                    // One buffer holds the stripe's names, both forms, and
                    // its entries share it.
                    // simplified: the scratch grows by doubling, so a stripe
                    // allocates about log2 of its names' bytes times.
                    // Upgrade path: size it from the stripe's name lengths.
                    var scratch = PackedNameScratch()
                    var spans: [NameSpan] = []
                    spans.reserveCapacity(upper - lower)
                    for slot in lower..<upper {
                        spans.append(model.index.childEntry(at: plan[slot].position)
                            .edge.name.withUnsafeBufferPointer { scratch.append(utf16: $0) })
                    }
                    let names = scratch.buffer
                    for slot in lower..<upper {
                        let item = plan[slot]
                        let entry = model.index.childEntry(at: item.position)
                        let adapted = makeAdaptedEdge(
                            node: entry.node!,
                            volumeSerialNumber: model.volumeSerialNumber,
                            name: DiscoveredName(packed: names, span: spans[slot - lower])
                        )
                        var record = adapted.record
                        if item.repeated {
                            record = DiscoveredEntry(
                                name: record.name,
                                kind: record.kind,
                                reportedBytes: record.reportedBytes,
                                storageIdentity: record.storageIdentity,
                                flags: record.flags.union(.repeatedDirectory),
                                inspectionIdentity: record.inspectionIdentity
                            )
                        }
                        (output.baseAddress! + slot).initialize(to: ScannerTreeImportNode(
                            parent: item.parent,
                            entry: record,
                            issues: adapted.issues
                        ))
                    }
                }
            }
            initializedCount = count
        }
        if Task.isCancelled { throw CancellationError() }

        let presentedIssueCounts: [ScanIssueCount] =
            ScanIssueCategory.allCases.compactMap {
            category in
            guard let count = issueCounts[category], count > 0 else {
                return nil
            }
            return ScanIssueCount(category: category, count: count)
        }
        return ScannerTreeImport(
            nodes: importedNodes,
            traversedContainerCount: traversedContainerCount,
            issueCount: issueCount,
            issueCounts: presentedIssueCounts,
            warnings: warnings
        )
    }

    private func adaptedEdge(
        _ edge: NTFSSemanticEdge,
        name: DiscoveredName
    ) throws -> AdaptedEdge {
        try makeAdaptedEdge(
            index: index,
            volumeSerialNumber: volumeSerialNumber,
            edge: edge,
            name: name
        )
    }

    func directory(_ identity: NTFSFileReference) -> TraversalDirectory {
        TraversalDirectory { linkPolicy, mountPolicy in
            guard linkPolicy == .doNotFollow,
                  mountPolicy == .stayInRootScope
            else {
                return TraversalEnumeration(
                    entries: [],
                    issues: [.unsupportedMetadata]
                )
            }
            // The scanner times the listing, for a scan that measures its
            // stages, so its enumeration time is zero; the entries' time is
            // split out only for attribution.
            let clock = ContinuousClock()
            let children = index.children(of: identity)
            let materializationStartedAt = edgeAttribution.map { _ in clock.now }
            let entries: [TraversalEntry]
            if let edgeAttribution {
                var sample = NTFSEdgeMaterializationAttributionSnapshot(
                    edgeCount: 0,
                    clockReadCount: 0,
                    childNodeLookupNanoseconds: 0,
                    classificationNanoseconds: 0,
                    displayNameNanoseconds: 0,
                    comparisonNameNanoseconds: 0,
                    entryConstructionNanoseconds: 0
                )
                entries = try children.map { edge in
                    try attributedTraversalEntry(edge, sample: &sample)
                }
                edgeAttribution.record(sample)
            } else {
                // One buffer holds the folder's names, both forms, and its
                // entries share it.
                // simplified: the scratch grows by doubling, so a folder
                // allocates about log2 of its names' bytes times. Upgrade
                // path: size it from the folder's name lengths.
                var scratch = PackedNameScratch()
                let spans = children.map { edge in
                    edge.name.withUnsafeBufferPointer { scratch.append(utf16: $0) }
                }
                let names = scratch.buffer
                entries = try zip(children, spans).map { edge, span in
                    try traversalEntry(edge, name: DiscoveredName(packed: names, span: span))
                }
            }
            let materializationDuration =
                materializationStartedAt.map { $0.duration(to: clock.now) } ?? .zero
            return TraversalEnumeration(
                entries: entries,
                stageTimings: TraversalStageTimings(
                    directoryEnumeration: .zero,
                    adapterMetadata: materializationDuration
                )
            )
        }
    }

    private func traversalEntry(
        _ edge: NTFSSemanticEdge,
        name: DiscoveredName
    ) throws -> TraversalEntry {
        let adapted = try adaptedEdge(edge, name: name)
        let directory = adapted.traverses ? directory(edge.child) : nil
        return TraversalEntry(
            record: adapted.record,
            issues: adapted.issues,
            directory: directory,
            traversalIdentity: adapted.traversalIdentity
        )
    }

    /// Times each stage of one edge's entry, its two name forms included.
    /// simplified: developer attribution keeps a `String` and an array per
    /// entry, as the scan did before 2026-12-10, so its stages stay
    /// comparable with earlier runs; the scan and import pack names. Upgrade
    /// path: time the folder's packing as one stage.
    private func attributedTraversalEntry(
        _ edge: NTFSSemanticEdge,
        sample: inout NTFSEdgeMaterializationAttributionSnapshot
    ) throws -> TraversalEntry {
        var startedAt = DispatchTime.now().uptimeNanoseconds
        guard let node = index.node(for: edge.child) else {
            throw NTFSSemanticTraversalAdapterError.invalidIndex
        }
        var now = DispatchTime.now().uptimeNanoseconds
        let lookupNanoseconds = now - startedAt

        startedAt = now
        var kind: NodeKind = node.isDirectory ? .directory : .regularFile
        var flags: NodeFlags = []
        var issues: [EntryIssue] = []
        var traverses = node.isDirectory
        switch node.reparseState {
        case .ordinary, .metadataOnly:
            break
        case .symbolicLink, .junction:
            kind = .symbolicLink
            traverses = false
        case .volumeMount:
            kind = .directory
            flags.insert(.mountBoundary)
            issues.append(.mountBoundary)
            traverses = false
        case .cloudOrHSM:
            // Not an issue; traversed and counted locally (see classifyEdgeNode).
            flags.insert(.dataless)
        case .unsupportedNameSurrogate:
            kind = .other
            issues.append(.unsupportedMetadata)
            traverses = false
        }
        let identity = adaptedStorageIdentity(
            node,
            volumeSerialNumber: volumeSerialNumber
        )
        let reportedBytes = adaptedReportedBytes(node)
        now = DispatchTime.now().uptimeNanoseconds
        let classificationNanoseconds = now - startedAt

        startedAt = now
        let displayName = decodeNTFSDisplayName(
            edge.name,
            usesContiguousBuffer: usesContiguousDisplayNameDecoding
        )
        now = DispatchTime.now().uptimeNanoseconds
        let displayNameNanoseconds = now - startedAt

        startedAt = now
        let comparisonName = utf16LittleEndian(edge.name)
        now = DispatchTime.now().uptimeNanoseconds
        let comparisonNameNanoseconds = now - startedAt

        startedAt = now
        let record = DiscoveredEntry(
            displayName: displayName,
            comparisonName: comparisonName,
            kind: kind,
            reportedBytes: reportedBytes,
            storageIdentity: identity,
            flags: flags,
            inspectionIdentity: ntfsInspectionIdentity(node)
        )
        let directory = traverses ? directory(edge.child) : nil
        let entry = TraversalEntry(
            record: record,
            issues: issues,
            directory: directory,
            traversalIdentity: traverses ? identity : nil
        )
        now = DispatchTime.now().uptimeNanoseconds

        sample = NTFSEdgeMaterializationAttributionSnapshot(
            edgeCount: sample.edgeCount &+ 1,
            clockReadCount: sample.clockReadCount &+ 6,
            childNodeLookupNanoseconds:
                sample.childNodeLookupNanoseconds &+ lookupNanoseconds,
            classificationNanoseconds:
                sample.classificationNanoseconds &+ classificationNanoseconds,
            displayNameNanoseconds:
                sample.displayNameNanoseconds &+ displayNameNanoseconds,
            comparisonNameNanoseconds:
                sample.comparisonNameNanoseconds &+ comparisonNameNanoseconds,
            entryConstructionNanoseconds:
                sample.entryConstructionNanoseconds &+ (now - startedAt)
        )
        return entry
    }

    private func storageIdentity(
        _ node: NTFSSemanticNode
    ) -> StorageIdentity? {
        adaptedStorageIdentity(
            node,
            volumeSerialNumber: volumeSerialNumber
        )
    }

    /// Changes inside the scanned subtree, judged from presentation by the
    /// size-relevant rule. The volume's USN boundary no longer invalidates.
    private func invalidationSource() -> SnapshotInvalidationSource? {
        invalidation?()
    }

}

private struct AdaptedEdge {
    let record: DiscoveredEntry
    let issues: [EntryIssue]
    let traverses: Bool
    let traversalIdentity: StorageIdentity?
}

private func makeAdaptedEdge(
    index: NTFSSemanticIndex,
    volumeSerialNumber: UInt64,
    edge: NTFSSemanticEdge,
    name: DiscoveredName
) throws -> AdaptedEdge {
    guard let node = index.node(for: edge.child) else {
        throw NTFSSemanticTraversalAdapterError.invalidIndex
    }
    return makeAdaptedEdge(
        node: node,
        volumeSerialNumber: volumeSerialNumber,
        name: name
    )
}

/// What an edge's child node makes of it, without its names.
private struct EdgeClassification {
    let kind: NodeKind
    let flags: NodeFlags
    let issues: [EntryIssue]
    let traverses: Bool
    let identity: StorageIdentity?

    var traversalIdentity: StorageIdentity? { traverses ? identity : nil }
}

private func classifyEdgeNode(
    _ node: NTFSSemanticNode,
    volumeSerialNumber: UInt64
) -> EdgeClassification {
    var kind: NodeKind = node.isDirectory ? .directory : .regularFile
    var flags: NodeFlags = []
    var issues: [EntryIssue] = []
    var traverses = node.isDirectory

    switch node.reparseState {
    case .ordinary, .metadataOnly:
        break
    case .symbolicLink, .junction:
        kind = .symbolicLink
        traverses = false
    case .volumeMount:
        kind = .directory
        flags.insert(.mountBoundary)
        issues.append(.mountBoundary)
        traverses = false
    case .cloudOrHSM:
        // A placeholder is not a scan issue: it counts what it holds on
        // this volume, and a placeholder folder is traversed, because files
        // downloaded under it use local space and reading the MFT recalls nothing.
        flags.insert(.dataless)
    case .unsupportedNameSurrogate:
        kind = .other
        issues.append(.unsupportedMetadata)
        traverses = false
    }

    return EdgeClassification(
        kind: kind,
        flags: flags,
        issues: issues,
        traverses: traverses,
        identity: adaptedStorageIdentity(
            node,
            volumeSerialNumber: volumeSerialNumber
        )
    )
}

/// The edge's entry, with its name already made (packed by the caller).
private func makeAdaptedEdge(
    node: NTFSSemanticNode,
    volumeSerialNumber: UInt64,
    name: DiscoveredName
) -> AdaptedEdge {
    let classified = classifyEdgeNode(
        node,
        volumeSerialNumber: volumeSerialNumber
    )
    return AdaptedEdge(
        record: DiscoveredEntry(
            name: name,
            kind: classified.kind,
            reportedBytes: adaptedReportedBytes(node),
            storageIdentity: classified.identity,
            flags: classified.flags,
            inspectionIdentity: ntfsInspectionIdentity(node)
        ),
        issues: classified.issues,
        traverses: classified.traverses,
        traversalIdentity: classified.traversalIdentity
    )
}

package func decodeNTFSDisplayName(
    _ units: [UInt16],
    usesContiguousBuffer: Bool
) -> String {
    guard usesContiguousBuffer else {
        return String(decoding: units, as: UTF16.self)
    }
    return units.withUnsafeBufferPointer {
        String(decoding: $0, as: UTF16.self)
    }
}

private func adaptedReportedBytes(
    _ node: NTFSSemanticNode
) -> UInt64? {
    // A cloud or HSM placeholder's on-disk allocation is what it holds locally:
    // zero when dehydrated, its clusters when partly or fully downloaded.
    // An entry with no reparse point counts as the ordinary scan measures it:
    // a file by name, its unnamed data without named streams, and
    // a folder on its listing handle, its index without named streams.
    // A reparse point, which that scan opens, keeps every stream
    // and a folder's index.
    guard case .ordinary = node.reparseState else { return node.allocatedBytes }
    return node.isDirectory ? node.indexAllocatedBytes : node.unnamedDataAllocatedBytes
}

private func adaptedStorageIdentity(
    _ node: NTFSSemanticNode,
    volumeSerialNumber: UInt64
) -> StorageIdentity? {
    guard node.isDirectory || node.hardLinkCount > 1 else { return nil }
    return .hardLink(StorageObjectKey(
        scope: VolumeScopeID(high: volumeSerialNumber, low: 0),
        object: node.identity.rawValue
    ))
}

/// The object's `FILE_ID_INFO` identity on NTFS: the 64-bit file reference,
/// high half zero (as `NTFSPathIdentity.matches` compares it).
private func ntfsInspectionIdentity(
    _ node: NTFSSemanticNode
) -> AdapterInspectionIdentity {
    AdapterInspectionIdentity(high: 0, low: node.identity.rawValue)
}

private func utf16LittleEndian(_ units: [UInt16]) -> [UInt8] {
    var result: [UInt8] = []
    result.reserveCapacity(units.count * 2)
    for unit in units {
        result.append(UInt8(truncatingIfNeeded: unit))
        result.append(UInt8(truncatingIfNeeded: unit >> 8))
    }
    return result
}
