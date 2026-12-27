import DiskitScanner
import DiskitWindowsAdapter
import DiskitWindowsMFT
import DiskitWindowsMFTAdapter
import Foundation
import WinSDK

public enum NTFSLiveTreeComparisonError: Error, Equatable, Sendable {
    case allocationOverflow
    case identityMismatch(
        expectedVolume: UInt64,
        actualVolume: UInt64,
        expectedReference: UInt64,
        actualHigh: UInt64,
        actualLow: UInt64
    )
    case missingRoot
    case missingTerminalResult
    case missingTreeNode
    /// The named scan ended `.failed` with the scanner's error.
    case scanFailed(scan: NTFSLiveTreeComparisonScan, error: ScanFatalError)
    /// The named scan ended `.cancelled` with the scanner's reason.
    case scanCancelled(scan: NTFSLiveTreeComparisonScan, reason: CancellationReason)
    /// Two nodes reached the same raw-name path; carries its display spelling.
    case duplicatePath(String)
}

/// Which scan an error comes from: the four `compare(path:)` runs, named as
/// in `NTFSLiveTreeComparisonResult`, or a `normalizedSignature` call.
public enum NTFSLiveTreeComparisonScan: Equatable, Sendable {
    case ordinary
    case mft
    case mftTraversalOracle
    case mftProductPath
    case standalone
}

public struct NTFSNormalizedTreeSignature: Equatable, Sendable {
    public let nodeCount: Int
    public let allocatedBytes: UInt64
    public let terminalIssueCount: UInt64
    public let terminalIssueCounts: [ScanIssueCount]
    public let state: CoreScanState
    public let digest: String
    /// Cloud or HSM placeholders (`.dataless`) by kind, and the bytes the
    /// placeholder files report locally. Reported, not compared.
    public let placeholderDirectories: Int
    public let placeholderFiles: Int
    public let placeholderFileBytes: UInt64

    public init(
        nodeCount: Int,
        allocatedBytes: UInt64,
        terminalIssueCount: UInt64,
        terminalIssueCounts: [ScanIssueCount],
        state: CoreScanState,
        digest: String,
        placeholderDirectories: Int = 0,
        placeholderFiles: Int = 0,
        placeholderFileBytes: UInt64 = 0
    ) {
        self.nodeCount = nodeCount
        self.allocatedBytes = allocatedBytes
        self.terminalIssueCount = terminalIssueCount
        self.terminalIssueCounts = terminalIssueCounts
        self.state = state
        self.digest = digest
        self.placeholderDirectories = placeholderDirectories
        self.placeholderFiles = placeholderFiles
        self.placeholderFileBytes = placeholderFileBytes
    }

    public var contentMatchesKey: ContentMatchesKey {
        ContentMatchesKey(
            nodeCount: nodeCount,
            allocatedBytes: allocatedBytes,
            terminalIssueCount: terminalIssueCount,
            terminalIssueCounts: terminalIssueCounts,
            digest: digest
        )
    }

    public struct ContentMatchesKey: Equatable, Sendable {
        public let nodeCount: Int
        public let allocatedBytes: UInt64
        public let terminalIssueCount: UInt64
        public let terminalIssueCounts: [ScanIssueCount]
        public let digest: String
    }
}

public struct NTFSLiveTreeComparisonResult: Sendable {
    public let path: String
    public let selectedReference: NTFSFileReference
    public let mutationBoundary: NTFSMutationBoundary
    public let ordinary: NTFSNormalizedTreeSignature
    public let mft: NTFSNormalizedTreeSignature
    public let mftTraversalOracle: NTFSNormalizedTreeSignature
    /// The public MFT route: compact read, product index, projection and
    /// the scanner-owned import.
    public let mftProductPath: NTFSNormalizedTreeSignature
    public let mismatchCount: Int
    public let mismatchSamples: [NTFSNormalizedTreeMismatch]

    public var importMatchesTraversal: Bool {
        mft.contentMatchesKey == mftTraversalOracle.contentMatchesKey
    }

    public var productPathMatchesOracle: Bool {
        mftProductPath.contentMatchesKey == mftTraversalOracle.contentMatchesKey
    }

    public var equivalent: Bool {
        ordinary.contentMatchesKey == mft.contentMatchesKey
            && importMatchesTraversal
            && productPathMatchesOracle
    }
}

