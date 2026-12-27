public enum NTFSSemanticIndexError: Error, Equatable, Sendable {
    case recordNumberMismatch(expected: UInt64, actual: UInt32?)
    case duplicateRecord(UInt64)
    case missingBaseRecord(NTFSFileReference)
    case invalidBaseRecord(NTFSFileReference)
    case unlistedExtension(NTFSFileReference)
    case missingAttributeListExtension(NTFSFileReference)
    case missingListedAttribute(record: NTFSFileReference, instance: UInt16)
    case nonresidentAttributeList(NTFSFileReference)
    case conflictingStandardInformation(NTFSFileReference)
    case malformedReparseValue(NTFSFileReference)
    case reparseFlagWithoutValue(NTFSFileReference)
    case reparseValueWithoutFlag(NTFSFileReference)
    case malformedMountPointValue(NTFSFileReference)
    case conflictingReparsePoint(NTFSFileReference)
    case invalidStream(NTFSFileReference)
    case arithmeticOverflow(NTFSFileReference)
    case missingNamespaceParent(child: NTFSFileReference, parent: NTFSFileReference)
    case invalidNamespaceReference(child: NTFSFileReference, parent: NTFSFileReference)
    case duplicateNamespaceEdge(
        parent: NTFSFileReference,
        name: [UInt16],
        firstChild: NTFSFileReference,
        firstNamespace: UInt8,
        duplicateChild: NTFSFileReference,
        duplicateNamespace: UInt8
    )
    case namespaceCycle(NTFSFileReference)
    case missingRoot(NTFSFileReference)
    case missingPathComponent(parent: NTFSFileReference, name: [UInt16])
    case ambiguousPathComponent(parent: NTFSFileReference, name: [UInt16])
    case invalidAbsolutePath
}

public enum NTFSReparseState: Equatable, Sendable {
    case ordinary
    case symbolicLink(tag: UInt32)
    case junction(tag: UInt32)
    case volumeMount(tag: UInt32)
    case cloudOrHSM(tag: UInt32?)
    case unsupportedNameSurrogate(tag: UInt32)
    case metadataOnly(tag: UInt32)
}

public struct NTFSSemanticEdge: Equatable, Sendable {
    public let parent: NTFSFileReference
    public let child: NTFSFileReference
    public let name: [UInt16]
    public let namespace: UInt8
    public let ownsAllocation: Bool
}

public struct NTFSSemanticNode: Equatable, Sendable {
    public let identity: NTFSFileReference
    public let isDirectory: Bool
    public let hardLinkCount: UInt16
    /// Every data stream's allocation, and a folder's index allocation.
    public let allocatedBytes: UInt64
    /// The unnamed data stream's allocation alone (0 without one).
    public let unnamedDataAllocatedBytes: UInt64
    /// A folder's index allocation alone, without its named data streams:
    /// what its handle's standard query reports (0 for a file).
    public let indexAllocatedBytes: UInt64
    public let logicalBytes: UInt64
    public let fileAttributes: UInt32
    public let reparseState: NTFSReparseState
    public let extensionRecords: [NTFSFileReference]
}

public struct NTFSSemanticSubtree: Equatable, Sendable {
    public let root: NTFSFileReference
    public let nodes: [NTFSSemanticNode]
    public let edges: [NTFSSemanticEdge]
}

public struct NTFSSemanticIndex: Equatable, Sendable {
    public let nodes: [NTFSSemanticNode]
    public let edges: [NTFSSemanticEdge]
    private let nodeIndicesByIdentity: NodeLookup
    // Edges grouped by parent, each parent's edges in their `edges` order.
    // This is `edges` itself when each parent's edges are already contiguous,
    // as the builder emits them.
    private let groupedEdges: [NTFSSemanticEdge]
    private let childRanges: [NTFSFileReference: Range<Int>]
    // The node index of each grouped edge's child, or -1 without a node.
    private let groupedChildNodes: [Int]
    // Every edge's parent and child has a node.
    private let isClosed: Bool
    // `edges` is grouped, and the index is closed.
    private let isGroupedAndClosed: Bool
    /// One `duplicateNamespaceEdge` per same-name pair the build found, in
    /// edge order. Both edges of each pair stay in `edges`.
    package let namespaceConflicts: [NTFSSemanticIndexError]

    public init(nodes: [NTFSSemanticNode], edges: [NTFSSemanticEdge]) {
        self.init(
            nodes: nodes,
            edges: edges,
            nodeIndicesByIdentity: NodeLookup(nodes)
        )
    }

    fileprivate init(
        nodes: [NTFSSemanticNode],
        edges: [NTFSSemanticEdge],
        nodeIndicesByIdentity: NodeLookup,
        namespaceConflicts: [NTFSSemanticIndexError] = []
    ) {
        self.nodes = nodes
        self.edges = edges
        self.nodeIndicesByIdentity = nodeIndicesByIdentity
        self.namespaceConflicts = namespaceConflicts
        var directoryCount = 0
        for node in nodes where node.isDirectory { directoryCount += 1 }
        var ranges: [NTFSFileReference: Range<Int>] = [:]
        ranges.reserveCapacity(directoryCount)
        var contiguous = true
        var start = 0
        while start < edges.count {
            let parent = edges[start].parent
            var end = start + 1
            while end < edges.count, edges[end].parent == parent { end += 1 }
            guard ranges.updateValue(start..<end, forKey: parent) == nil else {
                contiguous = false
                break
            }
            start = end
        }
        var grouped = edges
        if !contiguous {
            var parents: [NTFSFileReference] = []
            var members: [NTFSFileReference: [Int]] = [:]
            for index in edges.indices {
                let parent = edges[index].parent
                if members[parent] == nil { parents.append(parent) }
                members[parent, default: []].append(index)
            }
            grouped = []
            grouped.reserveCapacity(edges.count)
            ranges = [:]
            ranges.reserveCapacity(parents.count)
            for parent in parents {
                let lower = grouped.count
                for index in members[parent] ?? [] { grouped.append(edges[index]) }
                ranges[parent] = lower..<grouped.count
            }
        }
        var closed = true
        var childNodes: [Int] = []
        childNodes.reserveCapacity(grouped.count)
        for edge in grouped {
            let child = nodeIndicesByIdentity.index(of: edge.child, in: nodes) ?? -1
            if child < 0 { closed = false }
            childNodes.append(child)
        }
        if closed {
            for parent in ranges.keys
            where nodeIndicesByIdentity.index(of: parent, in: nodes) == nil {
                closed = false
                break
            }
        }
        groupedEdges = grouped
        childRanges = ranges
        groupedChildNodes = childNodes
        isClosed = closed
        isGroupedAndClosed = contiguous && closed
    }

    /// Whether every edge's parent and child has a node.
    package var hasNodesForAllEdgeEndpoints: Bool { isClosed }

    public func node(for identity: NTFSFileReference) -> NTFSSemanticNode? {
        guard let index = nodeIndicesByIdentity.index(of: identity, in: nodes) else {
            return nil
        }
        return nodes[index]
    }

    fileprivate func nodeIndex(for identity: NTFSFileReference) -> Int? {
        nodeIndicesByIdentity.index(of: identity, in: nodes)
    }

    /// Depth-first in node order, children in edge order: the first node
    /// met again while still open is the reported cycle.
    func validateAcyclic(isCancelled: () -> Bool = { false }) throws {
        var states = [UInt8](repeating: 0, count: nodes.count)
        var stack: [(next: Int, end: Int, node: Int)] = []
        var steps = 0
        func open(_ node: Int) {
            states[node] = 1
            let range = childRanges[nodes[node].identity] ?? 0..<0
            stack.append((range.lowerBound, range.upperBound, node))
        }
        for root in nodes.indices where states[root] == 0 {
            open(root)
            while !stack.isEmpty {
                steps &+= 1
                if steps & 0xFFFF == 0, isCancelled() { throw CancellationError() }
                let top = stack.count - 1
                let position = stack[top].next
                guard position < stack[top].end else {
                    states[stack[top].node] = 2
                    stack.removeLast()
                    continue
                }
                stack[top].next = position + 1
                let child = groupedChildNodes[position]
                guard child >= 0 else { continue }
                switch states[child] {
                case 2:
                    continue
                case 1:
                    throw NTFSSemanticIndexError.namespaceCycle(
                        nodes[child].identity
                    )
                default:
                    open(child)
                }
            }
        }
    }

    public func children(
        of identity: NTFSFileReference
    ) -> ArraySlice<NTFSSemanticEdge> {
        guard let range = childRanges[identity] else { return [] }
        return groupedEdges[range]
    }

    /// The children of `identity`, each with its child's node (nil when the
    /// child has none), without a lookup per child.
    package func childEntries(
        of identity: NTFSFileReference
    ) -> ChildEntries {
        guard let range = childRanges[identity] else {
            return ChildEntries(index: self, range: 0..<0)
        }
        return ChildEntries(index: self, range: range)
    }

