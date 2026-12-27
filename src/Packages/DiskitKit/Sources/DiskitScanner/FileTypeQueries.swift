public enum FileTypeCanonicalizer {
    public static let noType = "no type"

    private static let aliases: [String: String] = [
        "jpeg": "jpg",
        "jpe": "jpg",
        "tif": "tiff",
        "htm": "html",
        "yml": "yaml",
        "mpg": "mpeg",
        "mpe": "mpeg",
        "md": "markdown",
    ]

    public static func canonicalType(forBasename basename: String) -> String {
        guard !basename.isEmpty,
              basename.first != ".",
              basename.last != ".",
              let dot = basename.lastIndex(of: ".") else {
            return noType
        }
        let extensionStart = basename.index(after: dot)
        guard extensionStart != basename.endIndex else { return noType }
        let value = String(basename[extensionStart...]).lowercased()
        return aliases[value] ?? value
    }

    /// `canonicalType(forBasename:)` of a stored name, read from its bytes in
    /// place when they are ASCII, where each byte is one `Character` and
    /// lowercasing is ASCII's; any other name is decoded first.
    /// simplified: a name with a non-ASCII byte makes a `String`, an
    /// allocation per such name over 15 bytes in each index build or region
    /// walk. Upgrade path: find the extension's "." by grapheme rules on the
    /// bytes, or keep each name's type by `NameID`.
    static func canonicalType(ofName id: NameID, in arena: NameArena) -> String {
        guard arena.contains(id) else { return noType }
        let index = Int(id.rawValue)
        return arena.withDisplayBytes(index) { bytes in
            guard !bytes.contains(where: { $0 >= 0x80 }) else {
                return canonicalType(forBasename: String(decoding: bytes, as: UTF8.self))
            }
            let dot = UInt8(ascii: ".")
            guard let first = bytes.first, first != dot, bytes.last != dot,
                  let position = bytes.lastIndex(of: dot) else {
                return noType
            }
            let value = String(
                decoding: UnsafeBufferPointer(rebasing: bytes[(position + 1)...]),
                as: UTF8.self
            ).lowercased()
            return aliases[value] ?? value
        }
    }
}

public struct FileTypeQuery: Sendable {
    public let scan: ScanID
    public let root: NodeID
    public let representedNodes: [NodeID]

    public init(
        scan: ScanID,
        root: NodeID,
        representedNodes: [NodeID] = []
    ) {
        self.scan = scan
        self.root = root
        self.representedNodes = representedNodes
    }
}

public struct FileTypeRow: Hashable, Sendable {
    public let type: String
    public let allocatedBytes: UInt64

    public init(type: String, allocatedBytes: UInt64) {
        self.type = type
        self.allocatedBytes = allocatedBytes
    }

    public func percentage(of totalAllocatedBytes: UInt64) -> Double {
        guard totalAllocatedBytes > 0 else { return 0 }
        return Double(allocatedBytes) / Double(totalAllocatedBytes) * 100
    }
}

/// The canonical types represented by one bounded hierarchy-projection region.
/// A collapsed container can represent more than one type.
public struct FileTypeRegionMapping: Hashable, Sendable {
    public let node: NodeID
    public let types: [String]

    public init(node: NodeID, types: [String]) {
        self.node = node
        self.types = types
    }
}

/// File counts include zero-contribution aliases; bytes count only owned contributions.
public struct FileTypeTotal: Hashable, Sendable {
    public let type: String
    public let bytes: UInt64
    public let count: UInt64
    public init(type: String, bytes: UInt64, count: UInt64) {
        self.type = type; self.bytes = bytes; self.count = count
    }
}
public struct FileTypeSummary: Sendable {
    public let hierarchyBytes: UInt64
    public let incomplete: Bool
    public let rows: [FileTypeTotal]
    public init(hierarchyBytes: UInt64, incomplete: Bool, rows: [FileTypeTotal]) {
        self.hierarchyBytes = hierarchyBytes; self.incomplete = incomplete; self.rows = rows
    }
}
public struct FileTypeRegionSummary: Sendable {
    public let node: NodeID
    public let rows: [FileTypeTotal]
    public init(node: NodeID, rows: [FileTypeTotal]) { self.node = node; self.rows = rows }
}

public struct FileTypeHistogram: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let root: NodeID
    public let totalAllocatedBytes: UInt64
    public let rows: [FileTypeRow]
    public let regionMappings: [FileTypeRegionMapping]
    public let summary: FileTypeSummary?
    public let regionSummaries: [FileTypeRegionSummary]

    public init(
        scan: ScanID,
        revision: Revision,
        root: NodeID,
        totalAllocatedBytes: UInt64,
        rows: [FileTypeRow],
        regionMappings: [FileTypeRegionMapping],
        summary: FileTypeSummary? = nil,
        regionSummaries: [FileTypeRegionSummary] = []
    ) {
        self.scan = scan
        self.revision = revision
        self.root = root
        self.totalAllocatedBytes = totalAllocatedBytes
        self.rows = rows
        self.regionMappings = regionMappings
        self.summary = summary; self.regionSummaries = regionSummaries
    }
}