public struct NTFSNormalizedTreeMismatch: Sendable {
    public let path: String
    public let ordinary: String?
    public let mft: String?
}

public enum NTFSLiveTreeComparison {
    static func sha256ForTesting(_ bytes: [UInt8]) -> String {
        var hash = SHA256()
        hash.append(bytes: bytes)
        return hash.finalize().map {
            String(format: "%02x", $0)
        }.joined()
    }

    public static func compare(path pathValue: String) async throws
        -> NTFSLiveTreeComparisonResult
    {
        let (path, identity) = try NTFSPathIdentity.normalize(path: pathValue)
        var builder = NTFSSemanticIndexBuilder()
        let stream = try NTFSNativeMFTReader.read(
            driveRoot: path.driveRoot,
            consume: { number, record in
                builder.consume(recordNumber: number, record: record)
            }
        )
        let index = try builder.finish(
            bytesPerCluster: stream.geometry.bytesPerCluster
        )
        guard let rootNode = index.nodes.first(where: {
            $0.identity.recordNumber == 5
        }) else {
            throw NTFSLiveTreeComparisonError.missingRoot
        }
        let volumeRoot = NTFSFileReference(
            rawValue: 5 | UInt64(rootNode.identity.sequenceNumber) << 48
        )
        let selected = try index.resolve(
            from: volumeRoot,
            components: path.components
        )
        guard identity.matches(
            selected,
            volumeSerialNumber: stream.geometry.volumeSerialNumber
        ) else {
            throw NTFSLiveTreeComparisonError.identityMismatch(
                expectedVolume: stream.geometry.volumeSerialNumber,
                actualVolume: identity.volumeSerialNumber,
                expectedReference: selected.rawValue,
                actualHigh: identity.high,
                actualLow: identity.low
            )
        }

        let subtree = try index.projectedIndex(root: selected)
        let mftAdapter = try NTFSSemanticTraversalAdapter(
            index: subtree,
            root: selected,
            volumeSerialNumber: stream.geometry.volumeSerialNumber
        )
        let ordinaryTree = try await normalizedTree(
            for: WindowsMetadataAdapter().scanRootToken(atPath: pathValue),
            scan: .ordinary
        )
        let mftTree = try await normalizedTree(
            for: mftAdapter.importScanRootToken(displayName: "."),
            scan: .mft
        )
        let mftTraversalTree = try await normalizedTree(
            for: mftAdapter.traversalScanRootToken(displayName: "."),
            scan: .mftTraversalOracle
        )
        let productTree = try await normalizedTree(
            for: productPathRoot(path: path, pathValue: pathValue),
            scan: .mftProductPath
        )
        let mismatchedPaths = Set(ordinaryTree.rows.keys)
            .union(mftTree.rows.keys)
            .filter {
                let ordinary = ordinaryTree.rows[$0]
                let mft = mftTree.rows[$0]
                return ordinary?.description != mft?.description
                    || ordinary?.ownerKey != mft?.ownerKey
            }
            .sorted { $0.lexicographicallyPrecedes($1) }
        return NTFSLiveTreeComparisonResult(
            path: pathValue,
            selectedReference: selected,
            mutationBoundary: stream.mutationBoundary,
            ordinary: ordinaryTree.signature,
            mft: mftTree.signature,
            mftTraversalOracle: mftTraversalTree.signature,
            mftProductPath: productTree.signature,
            mismatchCount: mismatchedPaths.count,
            mismatchSamples: mismatchedPaths.prefix(20).compactMap { path in
                guard let row = ordinaryTree.rows[path] ?? mftTree.rows[path]
                else { return nil }
                return NTFSNormalizedTreeMismatch(
                    path: row.displayPath,
                    ordinary: ordinaryTree.rows[path]?.description,
                    mft: mftTree.rows[path]?.description
                )
            }
        )
    }