    /// One child entry by its position in a `ChildEntries` collection.
    package func childEntry(
        at position: Int
    ) -> (edge: NTFSSemanticEdge, node: NTFSSemanticNode?) {
        let child = groupedChildNodes[position]
        return (groupedEdges[position], child < 0 ? nil : nodes[child])
    }

    package struct ChildEntries: RandomAccessCollection, Sendable {
        let index: NTFSSemanticIndex
        let range: Range<Int>

        package var startIndex: Int { range.lowerBound }
        package var endIndex: Int { range.upperBound }

        package subscript(
            position: Int
        ) -> (edge: NTFSSemanticEdge, node: NTFSSemanticNode?) {
            let child = index.groupedChildNodes[position]
            return (
                index.groupedEdges[position],
                child < 0 ? nil : index.nodes[child]
            )
        }
    }

    /// Which nodes are reachable from `rootIndex`; nil unless the index is
    /// grouped and closed.
    private func reachableNodes(
        from rootIndex: Int,
        isCancelled: () -> Bool
    ) throws -> [Bool]? {
        guard isGroupedAndClosed else { return nil }
        var reachable = [Bool](repeating: false, count: nodes.count)
        reachable[rootIndex] = true
        var pending = [rootIndex]
        var steps = 0
        while let parent = pending.popLast() {
            steps &+= 1
            if steps & 0xFFFF == 0, isCancelled() { throw CancellationError() }
            guard let range = childRanges[nodes[parent].identity] else {
                continue
            }
            for position in range {
                let child = groupedChildNodes[position]
                if !reachable[child] {
                    reachable[child] = true
                    pending.append(child)
                }
            }
        }
        return reachable
    }

    public func subtree(
        root: NTFSFileReference,
        isCancelled: () -> Bool = { false }
    ) throws -> NTFSSemanticSubtree {
        guard let rootIndex = nodeIndex(for: root) else {
            throw NTFSSemanticIndexError.missingRoot(root)
        }
        if let reachable = try reachableNodes(from: rootIndex, isCancelled: isCancelled) {
            if let conflict = namespaceConflict(where: {
                nodeIndex(for: $0).map { reachable[$0] } ?? false
            }) {
                throw conflict
            }
            // Grouped and closed: `groupedEdges` is `edges`, and every
            // parent and child has a node index.
            let selectedNodes = nodes.indices.compactMap {
                reachable[$0] ? nodes[$0] : nil
            }
            var owned = [Bool](repeating: false, count: nodes.count)
            var projectedEdges: [NTFSSemanticEdge] = []
            var currentParent: NTFSFileReference?
            var parentReachable = false
            for position in edges.indices {
                if position & 0xFFFF == 0, isCancelled() { throw CancellationError() }
                let edge = edges[position]
                if edge.parent != currentParent {
                    currentParent = edge.parent
                    parentReachable = nodeIndex(for: edge.parent)
                        .map { reachable[$0] } ?? false
                }
                let child = groupedChildNodes[position]
                guard parentReachable, reachable[child] else { continue }
                projectedEdges.append(NTFSSemanticEdge(
                    parent: edge.parent,
                    child: edge.child,
                    name: edge.name,
                    namespace: edge.namespace,
                    ownsAllocation: !owned[child]
                ))
                owned[child] = true
            }
            return NTFSSemanticSubtree(
                root: root,
                nodes: selectedNodes,
                edges: projectedEdges
            )
        }
        var reachable: Set<NTFSFileReference> = [root]
        var pending = [root]
        var steps = 0
        while let parent = pending.popLast() {
            steps &+= 1
            if steps & 0xFFFF == 0, isCancelled() { throw CancellationError() }
            for edge in children(of: parent) {
                if reachable.insert(edge.child).inserted {
                    pending.append(edge.child)
                }
            }
        }
        if let conflict = namespaceConflict(where: reachable.contains) {
            throw conflict
        }
        let selectedNodes = nodes.filter { reachable.contains($0.identity) }
        let selectedEdges = edges.filter {
            reachable.contains($0.parent) && reachable.contains($0.child)
        }
        var ownedChildren: Set<NTFSFileReference> = []
        let projectedEdges = selectedEdges.map {
            NTFSSemanticEdge(
                parent: $0.parent,
                child: $0.child,
                name: $0.name,
                namespace: $0.namespace,
                ownsAllocation: ownedChildren.insert($0.child).inserted
            )
        }
        return NTFSSemanticSubtree(
            root: root,
            nodes: selectedNodes,
            edges: projectedEdges
        )
    }

    /// The first recorded same-name pair whose directory `isInside` accepts.
    private func namespaceConflict(
        where isInside: (NTFSFileReference) -> Bool
    ) -> NTFSSemanticIndexError? {
        namespaceConflicts.first {
            guard case let .duplicateNamespaceEdge(parent, _, _, _, _, _) = $0
            else { return false }
            return isInside(parent)
        }
    }

    /// Fails as `subtree(root:)` would on a same-name pair under `root`, for
    /// callers that use the index whole instead of projecting it.
    // simplified: projects the whole tree to decide, O(nodes + edges), but
    // only when the build recorded a pair; a parent walk from each pair's
    // directory would be cheaper if pairs become common.
    package func validateNamespace(under root: NTFSFileReference) throws {
        guard !namespaceConflicts.isEmpty else { return }
        _ = try subtree(root: root)
    }

    public func projectedIndex(
        root: NTFSFileReference,
        isCancelled: () -> Bool = { false }
    ) throws -> NTFSSemanticIndex {
        let selected = try subtree(root: root, isCancelled: isCancelled)
        return NTFSSemanticIndex(
            nodes: selected.nodes,
            edges: selected.edges
        )
    }

    public func resolve(
        from root: NTFSFileReference,
        components: [[UInt16]]
    ) throws -> NTFSFileReference {
        guard node(for: root) != nil else {
            throw NTFSSemanticIndexError.missingRoot(root)
        }
        if components.isEmpty { return root }
        var current = root
        for component in components {
            let matches = children(of: current).filter {
                $0.name == component
            }
            guard let match = matches.first else {
                throw NTFSSemanticIndexError.missingPathComponent(
                    parent: current,
                    name: component
                )
            }
            guard matches.count == 1 else {
                throw NTFSSemanticIndexError.ambiguousPathComponent(
                    parent: current,
                    name: component
                )
            }
            current = match.child
        }
        return current
    }
}

/// Node index by identity. NTFS record numbers are dense MFT slots, so a
/// table indexed by record number replaces hashing; sparse or repeated
/// record numbers keep a dictionary, whose last entry wins as before.
fileprivate struct NodeLookup: Equatable, Sendable {
    private let table: [Int32]
    private let dictionary: [NTFSFileReference: Int]

    init(_ nodes: [NTFSSemanticNode]) {
        var maximum: UInt64 = 0
        for node in nodes { maximum = max(maximum, node.identity.recordNumber) }
        if nodes.count < Int(Int32.max),
           maximum < UInt64(max(1_024, nodes.count * 4)) {
            var table = [Int32](repeating: -1, count: Int(maximum) + 1)
            var unique = true
            for index in nodes.indices {
                let slot = Int(nodes[index].identity.recordNumber)
                guard table[slot] < 0 else {
                    unique = false
                    break
                }
                table[slot] = Int32(index)
            }
            if unique {
                self.table = table
                dictionary = [:]
                return
            }
        }
        var dictionary: [NTFSFileReference: Int] = [:]
        dictionary.reserveCapacity(nodes.count)
        for index in nodes.indices {
            dictionary[nodes[index].identity] = index
        }
        table = []
        self.dictionary = dictionary
    }

    func index(
        of identity: NTFSFileReference,
        in nodes: [NTFSSemanticNode]
    ) -> Int? {
        guard !table.isEmpty else { return dictionary[identity] }
        let number = identity.recordNumber
        guard number < UInt64(table.count) else { return nil }
        let index = Int(table[Int(number)])
        guard index >= 0, nodes[index].identity == identity else { return nil }
        return index
    }
}

/// Input position by record number, dense for the usual MFT order.
fileprivate struct RecordTable {
    private var table: [Int32]
    private var dictionary: [UInt64: Int] = [:]

    init(_ input: [CompactRecord]) {
        var maximum: UInt64 = 0
        for record in input { maximum = max(maximum, record.recordNumber) }
        if input.count < Int(Int32.max),
           maximum < UInt64(max(1_024, input.count * 4)) {
            table = [Int32](repeating: -1, count: Int(maximum) + 1)
        } else {
            table = []
            dictionary.reserveCapacity(input.count)
        }
    }

    /// False when the record number is already present.
    mutating func insert(_ index: Int, for number: UInt64) -> Bool {
        guard !table.isEmpty else {
            return dictionary.updateValue(index, forKey: number) == nil
        }
        let slot = Int(number)
        guard table[slot] < 0 else { return false }
        table[slot] = Int32(index)
        return true
    }

    subscript(number: UInt64) -> Int? {
        guard !table.isEmpty else { return dictionary[number] }
        guard number < UInt64(table.count) else { return nil }
        let index = Int(table[Int(number)])
        return index < 0 ? nil : index
    }
}