struct FileTypeCacheKey: Hashable, Sendable {
    let scan: ScanID
    let root: NodeID
}

struct CachedFileTypeHistogram: Sendable {
    let representedNodes: [NodeID]
    let value: FileTypeHistogram
    let access: UInt64
}

/// Shared by a tracked worker and the requests awaiting it, so that a request
/// can still tell, once the key's entry has changed or gone, that a same-key
/// request replaced its worker. Read and written only on the `ScanService`
/// actor.
final class FileTypeSupersession: @unchecked Sendable {
    var superseded = false
}

struct InFlightFileTypeHistogram: Sendable {
    let generation: UInt64
    let representedNodes: [NodeID]
    let task: Task<FileTypeHistogram, Error>
    let access: UInt64
    let supersession: FileTypeSupersession
}

package struct FileTypeQueryDiagnostics: Equatable, Sendable {
    package let completedCount: Int
    package let inFlightCount: Int
    package let aggregationCount: UInt64
}

extension ScanService {
    public func fileTypeHistogram(
        _ query: FileTypeQuery
    ) async throws -> FileTypeHistogram {
        try Task.checkCancellation()
        guard query.representedNodes.count <= TreeStore.presentationItemLimit else {
            throw QueryError.invalidQuery
        }
        let representedNodes = Array(Set(query.representedNodes)).sorted()
        let key = FileTypeCacheKey(scan: query.scan, root: query.root)
        let access = nextFileTypeAccess()

        if let cached = fileTypeHistograms[key],
           cached.representedNodes == representedNodes {
            fileTypeHistograms[key] = CachedFileTypeHistogram(
                representedNodes: cached.representedNodes,
                value: cached.value,
                access: access
            )
            return cached.value
        }
        if let existing = inFlightFileTypeHistograms[key],
           existing.representedNodes == representedNodes {
            inFlightFileTypeHistograms[key] = InFlightFileTypeHistogram(
                generation: existing.generation,
                representedNodes: existing.representedNodes,
                task: existing.task,
                access: access,
                supersession: existing.supersession
            )
            return try await finishFileTypeHistogram(
                key: key,
                generation: existing.generation,
                representedNodes: representedNodes,
                task: existing.task,
                supersession: existing.supersession
            )
        }

        let snapshot = try await queryTree(for: query.scan)
        await suspensionProbe?(.fileTypeTreeRead)
        guard snapshot.state == .completed || snapshot.state == .stale else {
            throw QueryError.unavailableRevision
        }
        guard snapshot.contains(query.root) else {
            throw QueryError.unknownNode
        }
        for node in representedNodes
        where !snapshot.contains(node) {
            throw QueryError.unknownNode
        }

        // An identical request may have finished or started this work during
        // the awaits above: start over to take its result or join its worker.
        if fileTypeHistograms[key]?.representedNodes == representedNodes
            || inFlightFileTypeHistograms[key]?.representedNodes == representedNodes {
            return try await fileTypeHistogram(query)
        }
        if inFlightFileTypeHistograms.count >= Self.fileTypeCacheLimit,
           let oldest = inFlightFileTypeHistograms
            .filter({ $0.key != key })
            .min(by: { $0.value.access < $1.value.access }) {
            oldest.value.task.cancel()
            inFlightFileTypeHistograms.removeValue(forKey: oldest.key)
        }
        // The key's tracked worker serves other represented nodes: cancel it
        // before it is replaced, and have its requests ask again.
        if let superseded = inFlightFileTypeHistograms[key] {
            superseded.task.cancel()
            superseded.supersession.superseded = true
        }
        let generation = fileTypeAggregationCount
        fileTypeAggregationCount &+= 1
        precondition(fileTypeAggregationCount != 0, "file type aggregation count exhausted")
        let task = Task.detached(priority: .userInitiated) { [suspensionProbe] in
            await suspensionProbe?(.fileTypeWorkerStarted)
            return try FileTypeAggregator.aggregate(
                snapshot: snapshot,
                root: query.root,
                representedNodes: representedNodes
            )
        }
        let supersession = FileTypeSupersession()
        inFlightFileTypeHistograms[key] = InFlightFileTypeHistogram(
            generation: generation,
            representedNodes: representedNodes,
            task: task,
            access: access,
            supersession: supersession
        )
        return try await finishFileTypeHistogram(
            key: key,
            generation: generation,
            representedNodes: representedNodes,
            task: task,
            supersession: supersession
        )
    }