    /// Reads the volume again the way a public MFT scan does.
    private static func productPathRoot(
        path: NTFSSemanticAbsolutePath,
        pathValue: String
    ) throws -> ScanRootToken {
        let semantic = try NTFSSemanticMFTReader.read(driveRoot: path.driveRoot)
        let index = semantic.index
        guard let rootNode = index.nodes.first(where: {
            $0.identity.recordNumber == 5
        }) else {
            throw NTFSLiveTreeComparisonError.missingRoot
        }
        let volumeRoot = NTFSFileReference(
            rawValue: 5 | UInt64(rootNode.identity.sequenceNumber) << 48
        )
        let selected = try index.resolve(from: volumeRoot, components: path.components)
        let subtree = selected == volumeRoot
            ? index
            : try index.projectedIndex(root: selected)
        return try NTFSSemanticTraversalAdapter(
            index: subtree,
            root: selected,
            volumeSerialNumber: semantic.summary.geometry.volumeSerialNumber
        ).importScanRootToken(displayName: ".")
    }

    public static func normalizedSignature(
        for root: ScanRootToken
    ) async throws -> NTFSNormalizedTreeSignature {
        try await normalizedTree(for: root, scan: .standalone).signature
    }

    struct NormalizedRow {
        /// The node's path spelled with repaired display names, for output.
        let displayPath: String
        let description: String
        let ownerKey: [UInt8]?
    }

    struct NormalizedTree {
        let signature: NTFSNormalizedTreeSignature
        /// Keyed by the raw-name path (`appendPathComponent` per component
        /// below the root, empty for the root): lossless, unlike displayPath.
        let rows: [[UInt8]: NormalizedRow]
    }