public struct NTFSSemanticAbsolutePath: Equatable, Sendable {
    public let driveRoot: String
    public let components: [[UInt16]]

    public init(_ path: String) throws {
        try self.init(utf16: Array(path.utf16))
    }

    /// Takes the path's UTF-16 units as Windows reports them, so a component
    /// with an unpaired surrogate, which a `String` would repair to U+FFFD,
    /// keeps the raw spelling its MFT name has.
    public init(utf16 units: [UInt16]) throws {
        guard units.count >= 3,
              units[1] == 0x003A,
              units[2] == 0x005C || units[2] == 0x002F,
              (0x0041...0x005A).contains(units[0]) ||
                (0x0061...0x007A).contains(units[0])
        else {
            throw NTFSSemanticIndexError.invalidAbsolutePath
        }
        let letter = String(decoding: [units[0]], as: UTF16.self).uppercased()
        driveRoot = "\(letter):\\"
        var parsed: [[UInt16]] = []
        var current: [UInt16] = []
        for unit in units.dropFirst(3) {
            if unit == 0x005C || unit == 0x002F {
                guard !current.isEmpty else {
                    throw NTFSSemanticIndexError.invalidAbsolutePath
                }
                parsed.append(current)
                current = []
            } else {
                current.append(unit)
            }
        }
        if !current.isEmpty { parsed.append(current) }
        guard !parsed.contains(where: {
            $0 == [0x002E] || $0 == [0x002E, 0x002E]
        }) else {
            throw NTFSSemanticIndexError.invalidAbsolutePath
        }
        components = parsed
    }
}

public struct NTFSSemanticIndexBuilder: Sendable {
    private var records: [CompactRecord] = []
    private var seenRecordNumbers: Set<UInt64> = []
    private var consumedRecordCount = 0
    private var deferredError: NTFSSemanticIndexError?

    public init() {}

    public var recordCount: Int { consumedRecordCount }

    public mutating func consume(
        recordNumber: UInt64,
        record: NTFSFileRecord
    ) {
        consumedRecordCount += 1
        if deferredError == nil,
           let header = record.header.recordNumber,
           header != UInt32(exactly: recordNumber) {
            deferredError = .recordNumberMismatch(
                expected: recordNumber,
                actual: header
            )
        }
        if !seenRecordNumbers.insert(recordNumber).inserted {
            if deferredError == nil {
                deferredError = .duplicateRecord(recordNumber)
            }
            return
        }
        if record.header.isInUse {
            records.append(CompactRecord(recordNumber: recordNumber, record: record))
        }
    }

    mutating func consume(compactRecord record: CompactRecord) {
        consumedRecordCount += 1
        records.append(record)
    }

    public func finish(bytesPerCluster: UInt32? = nil) throws -> NTFSSemanticIndex {
        if let deferredError { throw deferredError }
        return try NTFSSemanticIndexer.build(
            compactRecords: records,
            bytesPerCluster: bytesPerCluster
        )
    }

    func finishWithTimings(
        bytesPerCluster: UInt32? = nil,
        avoidsCommonAttributeCopy: Bool = true,
        isCancelled: () -> Bool = { false }
    ) throws -> NTFSSemanticIndexBuildResult {
        if let deferredError { throw deferredError }
        return try NTFSSemanticIndexer.buildWithTimings(
            compactRecords: records,
            bytesPerCluster: bytesPerCluster,
            avoidsCommonAttributeCopy: avoidsCommonAttributeCopy,
            isCancelled: isCancelled
        )
    }
}

public struct NTFSSemanticIndexBuildTimings: Equatable, Sendable {
    public static let zero = NTFSSemanticIndexBuildTimings(
        recordClassificationMilliseconds: 0,
        extensionGroupingMilliseconds: 0,
        nodeConstructionMilliseconds: 0,
        nodeLookupMilliseconds: 0,
        edgeSortMilliseconds: 0,
        edgeConstructionMilliseconds: 0,
        indexLookupConstructionMilliseconds: 0,
        acyclicValidationMilliseconds: 0,
        inputRecordCount: 0,
        activeRecordCount: 0,
        baseRecordCount: 0,
        extensionRecordCount: 0,
        nodeCount: 0,
        edgeCount: 0,
        avoidsCommonAttributeCopy: false
    )

    public let recordClassificationMilliseconds: UInt64
    public let extensionGroupingMilliseconds: UInt64
    public let nodeConstructionMilliseconds: UInt64
    public let nodeLookupMilliseconds: UInt64
    public let edgeSortMilliseconds: UInt64
    public let edgeConstructionMilliseconds: UInt64
    public let indexLookupConstructionMilliseconds: UInt64
    public let acyclicValidationMilliseconds: UInt64
    public let inputRecordCount: UInt64
    public let activeRecordCount: UInt64
    public let baseRecordCount: UInt64
    public let extensionRecordCount: UInt64
    public let nodeCount: UInt64
    public let edgeCount: UInt64
    public let avoidsCommonAttributeCopy: Bool
}

struct NTFSSemanticIndexBuildResult: Sendable {
    let index: NTFSSemanticIndex
    let timings: NTFSSemanticIndexBuildTimings
}

public struct NTFSSemanticMFTReadResult: Sendable {
    public let summary: NTFSNativeMFTReadSummary
    public let index: NTFSSemanticIndex
    public let timings: NTFSSemanticMFTReadTimings
}

public struct NTFSSemanticMFTReadTimings: Equatable, Sendable {
    public let readAndParseMilliseconds: UInt64
    public let semanticIndexMilliseconds: UInt64
    public let semanticIndexBuildTimings: NTFSSemanticIndexBuildTimings
    public let maximumReadSizeBytes: UInt64
    public let reusesReadBuffer: Bool
    public let rawReadMilliseconds: UInt64
    public let rawReadCount: UInt64
    public let rawReadBytes: UInt64
    public let rawReadBufferAllocationCount: UInt64
    public let recordFramingMilliseconds: UInt64
    public let recordParseMilliseconds: UInt64
    public let semanticConsumeMilliseconds: UInt64
    public let hydratedRecordMilliseconds: UInt64
    public let hydratedRecordCount: UInt64
    /// Releasing the parsed records once the index is built.
    public let recordReleaseMilliseconds: UInt64
    /// Reads of the volume this result took: more than one when a transient
    /// inconsistency was retried.
    public let attemptCount: UInt64

    public init(
        readAndParseMilliseconds: UInt64,
        semanticIndexMilliseconds: UInt64,
        semanticIndexBuildTimings: NTFSSemanticIndexBuildTimings = .zero,
        maximumReadSizeBytes: UInt64 = 0,
        reusesReadBuffer: Bool = true,
        rawReadMilliseconds: UInt64 = 0,
        rawReadCount: UInt64 = 0,
        rawReadBytes: UInt64 = 0,
        rawReadBufferAllocationCount: UInt64 = 0,
        recordFramingMilliseconds: UInt64 = 0,
        recordParseMilliseconds: UInt64 = 0,
        semanticConsumeMilliseconds: UInt64 = 0,
        hydratedRecordMilliseconds: UInt64 = 0,
        hydratedRecordCount: UInt64 = 0,
        recordReleaseMilliseconds: UInt64 = 0,
        attemptCount: UInt64 = 1
    ) {
        self.readAndParseMilliseconds = readAndParseMilliseconds
        self.semanticIndexMilliseconds = semanticIndexMilliseconds
        self.semanticIndexBuildTimings = semanticIndexBuildTimings
        self.maximumReadSizeBytes = maximumReadSizeBytes
        self.reusesReadBuffer = reusesReadBuffer
        self.rawReadMilliseconds = rawReadMilliseconds
        self.rawReadCount = rawReadCount
        self.rawReadBytes = rawReadBytes
        self.rawReadBufferAllocationCount = rawReadBufferAllocationCount
        self.recordFramingMilliseconds = recordFramingMilliseconds
        self.recordParseMilliseconds = recordParseMilliseconds
        self.semanticConsumeMilliseconds = semanticConsumeMilliseconds
        self.hydratedRecordMilliseconds = hydratedRecordMilliseconds
        self.hydratedRecordCount = hydratedRecordCount
        self.recordReleaseMilliseconds = recordReleaseMilliseconds
        self.attemptCount = attemptCount
    }
}

/// Drops the caller's reference and lets a utility thread free `value`, so
/// tearing down millions of parsed values stays off the scan's path. The
/// caller must not hold another reference that outlives the call.
public func releaseInBackground<Value: Sendable>(_ value: consuming Value) {
    let box = ReleaseBox(value)
    DispatchQueue.global(qos: .utility).async { box.release() }
}

private final class ReleaseBox<Value: Sendable>: @unchecked Sendable {
    private var value: Value?

    init(_ value: consuming Value) { self.value = value }