    package func fileTypeQueryDiagnostics() -> FileTypeQueryDiagnostics {
        FileTypeQueryDiagnostics(
            completedCount: fileTypeHistograms.count,
            inFlightCount: inFlightFileTypeHistograms.count,
            aggregationCount: fileTypeAggregationCount
        )
    }

    func discardFileTypeQueries() {
        for entry in inFlightFileTypeHistograms.values { entry.task.cancel() }
        inFlightFileTypeHistograms.removeAll(keepingCapacity: false)
        fileTypeHistograms.removeAll(keepingCapacity: false)
    }

    func retainFileTypeQueriesForStaleSnapshot(
        scan: ScanID,
        revision: Revision
    ) {
        let inFlightKeys = inFlightFileTypeHistograms.keys.filter {
            $0.scan == scan
        }
        for key in inFlightKeys {
            inFlightFileTypeHistograms[key]?.task.cancel()
            inFlightFileTypeHistograms.removeValue(forKey: key)
        }
        let completedKeys = fileTypeHistograms.keys.filter { $0.scan == scan }
        for key in completedKeys {
            guard let entry = fileTypeHistograms[key] else { continue }
            let value = entry.value
            fileTypeHistograms[key] = CachedFileTypeHistogram(
                representedNodes: entry.representedNodes,
                value: FileTypeHistogram(
                    scan: value.scan,
                    revision: revision,
                    root: value.root,
                    totalAllocatedBytes: value.totalAllocatedBytes,
                    rows: value.rows,
                    regionMappings: value.regionMappings,
                    summary: value.summary, regionSummaries: value.regionSummaries
                ),
                access: entry.access
            )
        }
    }

    private func finishFileTypeHistogram(
        key: FileTypeCacheKey,
        generation: UInt64,
        representedNodes: [NodeID],
        task: Task<FileTypeHistogram, Error>,
        supersession: FileTypeSupersession
    ) async throws -> FileTypeHistogram {
        do {
            let value = try await task.value
            let currentStore: TreeStore
            do {
                currentStore = try store(for: key.scan)
            } catch {
                if inFlightFileTypeHistograms[key]?.generation == generation {
                    inFlightFileTypeHistograms.removeValue(forKey: key)
                }
                throw QueryError.unavailableRevision
            }
            let currentState = await currentStore.state
            guard (currentState == .completed || currentState == .stale),
                  await currentStore.revision == value.revision else {
                if inFlightFileTypeHistograms[key]?.generation == generation {
                    inFlightFileTypeHistograms.removeValue(forKey: key)
                }
                throw QueryError.unavailableRevision
            }
            guard inFlightFileTypeHistograms[key]?.generation == generation else {
                return value
            }
            inFlightFileTypeHistograms.removeValue(forKey: key)
            while fileTypeHistograms.count >= Self.fileTypeCacheLimit,
                  let oldest = fileTypeHistograms
                    .filter({ $0.key != key })
                    .min(by: { $0.value.access < $1.value.access }) {
                fileTypeHistograms.removeValue(forKey: oldest.key)
            }
            fileTypeHistograms[key] = CachedFileTypeHistogram(
                representedNodes: representedNodes,
                value: value,
                access: nextFileTypeAccess()
            )
            return value
        } catch {
            if inFlightFileTypeHistograms[key]?.generation == generation {
                inFlightFileTypeHistograms.removeValue(forKey: key)
            }
            guard supersession.superseded, error is CancellationError, !Task.isCancelled else {
                throw error
            }
            // A same-key request replaced this request's worker; the request
            // itself was not cancelled, so it asks again. It first waits until
            // the newest worker tracked for the key has settled. A waiting
            // request therefore cancels no running worker, and of the requests
            // that then ask again the last to start a worker keeps it, so
            // each round answers at least one request and the retries end.
            var waited = generation
            while let current = inFlightFileTypeHistograms[key], current.generation != waited {
                waited = current.generation
                _ = await current.task.result
            }
            return try await fileTypeHistogram(FileTypeQuery(
                scan: key.scan,
                root: key.root,
                representedNodes: representedNodes
            ))
        }
    }

    private func nextFileTypeAccess() -> UInt64 {
        let value = nextFileTypeAccessValue
        nextFileTypeAccessValue &+= 1
        precondition(nextFileTypeAccessValue != 0, "file type cache access space exhausted")
        return value
    }
}