    static func normalizedTree(
        for root: ScanRootToken,
        scan: NTFSLiveTreeComparisonScan
    ) async throws -> NormalizedTree {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: root,
            progress: ProgressPolicy(emitsChangeNotices: false),
            maximumConcurrentDirectories: 1
        ))
        var terminalProgress: ScanProgress?
        events: for await event in handle.events {
            switch event {
            case let .finished(finished):
                terminalProgress = finished.progress
                break events
            case let .failed(failed):
                throw NTFSLiveTreeComparisonError.scanFailed(
                    scan: scan,
                    error: failed.error
                )
            case let .cancelled(cancelled):
                throw NTFSLiveTreeComparisonError.scanCancelled(
                    scan: scan,
                    reason: cancelled.reason
                )
            case .started, .changed, .snapshotInvalidated:
                continue
            }
        }
        // The stream ends without a terminal only when this task is cancelled.
        guard let terminalProgress else {
            throw NTFSLiveTreeComparisonError.missingTerminalResult
        }

        let summary = try await service.summary(handle.id)
        var itemsByID: [NodeID: HierarchyItem] = [:]
        var pendingFocuses = [summary.root.id]
        var queriedFocuses: Set<NodeID> = []
        while let focus = pendingFocuses.popLast() {
            guard queriedFocuses.insert(focus).inserted else { continue }
            let page = try await service.projection(HierarchyQuery(
                scan: handle.id,
                focusedNode: focus,
                visibleDepth: 64
            ))
            for item in page.items {
                itemsByID[item.record.id] = item
                if item.hasHiddenDescendants {
                    pendingFocuses.append(item.record.id)
                }
            }
        }
        let allItems = Array(itemsByID.values)
        // Paths are keyed by the raw comparison names, never the repaired
        // display names, which can coincide for distinct siblings.
        var paths: [NodeID: [UInt8]] = [:]
        var displayPaths: [NodeID: String] = [:]
        paths.reserveCapacity(allItems.count)
        displayPaths.reserveCapacity(allItems.count)
        var pendingItems = allItems
        while !pendingItems.isEmpty {
            var deferred: [HierarchyItem] = []
            deferred.reserveCapacity(pendingItems.count)
            var resolvedAny = false
            for item in pendingItems {
                if let parent = item.record.parent {
                    guard var path = paths[parent],
                          let parentDisplay = displayPaths[parent]
                    else {
                        deferred.append(item)
                        continue
                    }
                    appendPathComponent(item.comparisonName, to: &path)
                    paths[item.record.id] = path
                    displayPaths[item.record.id] =
                        parentDisplay + "/" + item.displayName
                } else {
                    // The root's own name differs between the scans.
                    paths[item.record.id] = []
                    displayPaths[item.record.id] = "."
                }
                resolvedAny = true
            }
            guard resolvedAny else {
                throw NTFSLiveTreeComparisonError.missingTreeNode
            }
            pendingItems = deferred
        }
        let sortedItems = try allItems.sorted {
            guard let lhs = paths[$0.record.id],
                  let rhs = paths[$1.record.id]
            else {
                throw NTFSLiveTreeComparisonError.missingTreeNode
            }
            return lhs.lexicographicallyPrecedes(rhs)
        }

        var hash = SHA256()
        var rows: [[UInt8]: NormalizedRow] = [:]
        rows.reserveCapacity(sortedItems.count)
        hash.append(string: "diskit-ntfs-live-tree-signature-v2")
        hash.append(uint64: UInt64(sortedItems.count))
        for item in sortedItems {
            guard let path = paths[item.record.id],
                  let displayPath = displayPaths[item.record.id]
            else {
                throw NTFSLiveTreeComparisonError.missingTreeNode
            }
            hash.append(lengthPrefixed: path)
            hash.append(byte: item.record.kind.rawValue)
            if let reported = item.record.reportedBytes {
                hash.append(byte: 1)
                hash.append(uint64: reported)
            } else {
                hash.append(byte: 0)
            }
            hash.append(uint64: item.record.contributedBytes)
            hash.append(uint64: item.record.aggregateBytes)
            append(item.record.completeness, to: &hash)
            hash.append(uint16: item.record.flags.rawValue)
            var ownerKey: [UInt8]?
            if let owner = item.record.storageOwner {
                guard let ownerPath = paths[owner] else {
                    throw NTFSLiveTreeComparisonError.missingTreeNode
                }
                hash.append(byte: 1)
                hash.append(lengthPrefixed: ownerPath)
                ownerKey = ownerPath
            } else {
                hash.append(byte: 0)
            }
            let row = NormalizedRow(
                displayPath: displayPath,
                description: rowDescription(
                    item.record,
                    displayPaths: displayPaths
                ),
                ownerKey: ownerKey
            )
            // Unreachable from an adapter (one raw name per directory entry);
            // refused rather than letting one row hide the other.
            guard rows.updateValue(row, forKey: path) == nil else {
                throw NTFSLiveTreeComparisonError.duplicatePath(displayPath)
            }
        }
        let issueCounts = terminalProgress.issueCounts.sorted {
            $0.category.rawValue < $1.category.rawValue
        }
        hash.append(uint64: terminalProgress.issueCount)
        hash.append(uint64: UInt64(issueCounts.count))
        for issue in issueCounts {
            hash.append(uint64: UInt64(issue.category.rawValue))
            hash.append(uint64: issue.count)
        }
        let placeholders = allItems.filter { $0.record.flags.contains(.dataless) }
        let placeholderFiles = placeholders.filter { $0.record.kind != .directory }
        return NormalizedTree(
            signature: NTFSNormalizedTreeSignature(
                nodeCount: allItems.count,
                allocatedBytes: summary.root.aggregateBytes,
                terminalIssueCount: terminalProgress.issueCount,
                terminalIssueCounts: issueCounts,
                state: summary.state,
                digest: hash.finalize().map {
                    String(format: "%02x", $0)
                }.joined(),
                placeholderDirectories: placeholders.count - placeholderFiles.count,
                placeholderFiles: placeholderFiles.count,
                placeholderFileBytes: placeholderFiles.reduce(0) { $0 &+ ($1.record.reportedBytes ?? 0) }
            ),
            rows: rows
        )
    }

    /// Appends one name as its byte count (UInt64, little-endian) and its raw
    /// comparison bytes, so distinct component sequences never share a key.
    private static func appendPathComponent(
        _ name: [UInt8],
        to path: inout [UInt8]
    ) {
        withUnsafeBytes(of: UInt64(name.count).littleEndian) {
            path.append(contentsOf: $0)
        }
        path.append(contentsOf: name)
    }

    private static func rowDescription(
        _ record: NodeRecord,
        displayPaths: [NodeID: String]
    ) -> String {
        let reported = record.reportedBytes.map(String.init) ?? "nil"
        let completeness: String
        switch record.completeness {
        case .discovering:
            completeness = "discovering"
        case .complete:
            completeness = "complete"
        case let .incomplete(knownBytes, reasons):
            completeness = "incomplete:\(knownBytes):\(reasons.rawValue)"
        }
        let owner = record.storageOwner.flatMap { displayPaths[$0] } ?? "nil"
        return [
            "kind=\(record.kind.rawValue)",
            "reported=\(reported)",
            "contributed=\(record.contributedBytes)",
            "aggregate=\(record.aggregateBytes)",
            "completeness=\(completeness)",
            "flags=\(record.flags.rawValue)",
            "owner=\(owner)",
        ].joined(separator: ";")
    }

    private static func append(
        _ completeness: AggregateCompleteness,
        to hash: inout SHA256
    ) {
        switch completeness {
        case .discovering:
            hash.append(byte: 0)
        case .complete:
            hash.append(byte: 1)
        case let .incomplete(knownBytes, reasons):
            hash.append(byte: 2)
            hash.append(uint64: knownBytes)
            hash.append(uint16: reasons.rawValue)
        }
    }
}