    // Runs once, on the utility queue.
    func release() { value = nil }
}

/// Reading a mounted volume's MFT is not atomic: a record can change between
/// the reads of two related records. Inconsistencies that such a change can
/// cause are retried with a fresh read; anything else fails at once.
public enum NTFSTransientInconsistency {
    public static let maximumAttempts = 3

    public static func isTransient(_ error: any Error) -> Bool {
        // A record caught mid-write fails its update sequence.
        if let parse = error as? NTFSParseError { return parse == .invalidUpdateSequence }
        if case let .recordParse(_, parse)? = error as? NTFSNativeMFTReadError {
            return parse == .invalidUpdateSequence
        }
        guard let index = error as? NTFSSemanticIndexError else { return false }
        switch index {
        case .missingBaseRecord, .invalidBaseRecord, .unlistedExtension,
             .missingAttributeListExtension, .missingListedAttribute,
             .conflictingStandardInformation, .missingNamespaceParent,
             .invalidNamespaceReference, .duplicateNamespaceEdge, .namespaceCycle:
            return true
        default:
            return false
        }
    }

    /// Runs `body` until it succeeds, fails with a non-transient error, is
    /// cancelled, or has run `attempts` times; the last error is rethrown.
    public static func retrying<Value>(
        attempts: Int = maximumAttempts,
        isCancelled: () -> Bool = { false },
        _ body: (_ attempt: Int) throws -> Value
    ) throws -> Value {
        var attempt = 1
        while true {
            do {
                return try body(attempt)
            } catch where attempt < attempts && isTransient(error) && !isCancelled() {
                attempt += 1
            }
        }
    }
}

public enum NTFSSemanticMFTReader {
    public static func read(
        driveRoot: String,
        maximumReadSize: Int = 4_194_304,
        reusesReadBuffer: Bool = true,
        avoidsCommonAttributeCopy: Bool = true,
        isCancelled: () -> Bool = { false },
        progress: (NTFSNativeMFTReadProgress) -> Void = { _ in },
        willBuildIndex: () -> Void = {}
    ) throws -> NTFSSemanticMFTReadResult {
        try NTFSTransientInconsistency.retrying(isCancelled: isCancelled) { attempt in
            let result = try readOnce(
                driveRoot: driveRoot,
                maximumReadSize: maximumReadSize,
                reusesReadBuffer: reusesReadBuffer,
                avoidsCommonAttributeCopy: avoidsCommonAttributeCopy,
                attempt: attempt,
                isCancelled: isCancelled,
                progress: progress,
                willBuildIndex: willBuildIndex
            )
            // A same-name pair is a torn read, so a fresh read is tried; the
            // last read's pairs are left to the caller's query, which fails
            // only on one inside its tree.
            if attempt < NTFSTransientInconsistency.maximumAttempts,
               let conflict = result.index.namespaceConflicts.first {
                throw conflict
            }
            return result
        }
    }

    private static func readOnce(
        driveRoot: String,
        maximumReadSize: Int,
        reusesReadBuffer: Bool,
        avoidsCommonAttributeCopy: Bool,
        attempt: Int,
        isCancelled: () -> Bool,
        progress: (NTFSNativeMFTReadProgress) -> Void,
        willBuildIndex: () -> Void
    ) throws -> NTFSSemanticMFTReadResult {
        let clock = ContinuousClock()
        var builder = NTFSSemanticIndexBuilder()
        let readStartedAt = clock.now
        let summary = try NTFSNativeMFTReader.readCompact(
            driveRoot: driveRoot,
            maximumReadSize: maximumReadSize,
            reusesReadBuffer: reusesReadBuffer,
            isCancelled: isCancelled,
            progress: progress
        ) {
            builder.consume(compactRecord: $0)
        }
        guard !summary.stream.wasCancelled else {
            throw CancellationError()
        }
        let readAndParse = readStartedAt.duration(to: clock.now)
        willBuildIndex()
        let indexStartedAt = clock.now
        let build = try builder.finishWithTimings(
            bytesPerCluster: summary.geometry.bytesPerCluster,
            avoidsCommonAttributeCopy: avoidsCommonAttributeCopy,
            isCancelled: isCancelled
        )
        let semanticIndex = indexStartedAt.duration(to: clock.now)
        // Freeing the parsed records costs about as much as parsing them.
        // The index no longer needs them, so they go off the scan's path.
        let releaseStartedAt = clock.now
        releaseInBackground(builder)
        builder = NTFSSemanticIndexBuilder()
        let recordRelease = releaseStartedAt.duration(to: clock.now)
        return NTFSSemanticMFTReadResult(
            summary: summary,
            index: build.index,
            timings: NTFSSemanticMFTReadTimings(
                readAndParseMilliseconds: milliseconds(readAndParse),
                semanticIndexMilliseconds: milliseconds(semanticIndex),
                semanticIndexBuildTimings: build.timings,
                maximumReadSizeBytes:
                    summary.timings.maximumReadSizeBytes,
                reusesReadBuffer:
                    summary.timings.reusesReadBuffer,
                rawReadMilliseconds: summary.timings.rawReadMilliseconds,
                rawReadCount: summary.timings.rawReadCount,
                rawReadBytes: summary.timings.rawReadBytes,
                rawReadBufferAllocationCount:
                    summary.timings.rawReadBufferAllocationCount,
                recordFramingMilliseconds:
                    summary.timings.recordFramingMilliseconds,
                recordParseMilliseconds:
                    summary.timings.recordParseMilliseconds,
                semanticConsumeMilliseconds:
                    summary.timings.semanticConsumeMilliseconds,
                hydratedRecordMilliseconds:
                    summary.timings.hydratedRecordMilliseconds,
                hydratedRecordCount:
                    summary.timings.hydratedRecordCount,
                recordReleaseMilliseconds: milliseconds(recordRelease),
                attemptCount: UInt64(attempt)
            )
        )
    }

    private static func milliseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0 else { return 0 }
        let whole = UInt64(components.seconds) * 1_000
        let fractional = UInt64(max(0, components.attoseconds)) /
            1_000_000_000_000_000
        return whole + fractional
    }
}

struct CompactRecord: Sendable {
    let recordNumber: UInt64
    let headerRecordNumber: UInt32?
    let sequenceNumber: UInt16
    let hardLinkCount: UInt16
    let isInUse: Bool
    let isDirectory: Bool
    let baseFileRecord: NTFSFileReference
    let attributes: [CompactAttribute]
    let fileNames: [NTFSFileName]
    let attributeListEntries: [NTFSAttributeListEntry]
    let hasNonresidentAttributeList: Bool

    init(
        recordNumber: UInt64,
        headerRecordNumber: UInt32?,
        sequenceNumber: UInt16,
        hardLinkCount: UInt16,
        isInUse: Bool,
        isDirectory: Bool,
        baseFileRecord: NTFSFileReference,
        attributes: [CompactAttribute],
        fileNames: [NTFSFileName],
        attributeListEntries: [NTFSAttributeListEntry],
        hasNonresidentAttributeList: Bool
    ) {
        self.recordNumber = recordNumber
        self.headerRecordNumber = headerRecordNumber
        self.sequenceNumber = sequenceNumber
        self.hardLinkCount = hardLinkCount
        self.isInUse = isInUse
        self.isDirectory = isDirectory
        self.baseFileRecord = baseFileRecord
        self.attributes = attributes
        self.fileNames = fileNames
        self.attributeListEntries = attributeListEntries
        self.hasNonresidentAttributeList = hasNonresidentAttributeList
    }

    init(recordNumber: UInt64, record: NTFSFileRecord) {
        self.recordNumber = recordNumber
        headerRecordNumber = record.header.recordNumber
        sequenceNumber = record.header.sequenceNumber
        hardLinkCount = record.header.hardLinkCount
        isInUse = record.header.isInUse
        isDirectory = record.header.isDirectory
        baseFileRecord = record.header.baseFileRecord
        attributes = record.attributes.map {
            CompactAttribute($0, isDirectory: record.header.isDirectory)
        }
        fileNames = record.fileNames.filter {
            $0.namespace != NTFSFileName.dosNamespace
        }
        attributeListEntries = record.attributeListEntries
        hasNonresidentAttributeList = record.attributes.contains {
            guard $0.typeCode == NTFSAttribute.attributeListType else {
                return false
            }
            if case .nonresident = $0.form { return true }
            return false
        }
    }
}

struct CompactAttribute: Sendable {
    enum Form: Sendable {
        case reconciliationOnly(lowestVCN: UInt64)
        case resident(length: UInt64, semanticValue: [UInt8]?)
        case nonresident(
            lowestVCN: UInt64,
            highestVCN: UInt64,
            allocatedLength: UInt64,
            fileSize: UInt64,
            totalAllocated: UInt64?,
            hasRuns: Bool,
            physicalClusters: UInt64,
            physicalClusterOverflow: Bool
        )
    }

    let typeCode: UInt32
    let instance: UInt16
    let name: [UInt16]
    let form: Form