package enum FileTypeAggregator {
    package static func aggregate(
        snapshot: TreeSnapshot,
        root: NodeID,
        representedNodes: [NodeID],
        // For tests: receives the number of region-total updates made.
        regionOperations report: ((Int) -> Void)? = nil
    ) throws -> FileTypeHistogram {
        try Task.checkCancellation()
        let rootIndex = Int(root.rawValue)
        guard snapshot.contains(root) else {
            throw QueryError.unknownNode
        }
        let represented = Set(representedNodes)
        var bytesByType: [String: UInt64] = [:]
        var countsByType: [String: UInt64] = [:]
        // Each represented node met, with the index of the region enclosing it.
        var regions: [(node: NodeID, enclosing: Int?)] = []
        var regionTotals: [[String: FileTypeTotal]] = []
        var total: UInt64 = 0
        // Each node carries the index of its nearest region, itself included.
        var stack: [(node: NodeID, region: Int?)] = [(root, nil)]
        var visited = 0
        var regionOperations = 0

        while let (node, enclosing) = stack.popLast() {
            visited += 1
            if visited & 0x3ff == 0 { try Task.checkCancellation() }
            let record = snapshot.records[Int(node.rawValue)]
            var region = enclosing
            if represented.contains(node) {
                region = regions.count
                regions.append((node, enclosing))
                regionTotals.append([:])
            }
            snapshot.appendChildren(of: node, to: &stack) { ($0, region) }
            guard record.kind == .regularFile else { continue }

            let type = FileTypeCanonicalizer.canonicalType(
                ofName: record.name,
                in: snapshot.nameArena
            )
            let current = bytesByType[type, default: 0]
            let typeSum = current.addingReportingOverflow(record.contributedBytes)
            guard !typeSum.overflow else { throw QueryError.arithmeticOverflow }
            bytesByType[type] = typeSum.partialValue
            countsByType[type, default: 0] += 1
            let totalSum = total.addingReportingOverflow(record.contributedBytes)
            guard !totalSum.overflow else { throw QueryError.arithmeticOverflow }
            total = totalSum.partialValue

            if let region {
                regionOperations += 1
                let previous = regionTotals[region][type]
                // Region sums are subsets of the checked whole-scope total.
                regionTotals[region][type] = FileTypeTotal(type: type,
                    bytes: (previous?.bytes ?? 0) + record.contributedBytes,
                    count: (previous?.count ?? 0) + 1)
            }
        }
        // A region is met after the region enclosing it, so adding from the
        // last back gives every region the totals of the regions inside it.
        for index in regions.indices.reversed() {
            try Task.checkCancellation()
            guard let enclosing = regions[index].enclosing else { continue }
            for (type, inner) in regionTotals[index] {
                regionOperations += 1
                let previous = regionTotals[enclosing][type]
                regionTotals[enclosing][type] = FileTypeTotal(type: type,
                    bytes: (previous?.bytes ?? 0) + inner.bytes,
                    count: (previous?.count ?? 0) + inner.count)
            }
        }
        let totalsByRegion = Dictionary(
            uniqueKeysWithValues: zip(regions.map(\.node), regionTotals))
        report?(regionOperations)
        try Task.checkCancellation()

        let rows = bytesByType.map {
            FileTypeRow(type: $0.key, allocatedBytes: $0.value)
        }.sorted {
            if $0.allocatedBytes != $1.allocatedBytes {
                return $0.allocatedBytes > $1.allocatedBytes
            }
            return $0.type < $1.type
        }
        let rowTotal = try rows.reduce(UInt64(0)) { partial, row in
            let sum = partial.addingReportingOverflow(row.allocatedBytes)
            guard !sum.overflow else { throw QueryError.arithmeticOverflow }
            return sum.partialValue
        }
        guard rowTotal == total else { throw QueryError.arithmeticOverflow }
        let mappings = representedNodes.compactMap { node -> FileTypeRegionMapping? in
            guard let totals = totalsByRegion[node], !totals.isEmpty else { return nil }
            return FileTypeRegionMapping(node: node, types: totals.keys.sorted())
        }
        return FileTypeHistogram(
            scan: snapshot.scan,
            revision: snapshot.revision,
            root: root,
            totalAllocatedBytes: total,
            rows: rows,
            regionMappings: mappings,
            summary: FileTypeSummary(hierarchyBytes: snapshot.records[rootIndex].aggregateBytes,
                incomplete: snapshot.records[rootIndex].lifecycle != .complete
                    || snapshot.records[rootIndex].completeness != .complete,
                rows: rows.map { FileTypeTotal(type: $0.type, bytes: $0.allocatedBytes,
                    count: countsByType[$0.type, default: 0]) }),
            regionSummaries: representedNodes.map { node in
                FileTypeRegionSummary(node: node,
                    rows: (totalsByRegion[node] ?? [:]).values.sorted { $0.type < $1.type })
            }
        )
    }
}