private struct SHA256 {
    private static let initial: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
        0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
        0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
        0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
        0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
        0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
        0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    private var state = Self.initial
    // The pending block, processed and emptied (keeping its storage) each
    // time it reaches 64 bytes.
    private var buffer: [UInt8] = []
    // The message schedule, rewritten whole for every block.
    private var words = [UInt32](repeating: 0, count: 64)
    private var byteCount: UInt64 = 0

    mutating func append(byte: UInt8) {
        append(bytes: CollectionOfOne(byte))
    }

    mutating func append(uint16: UInt16) {
        withUnsafeBytes(of: uint16.littleEndian) { append(bytes: $0) }
    }

    mutating func append(uint64: UInt64) {
        withUnsafeBytes(of: uint64.littleEndian) { append(bytes: $0) }
    }

    mutating func append(string: String) {
        append(bytes: string.utf8)
    }

    mutating func append(lengthPrefixed bytes: [UInt8]) {
        append(uint64: UInt64(bytes.count))
        append(bytes: bytes)
    }

    mutating func append(bytes: some Collection<UInt8>) {
        byteCount &+= UInt64(bytes.count)
        for byte in bytes {
            push(byte)
        }
    }

    mutating func finalize() -> [UInt8] {
        let bitCount = byteCount &* 8
        push(0x80)
        while buffer.count != 56 {
            push(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            push(UInt8(truncatingIfNeeded: bitCount >> UInt64(shift)))
        }
        return state.flatMap { word in
            stride(from: 24, through: 0, by: -8).map {
                UInt8(truncatingIfNeeded: word >> UInt32($0))
            }
        }
    }

    private mutating func push(_ byte: UInt8) {
        buffer.append(byte)
        if buffer.count == 64 {
            process()
            buffer.removeAll(keepingCapacity: true)
        }
    }

    private mutating func process() {
        for index in 0..<16 {
            let offset = index * 4
            words[index] =
                UInt32(buffer[offset]) << 24 |
                UInt32(buffer[offset + 1]) << 16 |
                UInt32(buffer[offset + 2]) << 8 |
                UInt32(buffer[offset + 3])
        }
        for index in 16..<64 {
            let a = words[index - 15]
            let b = words[index - 2]
            let s0 = rotateRight(a, by: 7) ^ rotateRight(a, by: 18) ^ (a >> 3)
            let s1 = rotateRight(b, by: 17) ^ rotateRight(b, by: 19) ^ (b >> 10)
            words[index] = words[index - 16] &+ s0 &+ words[index - 7] &+ s1
        }
        var a = state[0]
        var b = state[1]
        var c = state[2]
        var d = state[3]
        var e = state[4]
        var f = state[5]
        var g = state[6]
        var h = state[7]
        for index in 0..<64 {
            let sum1 = rotateRight(e, by: 6) ^ rotateRight(e, by: 11) ^
                rotateRight(e, by: 25)
            let choice = (e & f) ^ ((~e) & g)
            let temp1 = h &+ sum1 &+ choice &+ Self.constants[index] &+
                words[index]
            let sum0 = rotateRight(a, by: 2) ^ rotateRight(a, by: 13) ^
                rotateRight(a, by: 22)
            let majority = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = sum0 &+ majority
            h = g
            g = f
            f = e
            e = d &+ temp1
            d = c
            c = b
            b = a
            a = temp1 &+ temp2
        }
        state[0] &+= a
        state[1] &+= b
        state[2] &+= c
        state[3] &+= d
        state[4] &+= e
        state[5] &+= f
        state[6] &+= g
        state[7] &+= h
    }

    private func rotateRight(_ value: UInt32, by amount: UInt32) -> UInt32 {
        (value >> amount) | (value << (32 - amount))
    }
}