    init(typeCode: UInt32, instance: UInt16, name: [UInt16], form: Form) {
        self.typeCode = typeCode
        self.instance = instance
        self.name = name
        self.form = form
    }

    init(_ attribute: NTFSAttribute, isDirectory: Bool) {
        let retained = attribute.typeCode == 0x10 ||
            attribute.typeCode == NTFSAttribute.attributeListType ||
            attribute.typeCode == NTFSAttribute.dataType ||
            (isDirectory &&
                attribute.typeCode == NTFSAttribute.indexAllocationType) ||
            attribute.typeCode == NTFSAttribute.reparsePointType
        typeCode = attribute.typeCode
        instance = attribute.instance
        name = attribute.name
        guard retained else {
            if case let .nonresident(value) = attribute.form {
                form = .reconciliationOnly(lowestVCN: value.lowestVCN)
            } else {
                form = .reconciliationOnly(lowestVCN: 0)
            }
            return
        }
        switch attribute.form {
        case let .resident(value):
            let needsValue = attribute.typeCode == 0x10 ||
                attribute.typeCode == NTFSAttribute.reparsePointType
            form = .resident(
                length: UInt64(value.count),
                semanticValue: needsValue ? value : nil
            )
        case let .nonresident(value):
            var physicalClusters: UInt64 = 0
            var physicalClusterOverflow = false
            for run in value.runs where run.startingLCN != nil {
                let (next, overflow) =
                    physicalClusters.addingReportingOverflow(run.clusterCount)
                if overflow {
                    physicalClusterOverflow = true
                    break
                }
                physicalClusters = next
            }
            form = .nonresident(
                lowestVCN: value.lowestVCN,
                highestVCN: value.highestVCN,
                allocatedLength: value.allocatedLength,
                fileSize: value.fileSize,
                totalAllocated: value.totalAllocated,
                hasRuns: !value.runs.isEmpty,
                physicalClusters: physicalClusters,
                physicalClusterOverflow: physicalClusterOverflow
            )
        }
    }
}

public enum NTFSSemanticIndexer {
    private static let standardInformationType: UInt32 = 0x10
    private static let reparseAttribute: UInt32 = 0x0000_0400
    private static let offlineAttribute: UInt32 = 0x0000_1000
    private static let recallOnOpenAttribute: UInt32 = 0x0004_0000
    private static let recallOnDataAccessAttribute: UInt32 = 0x0040_0000
    private static let symbolicLinkTag: UInt32 = 0xA000_000C
    private static let mountPointTag: UInt32 = 0xA000_0003
    /// Tags whose data is held elsewhere even without a recall or offline
    /// attribute: HSM, HSM2, single-instance storage, data deduplication and
    /// Azure File Sync. `WindowsEntryClassifier` keeps the same list.
    private static let heldElsewhereTags: Set<UInt32> = [
        0xC000_0004, 0x8000_0006, 0x8000_0007, 0x8000_0013, 0x8000_001E,
    ]

    public static func build(
        records input: [(recordNumber: UInt64, record: NTFSFileRecord)],
        bytesPerCluster: UInt32? = nil
    ) throws -> NTFSSemanticIndex {
        try build(compactRecords: input.map {
            CompactRecord(recordNumber: $0.recordNumber, record: $0.record)
        }, bytesPerCluster: bytesPerCluster)
    }

    static func build(
        compactRecords input: [CompactRecord],
        bytesPerCluster: UInt32?
    ) throws -> NTFSSemanticIndex {
        try buildWithTimings(
            compactRecords: input,
            bytesPerCluster: bytesPerCluster,
            avoidsCommonAttributeCopy: true
        ).index
    }

    static func buildWithTimings(
        compactRecords input: [CompactRecord],
        bytesPerCluster: UInt32?,
        avoidsCommonAttributeCopy: Bool,
        isCancelled: () -> Bool = { false }
    ) throws -> NTFSSemanticIndexBuildResult {
        // Checked between stages and every 65,536 items of each sequential
        // loop; the parallel node construction is checked before and after.
        func checkCancellation(_ position: Int = 0) throws {
            if position & 0xFFFF == 0, isCancelled() { throw CancellationError() }
        }
        var stageStartedAt = DispatchTime.now().uptimeNanoseconds
        var recordIndex = RecordTable(input)
        var activeIndices: [Int] = []
        activeIndices.reserveCapacity(input.count)
        for index in input.indices {
            try checkCancellation(index)
            let record = input[index]
            let number = record.recordNumber
            // A 3.0-layout record carries no number to compare.
            if let header = record.headerRecordNumber,
               header != UInt32(exactly: number) {
                throw NTFSSemanticIndexError.recordNumberMismatch(
                    expected: number,
                    actual: header
                )
            }
            guard recordIndex.insert(index, for: number) else {
                throw NTFSSemanticIndexError.duplicateRecord(number)
            }
            if record.isInUse { activeIndices.append(index) }
        }
        let recordClassificationMilliseconds =
            elapsedMilliseconds(since: &stageStartedAt)

        try checkCancellation()
        var extensionsByBase: [UInt64: [Int]] = [:]
        for index in activeIndices {
            try checkCancellation(index)
            let record = input[index]
            guard record.baseFileRecord.rawValue != 0 else { continue }
            let baseReference = record.baseFileRecord
            guard let baseIndex = recordIndex[baseReference.recordNumber],
                  input[baseIndex].isInUse
            else {
                throw NTFSSemanticIndexError.missingBaseRecord(baseReference)
            }
            let base = input[baseIndex]
            guard base.baseFileRecord.rawValue == 0,
                  base.sequenceNumber == baseReference.sequenceNumber
            else {
                throw NTFSSemanticIndexError.invalidBaseRecord(baseReference)
            }
            extensionsByBase[baseReference.recordNumber, default: []].append(index)
        }
        let extensionGroupingMilliseconds =
            elapsedMilliseconds(since: &stageStartedAt)

        var nodes: [NTFSSemanticNode] = []
        nodes.reserveCapacity(activeIndices.count)
        var rawEdges: [(parent: NTFSFileReference, child: NTFSFileReference, name: [UInt16], namespace: UInt8)] = []
        rawEdges.reserveCapacity(activeIndices.count)
        var bases = activeIndices.filter {
            input[$0].baseFileRecord.rawValue == 0
        }
        if !isOrderedByRecordNumber(bases, records: input) {
            bases.sort { input[$0].recordNumber < input[$1].recordNumber }
        }
        // Each base builds its node independently; nodes and edges are then
        // appended in base order, so the first failing base throws first.
        try checkCancellation()
        let orderedBases = bases
        let extensionGroups = extensionsByBase
        var built = [BuiltNode?](repeating: nil, count: orderedBases.count)
        var failures = [(any Error)?](repeating: nil, count: orderedBases.count)
        built.withUnsafeMutableBufferPointer { builtBuffer in
            failures.withUnsafeMutableBufferPointer { failureBuffer in
                // Each stripe writes only its own slots.
                nonisolated(unsafe) let builtOutput = builtBuffer
                nonisolated(unsafe) let failureOutput = failureBuffer
                let count = orderedBases.count
                let stripes = min(count, 64)
                guard stripes > 0 else { return }
                DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                    let lower = count * stripe / stripes
                    let upper = count * (stripe + 1) / stripes
                    for slot in lower..<upper {
                        do {
                            builtOutput[slot] = try buildNode(
                                base: input[orderedBases[slot]],
                                input: input,
                                extensionIndices:
                                    extensionGroups[
                                        input[orderedBases[slot]].recordNumber
                                    ] ?? [],
                                bytesPerCluster: bytesPerCluster,
                                avoidsCommonAttributeCopy:
                                    avoidsCommonAttributeCopy
                            )
                        } catch {
                            failureOutput[slot] = error
                        }
                    }
                }
            }
        }
        try checkCancellation()
        for slot in orderedBases.indices {
            try checkCancellation(slot)
            if let failure = failures[slot] { throw failure }
            guard let value = built[slot] else { continue }
            let identity = value.node.identity
            nodes.append(value.node)
            for name in value.names {
                // The well-known NTFS root directory (record 5) names itself
                // as its parent. It is the namespace anchor, not a graph edge.
                if identity.recordNumber == 5 && name.parent == identity {
                    continue
                }
                rawEdges.append((
                    parent: name.parent,
                    child: identity,
                    name: name.name,
                    namespace: name.namespace
                ))
            }
        }
        let nodeConstructionMilliseconds =
            elapsedMilliseconds(since: &stageStartedAt)

        let nodeIndicesByIdentity = NodeLookup(nodes)
        let nodeLookupMilliseconds =
            elapsedMilliseconds(since: &stageStartedAt)
        var edges: [NTFSSemanticEdge] = []
        edges.reserveCapacity(rawEdges.count)
        rawEdges = sortedEdges(
            rawEdges,
            nodes: nodes,
            lookup: nodeIndicesByIdentity
        )
        let edgeSortMilliseconds =
            elapsedMilliseconds(since: &stageStartedAt)
        let maximumRecordNumber = nodes.last?.identity.recordNumber ?? 0
        let useOwnershipTable = maximumRecordNumber <= 10_000_000
        var ownedByRecord = useOwnershipTable
            ? [Bool](repeating: false, count: Int(maximumRecordNumber) + 1)
            : []
        var ownedRecordFallback: Set<UInt64> = []
        if !useOwnershipTable {
            ownedRecordFallback.reserveCapacity(nodes.count)
        }
        var previousNamespaceEdge:
            (parent: NTFSFileReference, child: NTFSFileReference,
             name: [UInt16], namespace: UInt8)?
        var namespaceConflicts: [NTFSSemanticIndexError] = []
        try checkCancellation()
        for (position, edge) in rawEdges.enumerated() {
            try checkCancellation(position)
            guard let parentNode = nodeIndicesByIdentity.index(of: edge.parent, in: nodes) else {
                if let parentIndex = recordIndex[edge.parent.recordNumber],
                   input[parentIndex].isInUse,
                   input[parentIndex].baseFileRecord.rawValue == 0 {
                    throw NTFSSemanticIndexError.invalidNamespaceReference(
                        child: edge.child,
                        parent: edge.parent
                    )
                }
                throw NTFSSemanticIndexError.missingNamespaceParent(
                    child: edge.child,
                    parent: edge.parent
                )
            }
            guard edge.parent != edge.child else {
                throw NTFSSemanticIndexError.namespaceCycle(edge.child)
            }
            // Traversal enumerates only directories, so a child of any other
            // node would leave the scanned tree but stay in index totals.
            guard nodes[parentNode].isDirectory else {
                throw NTFSSemanticIndexError.invalidNamespaceReference(
                    child: edge.child,
                    parent: edge.parent
                )
            }
            // A consistent directory never holds one name twice, but a live
            // volume's records are read one after another, so a file replaced
            // by rename between the reads of its old and new records leaves
            // both named. Recorded, not thrown: only a query whose tree holds
            // the directory fails (`subtree(root:)`, `validateNamespace`).
            if let previousNamespaceEdge,
               previousNamespaceEdge.parent == edge.parent,
               previousNamespaceEdge.name == edge.name {
                namespaceConflicts.append(.duplicateNamespaceEdge(
                    parent: edge.parent,
                    name: edge.name,
                    firstChild: previousNamespaceEdge.child,
                    firstNamespace: previousNamespaceEdge.namespace,
                    duplicateChild: edge.child,
                    duplicateNamespace: edge.namespace
                ))
            }
            previousNamespaceEdge = edge
            let childRecordNumber = edge.child.recordNumber
            let ownsAllocation: Bool
            if useOwnershipTable {
                let childIndex = Int(childRecordNumber)
                ownsAllocation = !ownedByRecord[childIndex]
                ownedByRecord[childIndex] = true
            } else {
                ownsAllocation =
                    ownedRecordFallback.insert(childRecordNumber).inserted
            }
            edges.append(NTFSSemanticEdge(
                parent: edge.parent,
                child: edge.child,
                name: edge.name,
                namespace: edge.namespace,
                ownsAllocation: ownsAllocation
            ))
        }
        let edgeConstructionMilliseconds =
            elapsedMilliseconds(since: &stageStartedAt)
        let index = NTFSSemanticIndex(
            nodes: nodes,
            edges: edges,
            nodeIndicesByIdentity: nodeIndicesByIdentity,
            namespaceConflicts: namespaceConflicts
        )
        let indexLookupConstructionMilliseconds =
            elapsedMilliseconds(since: &stageStartedAt)
        try checkCancellation()
        try index.validateAcyclic(isCancelled: isCancelled)
        let acyclicValidationMilliseconds =
            elapsedMilliseconds(since: &stageStartedAt)
        return NTFSSemanticIndexBuildResult(
            index: index,
            timings: NTFSSemanticIndexBuildTimings(
                recordClassificationMilliseconds:
                    recordClassificationMilliseconds,
                extensionGroupingMilliseconds:
                    extensionGroupingMilliseconds,
                nodeConstructionMilliseconds:
                    nodeConstructionMilliseconds,
                nodeLookupMilliseconds:
                    nodeLookupMilliseconds,
                edgeSortMilliseconds:
                    edgeSortMilliseconds,
                edgeConstructionMilliseconds:
                    edgeConstructionMilliseconds,
                indexLookupConstructionMilliseconds:
                    indexLookupConstructionMilliseconds,
                acyclicValidationMilliseconds:
                    acyclicValidationMilliseconds,
                inputRecordCount: UInt64(input.count),
                activeRecordCount: UInt64(activeIndices.count),
                baseRecordCount: UInt64(bases.count),
                extensionRecordCount:
                    UInt64(activeIndices.count - bases.count),
                nodeCount: UInt64(nodes.count),
                edgeCount: UInt64(edges.count),
                avoidsCommonAttributeCopy: avoidsCommonAttributeCopy
            )
        )
    }

    private struct BuiltNode: Sendable {
        let node: NTFSSemanticNode
        let names: [NTFSFileName]
    }

    private static func buildNode(
        base: CompactRecord,
        input: [CompactRecord],
        extensionIndices unorderedExtensionIndices: [Int],
        bytesPerCluster: UInt32?,
        avoidsCommonAttributeCopy: Bool
    ) throws -> BuiltNode {
        let number = base.recordNumber
        let identity = NTFSFileReference(
            rawValue: number | UInt64(base.sequenceNumber) << 48
        )
        var extensionIndices = unorderedExtensionIndices
        if !isOrderedByRecordNumber(extensionIndices, records: input) {
            extensionIndices.sort {
                input[$0].recordNumber < input[$1].recordNumber
            }
        }
        let extensions = extensionIndices.map {
            (input[$0].recordNumber, input[$0])
        }
        let attributes = try reconciledAttributes(
            identity: identity,
            base: base,
            extensions: extensions,
            avoidsCommonAttributeCopy: avoidsCommonAttributeCopy
        )
        let fileAttributes = try standardInformation(
            identity: identity,
            attributes: attributes
        )
        let allocation = try streamSizes(
            identity: identity,
            attributes: attributes,
            isDirectory: base.isDirectory,
            bytesPerCluster: bytesPerCluster
        )
        let reparse = try reparseState(
            identity: identity,
            fileAttributes: fileAttributes,
            attributes: attributes
        )
        // Shares the base's names unless extensions add some.
        var names = base.fileNames
        if !extensions.isEmpty {
            names.reserveCapacity(
                base.fileNames.count +
                    extensions.reduce(0) { $0 + $1.1.fileNames.count }
            )
            for record in extensions {
                names.append(contentsOf: record.1.fileNames)
            }
        }
        guard let hardLinkCount = UInt16(exactly: names.count) else {
            throw NTFSSemanticIndexError.arithmeticOverflow(identity)
        }
        return BuiltNode(
            node: NTFSSemanticNode(
                identity: identity,
                isDirectory: base.isDirectory,
                hardLinkCount: hardLinkCount,
                allocatedBytes: allocation.allocated,
                unnamedDataAllocatedBytes: allocation.unnamedData,
                indexAllocatedBytes: allocation.index,
                logicalBytes: allocation.logical,
                fileAttributes: fileAttributes,
                reparseState: reparse,
                extensionRecords: extensions.map {
                    NTFSFileReference(
                        rawValue: $0.0 | UInt64($0.1.sequenceNumber) << 48
                    )
                }
            ),
            names: names
        )
    }

    private static func elapsedMilliseconds(
        since startedAt: inout UInt64
    ) -> UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = (now - startedAt) / 1_000_000
        startedAt = now
        return elapsed
    }

    private static func isOrderedByRecordNumber(
        _ indices: [Int],
        records: [CompactRecord]
    ) -> Bool {
        guard indices.count > 1 else { return true }
        for position in 1..<indices.count {
            if records[indices[position - 1]].recordNumber >
                records[indices[position]].recordNumber {
                return false
            }
        }
        return true
    }

    private struct StreamKey: Hashable {
        let type: UInt32
        let name: [UInt16]
    }

    private static func reconciledAttributes(
        identity: NTFSFileReference,
        base: CompactRecord,
        extensions: [(UInt64, CompactRecord)],
        avoidsCommonAttributeCopy: Bool
    ) throws -> [CompactAttribute] {
        if base.hasNonresidentAttributeList ||
            extensions.contains(where: { $0.1.hasNonresidentAttributeList }) {
            throw NTFSSemanticIndexError.nonresidentAttributeList(identity)
        }
        if extensions.isEmpty, base.attributeListEntries.isEmpty {
            if avoidsCommonAttributeCopy,
               !base.attributes.contains(where: {
                   $0.typeCode == NTFSAttribute.attributeListType
               }) {
                return base.attributes
            }
            return base.attributes.filter {
                $0.typeCode != NTFSAttribute.attributeListType
            }
        }
        let listedExtensions = Set(base.attributeListEntries.compactMap { entry -> UInt64? in
            let number = entry.segmentReference.recordNumber
            return number == identity.recordNumber ? nil : number
        })
        let actualExtensions = Set(extensions.map(\.0))
        if let number = actualExtensions.subtracting(listedExtensions).first,
           let record = extensions.first(where: { $0.0 == number })?.1 {
            throw NTFSSemanticIndexError.unlistedExtension(
                NTFSFileReference(
                    rawValue: number | UInt64(record.sequenceNumber) << 48
                )
            )
        }
        if let number = listedExtensions.subtracting(actualExtensions).first,
           let entry = base.attributeListEntries.first(where: {
               $0.segmentReference.recordNumber == number
           }) {
            throw NTFSSemanticIndexError.missingAttributeListExtension(
                entry.segmentReference
            )
        }

        let all = base.attributes + extensions.flatMap(\.1.attributes)
        for entry in base.attributeListEntries {
            guard entry.segmentReference.recordNumber == identity.recordNumber ||
                    actualExtensions.contains(entry.segmentReference.recordNumber)
            else {
                throw NTFSSemanticIndexError.missingAttributeListExtension(
                    entry.segmentReference
                )
            }
            let source: CompactRecord
            if entry.segmentReference.recordNumber == identity.recordNumber {
                guard entry.segmentReference.sequenceNumber == identity.sequenceNumber else {
                    throw NTFSSemanticIndexError.invalidBaseRecord(
                        entry.segmentReference
                    )
                }
                source = base
            } else {
                guard let extensionRecord = extensions.first(where: {
                    $0.0 == entry.segmentReference.recordNumber &&
                    $0.1.sequenceNumber == entry.segmentReference.sequenceNumber
                })?.1 else {
                    throw NTFSSemanticIndexError.missingAttributeListExtension(
                        entry.segmentReference
                    )
                }
                source = extensionRecord
            }
            guard source.attributes.contains(where: {
                $0.typeCode == entry.typeCode &&
                $0.instance == entry.instance &&
                $0.name == entry.name &&
                lowestVCN($0) == entry.lowestVCN
            }) else {
                throw NTFSSemanticIndexError.missingListedAttribute(
                    record: entry.segmentReference,
                    instance: entry.instance
                )
            }
        }
        return all.filter { $0.typeCode != NTFSAttribute.attributeListType }
    }

    private static func lowestVCN(_ attribute: CompactAttribute) -> UInt64 {
        if case let .reconciliationOnly(lowestVCN) = attribute.form {
            return lowestVCN
        }
        if case let .nonresident(lowestVCN, _, _, _, _, _, _, _) = attribute.form {
            return lowestVCN
        }
        return 0
    }

    private static func standardInformation(
        identity: NTFSFileReference,
        attributes: [CompactAttribute]
    ) throws -> UInt32 {
        var first: UInt32?
        for attribute in attributes
        where attribute.typeCode == standardInformationType {
            guard case let .resident(length, semanticValue) = attribute.form,
                  length >= 36,
                  let value = semanticValue
            else {
                throw NTFSSemanticIndexError.conflictingStandardInformation(identity)
            }
            let current = readUInt32(value, at: 32)
            if let first {
                guard current == first else {
                    throw NTFSSemanticIndexError.conflictingStandardInformation(
                        identity
                    )
                }
            } else {
                first = current
            }
        }
        guard let first else {
            throw NTFSSemanticIndexError.conflictingStandardInformation(identity)
        }
        return first
    }

    private static func streamSizes(
        identity: NTFSFileReference,
        attributes: [CompactAttribute],
        isDirectory: Bool,
        bytesPerCluster: UInt32?
    ) throws -> (allocated: UInt64, logical: UInt64, unnamedData: UInt64, index: UInt64) {
        var single: CompactAttribute?
        for attribute in attributes
        where attribute.typeCode == NTFSAttribute.dataType ||
            (isDirectory &&
                attribute.typeCode == NTFSAttribute.indexAllocationType) {
            if single != nil {
                return try groupedStreamSizes(
                    identity: identity,
                    attributes: attributes,
                    isDirectory: isDirectory,
                    bytesPerCluster: bytesPerCluster
                )
            }
            single = attribute
        }
        guard let single else { return (0, 0, 0, 0) }
        let isUnnamedData = single.typeCode == NTFSAttribute.dataType &&
            single.name.isEmpty
        let isIndex = single.typeCode == NTFSAttribute.indexAllocationType
        switch single.form {
        case let .resident(length, _):
            let allocated = try add(length, 7, identity: identity) & ~UInt64(7)
            return (allocated, length, isUnnamedData ? allocated : 0, isIndex ? allocated : 0)
        case let .nonresident(
            lowestVCN,
            highestVCN,
            allocatedLength,
            fileSize,
            totalAllocated,
            hasRuns,
            physicalClusters,
            physicalClusterOverflow
        ):
            guard lowestVCN == 0,
                  highestVCN != UInt64.max || !hasRuns
            else {
                throw NTFSSemanticIndexError.invalidStream(identity)
            }
            let allocated: UInt64
            if let bytesPerCluster {
                try checkStreamCoverage(
                    identity: identity,
                    clusters: highestVCN == UInt64.max ? 0 : highestVCN + 1,
                    allocatedLength: allocatedLength,
                    bytesPerCluster: bytesPerCluster
                )
                guard !physicalClusterOverflow else {
                    throw NTFSSemanticIndexError.arithmeticOverflow(identity)
                }
                let (physicalBytes, overflow) = physicalClusters
                    .multipliedReportingOverflow(by: UInt64(bytesPerCluster))
                guard !overflow else {
                    throw NTFSSemanticIndexError.arithmeticOverflow(identity)
                }
                allocated = physicalBytes
            } else {
                allocated = totalAllocated ?? allocatedLength
            }
            return (allocated, fileSize, isUnnamedData ? allocated : 0, isIndex ? allocated : 0)
        case .reconciliationOnly:
            throw NTFSSemanticIndexError.invalidStream(identity)
        }
    }

    private static func groupedStreamSizes(
        identity: NTFSFileReference,
        attributes: [CompactAttribute],
        isDirectory: Bool,
        bytesPerCluster: UInt32?
    ) throws -> (allocated: UInt64, logical: UInt64, unnamedData: UInt64, index: UInt64) {
        let relevant = attributes.filter {
            $0.typeCode == NTFSAttribute.dataType ||
                (isDirectory && $0.typeCode == NTFSAttribute.indexAllocationType)
        }
        let groups = Dictionary(grouping: relevant) {
            StreamKey(type: $0.typeCode, name: $0.name)
        }
        var allocated: UInt64 = 0
        var logical: UInt64 = 0
        var unnamedData: UInt64 = 0
        var index: UInt64 = 0
        for (key, group) in groups {
            let resident = group.compactMap { attribute -> UInt64? in
                if case let .resident(length, _) = attribute.form { return length }
                return nil
            }
            let nonresident = group.compactMap { attribute -> CompactAttribute.Form? in
                if case .nonresident = attribute.form { return attribute.form }
                return nil
            }
            let streamAllocated: UInt64
            let streamLogical: UInt64
            if !resident.isEmpty {
                guard resident.count == 1, nonresident.isEmpty else {
                    throw NTFSSemanticIndexError.invalidStream(identity)
                }
                // FileStreamInfo reports the resident value length as the
                // 8-byte-aligned stream allocation even though no external
                // cluster run exists.
                streamAllocated = try add(
                    resident[0],
                    7,
                    identity: identity
                ) & ~UInt64(7)
                streamLogical = resident[0]
            } else {
                guard !nonresident.isEmpty else { continue }
                let ordered = nonresident.sorted {
                    nonresidentLowestVCN($0) < nonresidentLowestVCN($1)
                }
                guard nonresidentLowestVCN(ordered[0]) == 0 else {
                    throw NTFSSemanticIndexError.invalidStream(identity)
                }
                var nextVCN: UInt64 = 0
                for extent in ordered {
                    guard case let .nonresident(
                        lowestVCN,
                        highestVCN,
                        _,
                        _,
                        _,
                        hasRuns,
                        _,
                        _
                    ) = extent,
                    lowestVCN == nextVCN else {
                        throw NTFSSemanticIndexError.invalidStream(identity)
                    }
                    if highestVCN == UInt64.max {
                        guard !hasRuns else {
                            throw NTFSSemanticIndexError.invalidStream(identity)
                        }
                    } else {
                        let (next, overflow) = highestVCN.addingReportingOverflow(1)
                        guard !overflow else {
                            throw NTFSSemanticIndexError.arithmeticOverflow(identity)
                        }
                        nextVCN = next
                    }
                }
                guard case let .nonresident(
                    _,
                    _,
                    allocatedLength,
                    fileSize,
                    totalAllocated,
                    _,
                    _,
                    _
                ) = ordered[0] else {
                    throw NTFSSemanticIndexError.invalidStream(identity)
                }
                if let bytesPerCluster {
                    try checkStreamCoverage(
                        identity: identity,
                        clusters: nextVCN,
                        allocatedLength: allocatedLength,
                        bytesPerCluster: bytesPerCluster
                    )
                    var physicalClusters: UInt64 = 0
                    for extent in ordered {
                        guard case let .nonresident(
                            _, _, _, _, _, _, extentClusters, clusterOverflow
                        ) = extent,
                        !clusterOverflow
                        else {
                            throw NTFSSemanticIndexError.arithmeticOverflow(identity)
                        }
                        physicalClusters = try add(
                            physicalClusters,
                            extentClusters,
                            identity: identity
                        )
                    }
                    let (physicalBytes, overflow) = physicalClusters
                        .multipliedReportingOverflow(by: UInt64(bytesPerCluster))
                    guard !overflow else {
                        throw NTFSSemanticIndexError.arithmeticOverflow(identity)
                    }
                    streamAllocated = physicalBytes
                } else {
                    streamAllocated = totalAllocated ?? allocatedLength
                }
                streamLogical = fileSize
            }
            allocated = try add(allocated, streamAllocated, identity: identity)
            logical = try add(logical, streamLogical, identity: identity)
            if key.type == NTFSAttribute.dataType, key.name.isEmpty {
                unnamedData = streamAllocated
            } else if key.type == NTFSAttribute.indexAllocationType {
                index = try add(index, streamAllocated, identity: identity)
            }
        }
        return (allocated, logical, unnamedData, index)
    }

    /// Throws `invalidStream` when a stream's extents cover fewer bytes than
    /// its base extent declares allocated. `clusters` is the last extent's
    /// highest VCN plus one; sparse and compressed runs count, since they
    /// cover virtual clusters. The declared size is a lower bound: runs may
    /// extend past it.
    private static func checkStreamCoverage(
        identity: NTFSFileReference,
        clusters: UInt64,
        allocatedLength: UInt64,
        bytesPerCluster: UInt32
    ) throws {
        let (coveredBytes, overflow) = clusters
            .multipliedReportingOverflow(by: UInt64(bytesPerCluster))
        guard !overflow else {
            throw NTFSSemanticIndexError.arithmeticOverflow(identity)
        }
        guard coveredBytes >= allocatedLength else {
            throw NTFSSemanticIndexError.invalidStream(identity)
        }
    }

    private static func reparseState(
        identity: NTFSFileReference,
        fileAttributes: UInt32,
        attributes: [CompactAttribute]
    ) throws -> NTFSReparseState {
        var tag: UInt32?
        for attribute in attributes
        where attribute.typeCode == NTFSAttribute.reparsePointType {
            guard case let .resident(length, semanticValue) = attribute.form,
                  length >= 4,
                  let value = semanticValue
            else {
                throw NTFSSemanticIndexError.malformedReparseValue(identity)
            }
            guard tag == nil else {
                throw NTFSSemanticIndexError.conflictingReparsePoint(identity)
            }
            tag = readUInt32(value, at: 0)
        }
        let recall = fileAttributes &
            (offlineAttribute | recallOnOpenAttribute | recallOnDataAccessAttribute) != 0
        if fileAttributes & reparseAttribute == 0, tag != nil {
            throw NTFSSemanticIndexError.reparseValueWithoutFlag(identity)
        }
        guard fileAttributes & reparseAttribute != 0 else {
            return .ordinary
        }
        if let tag {
            if tag == symbolicLinkTag { return .symbolicLink(tag: tag) }
            if tag == mountPointTag {
                return try isVolumeMount(identity: identity, attributes: attributes)
                    ? .volumeMount(tag: tag)
                    : .junction(tag: tag)
            }
        }
        if recall || tag.map(heldElsewhereTags.contains) == true { return .cloudOrHSM(tag: tag) }
        guard let tag else {
            throw NTFSSemanticIndexError.reparseFlagWithoutValue(identity)
        }
        if tag & 0x2000_0000 != 0 {
            return .unsupportedNameSurrogate(tag: tag)
        }
        return .metadataOnly(tag: tag)
    }

    private typealias RawEdge = (
        parent: NTFSFileReference,
        child: NTFSFileReference,
        name: [UInt16],
        namespace: UInt8
    )

    /// The order `edgeLess` gives, built by placing edges in parent buckets
    /// (parents in raw-value order) and sorting the buckets concurrently.
    /// Edges whose parent has no node keep the plain sort, so construction
    /// reports them exactly as before.
    private static func sortedEdges(
        _ raw: [RawEdge],
        nodes: [NTFSSemanticNode],
        lookup: NodeLookup
    ) -> [RawEdge] {
        var parentNodes = [Int](repeating: 0, count: raw.count)
        var counts = [Int](repeating: 0, count: nodes.count)
        for position in raw.indices {
            guard let parent = lookup.index(of: raw[position].parent, in: nodes) else {
                return raw.sorted(by: edgeLess)
            }
            parentNodes[position] = parent
            counts[parent] += 1
        }
        let parents = nodes.indices.filter { counts[$0] > 0 }.sorted {
            nodes[$0].identity.rawValue < nodes[$1].identity.rawValue
        }
        var next = [Int](repeating: 0, count: nodes.count)
        var buckets: [Range<Int>] = []
        buckets.reserveCapacity(parents.count)
        var offset = 0
        for parent in parents {
            next[parent] = offset
            buckets.append(offset..<(offset + counts[parent]))
            offset += counts[parent]
        }
        var order = [Int](repeating: 0, count: raw.count)
        for position in raw.indices {
            let parent = parentNodes[position]
            order[next[parent]] = position
            next[parent] += 1
        }
        let ranges = buckets
        order.withUnsafeMutableBufferPointer { buffer in
            // Each stripe sorts only its own buckets.
            nonisolated(unsafe) let output = buffer
            let bucketCount = ranges.count
            let stripes = min(bucketCount, 64)
            guard stripes > 0 else { return }
            DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                let lower = bucketCount * stripe / stripes
                let upper = bucketCount * (stripe + 1) / stripes
                for bucket in ranges[lower..<upper] where bucket.count > 1 {
                    var slice = UnsafeMutableBufferPointer(rebasing: output[bucket])
                    slice.sort { edgeLess(raw[$0], raw[$1]) }
                }
            }
        }
        return order.map { raw[$0] }
    }

    private static func edgeLess(
        _ lhs: (parent: NTFSFileReference, child: NTFSFileReference, name: [UInt16], namespace: UInt8),
        _ rhs: (parent: NTFSFileReference, child: NTFSFileReference, name: [UInt16], namespace: UInt8)
    ) -> Bool {
        if lhs.parent.rawValue != rhs.parent.rawValue {
            return lhs.parent.rawValue < rhs.parent.rawValue
        }
        if lhs.name != rhs.name {
            return lhs.name.lexicographicallyPrecedes(rhs.name)
        }
        if lhs.child.rawValue != rhs.child.rawValue {
            return lhs.child.rawValue < rhs.child.rawValue
        }
        return lhs.namespace < rhs.namespace
    }

    private static func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) |
            UInt32(bytes[offset + 1]) << 8 |
            UInt32(bytes[offset + 2]) << 16 |
            UInt32(bytes[offset + 3]) << 24
    }

    private static func isVolumeMount(
        identity: NTFSFileReference,
        attributes: [CompactAttribute]
    ) throws -> Bool {
        guard let attribute = attributes.first(where: {
            $0.typeCode == NTFSAttribute.reparsePointType
        }), case let .resident(length, semanticValue) = attribute.form,
            length >= 16,
            let value = semanticValue
        else {
            throw NTFSSemanticIndexError.malformedMountPointValue(identity)
        }
        let substituteOffset = Int(readUInt16(value, at: 8))
        let substituteLength = Int(readUInt16(value, at: 10))
        guard substituteLength.isMultiple(of: 2),
              substituteOffset <= Int.max - 16,
              16 + substituteOffset <= value.count,
              substituteLength <= value.count - (16 + substituteOffset)
        else {
            throw NTFSSemanticIndexError.malformedMountPointValue(identity)
        }
        let start = 16 + substituteOffset
        let units = stride(from: start, to: start + substituteLength, by: 2).map {
            readUInt16(value, at: $0)
        }
        let target = String(decoding: units, as: UTF16.self).lowercased()
        return target.hasPrefix("\\??\\volume{") && target.hasSuffix("\\")
    }

    private static func readUInt16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func add(
        _ lhs: UInt64,
        _ rhs: UInt64,
        identity: NTFSFileReference
    ) throws -> UInt64 {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else {
            throw NTFSSemanticIndexError.arithmeticOverflow(identity)
        }
        return result
    }

    private static func nonresidentLowestVCN(
        _ form: CompactAttribute.Form
    ) -> UInt64 {
        guard case let .nonresident(lowestVCN, _, _, _, _, _, _, _) = form else {
            return 0
        }
        return lowestVCN
    }
}
import Dispatch
