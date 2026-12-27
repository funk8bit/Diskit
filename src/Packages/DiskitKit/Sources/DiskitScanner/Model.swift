/// Namespace for the portable scanner core.
public enum DiskitScannerModule {}

public struct ScanID: RawRepresentable, Hashable, Comparable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct NodeID: RawRepresentable, Hashable, Comparable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct Revision: RawRepresentable, Hashable, Comparable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct NameID: RawRepresentable, Hashable, Comparable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Adapter-defined storage scope. Its words have no scanner-level meaning.
public struct VolumeScopeID: Hashable, Sendable {
    public let high: UInt64
    public let low: UInt64

    public init(high: UInt64 = 0, low: UInt64) {
        self.high = high
        self.low = low
    }
}

/// Opaque storage identity supplied by an adapter after platform validation.
public struct StorageObjectKey: Hashable, Sendable {
    public let scope: VolumeScopeID
    public let object: UInt64

    public init(scope: VolumeScopeID, object: UInt64) {
        self.scope = scope
        self.object = object
    }
}

public enum StorageIdentity: Hashable, Sendable {
    case hardLink(StorageObjectKey)
    case fullClone(StorageObjectKey)
}

/// Adapter-defined identity used only for action-time target revalidation.
public struct AdapterInspectionIdentity: Hashable, Sendable {
    public let high: UInt64
    public let low: UInt64

    public init(high: UInt64, low: UInt64) {
        self.high = high
        self.low = low
    }
}

public enum NodeKind: UInt8, Hashable, Sendable {
    case regularFile
    case directory
    case packageDirectory
    case symbolicLink
    case other

    public var isContainer: Bool {
        self == .directory || self == .packageDirectory
    }
}

public struct NodeFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let inaccessible = Self(rawValue: 1 << 0)
    public static let vanished = Self(rawValue: 1 << 1)
    public static let metadataUnavailable = Self(rawValue: 1 << 2)
    public static let mountBoundary = Self(rawValue: 1 << 3)
    public static let nonLocal = Self(rawValue: 1 << 4)
    public static let storageOwner = Self(rawValue: 1 << 5)
    public static let storageReference = Self(rawValue: 1 << 6)
    public static let repeatedDirectory = Self(rawValue: 1 << 7)
    public static let arithmeticOverflow = Self(rawValue: 1 << 8)
    public static let cancelled = Self(rawValue: 1 << 9)
    public static let dataless = Self(rawValue: 1 << 10)
    public static let followedSymbolicLink = Self(rawValue: 1 << 11)
}

public struct IncompletenessReasons: OptionSet, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let unknownBytes = Self(rawValue: 1 << 0)
    public static let unknownDescendants = Self(rawValue: 1 << 1)
    public static let arithmeticOverflow = Self(rawValue: 1 << 2)
    public static let cancelled = Self(rawValue: 1 << 3)
}

public enum AggregateCompleteness: Hashable, Sendable {
    case discovering
    case complete
    case incomplete(knownBytes: UInt64, reasonSummary: IncompletenessReasons)
}

public enum NodeLifecycle: UInt8, Hashable, Sendable {
    case discovered
    case enumerating
    case complete
}

public enum CancellationReason: Hashable, Sendable {
    case requested
    case insufficientMemory
}

public enum CoreScanState: Hashable, Sendable {
    case active
    case completed
    case stale
    case cancelling(CancellationReason)
    case cancelled(CancellationReason)
    case failed(ScanFatalError)
}

public struct UnaccountedSpaceRecord: Hashable, Sendable {
    public let bytes: UInt64
    public let volumeUsedBytes: UInt64
    public let volumeCapacityBytes: UInt64

    public init(bytes: UInt64, volumeUsedBytes: UInt64, volumeCapacityBytes: UInt64) {
        self.bytes = bytes
        self.volumeUsedBytes = volumeUsedBytes
        self.volumeCapacityBytes = volumeCapacityBytes
    }
}

public struct NodeRecord: Hashable, Sendable {
    public let id: NodeID
    public let parent: NodeID?
    public let name: NameID
    public let kind: NodeKind
    public let reportedBytes: UInt64?
    public let contributedBytes: UInt64
    public let aggregateBytes: UInt64
    public let completeness: AggregateCompleteness
    public let lifecycle: NodeLifecycle
    public let flags: NodeFlags
    public let storageOwner: NodeID?
}

public struct TreeSnapshot: Sendable {
    public let scan: ScanID
    public let revision: Revision
    public let state: CoreScanState
    public let root: NodeID
    public let records: [NodeRecord]
    /// The store's names at this revision, shared with it.
    /// simplified: a store that interns a name after a snapshot copies its
    /// whole arena once, as every snapshot copied the name arrays before.
    /// Upgrade path: an append-only shared buffer that each snapshot reads up
    /// to its own count.
    let nameArena: NameArena
    public let unaccountedSpace: UnaccountedSpaceRecord?
    let firstChildren: [NodeID?]
    let nextSiblings: [NodeID?]

    /// Every name's display string, made on each read.
    public var names: [String] { (0 ..< nameArena.count).map(nameArena.display) }

    public func displayName(for id: NameID) -> String? {
        nameArena.contains(id) ? nameArena.display(Int(id.rawValue)) : nil
    }

    /// Whether `id` names an entry; an ID whose entry a folder rescan removed
    /// keeps its place in `records`, without a parent.
    func contains(_ id: NodeID) -> Bool {
        let index = Int(id.rawValue)
        return records.indices.contains(index) && (index == 0 || records[index].parent != nil)
    }

    /// Appends `id`'s children to `buffer`, in insertion order, each as
    /// `element` makes it, building no array of its own.
    func appendChildren<Element>(
        of id: NodeID,
        to buffer: inout [Element],
        _ element: (NodeID) -> Element
    ) {
        let index = Int(id.rawValue)
        guard firstChildren.indices.contains(index) else { return }
        // The links run newest first: append in that order, then reverse
        // the appended run in place.
        let start = buffer.count
        var child = firstChildren[index]
        while let current = child {
            buffer.append(element(current))
            child = nextSiblings[Int(current.rawValue)]
        }
        var low = start
        var high = buffer.count - 1
        while low < high {
            buffer.swapAt(low, high)
            low += 1
            high -= 1
        }
    }
}

public struct CoreStorageMetrics: Hashable, Sendable {
    public let nodeCount: Int
    public let nodeStride: Int
    public let arenaCapacityBytes: Int
}

/// One already-validated entry delivered by a platform adapter.
public struct DiscoveredEntry: Hashable, Sendable {
    public let name: DiscoveredName
    public let kind: NodeKind
    public let reportedBytes: UInt64?
    public let storageIdentity: StorageIdentity?
    public let flags: NodeFlags
    public let inspectionIdentity: AdapterInspectionIdentity?

    public init(
        displayName: String,
        comparisonName: [UInt8]? = nil,
        kind: NodeKind,
        reportedBytes: UInt64?,
        storageIdentity: StorageIdentity? = nil,
        flags: NodeFlags = [],
        inspectionIdentity: AdapterInspectionIdentity? = nil
    ) {
        self.init(
            name: DiscoveredName(display: displayName, comparison: comparisonName),
            kind: kind,
            reportedBytes: reportedBytes,
            storageIdentity: storageIdentity,
            flags: flags,
            inspectionIdentity: inspectionIdentity
        )
    }

    /// An entry whose name may be packed in its folder's buffer.
    public init(
        name: DiscoveredName,
        kind: NodeKind,
        reportedBytes: UInt64?,
        storageIdentity: StorageIdentity? = nil,
        flags: NodeFlags = [],
        inspectionIdentity: AdapterInspectionIdentity? = nil
    ) {
        self.name = name
        self.kind = kind
        self.reportedBytes = reportedBytes
        self.storageIdentity = storageIdentity
        self.flags = flags
        self.inspectionIdentity = inspectionIdentity
    }

    /// Made on each read when the name is packed.
    public var displayName: String { name.display }
    /// Made on each read when the name is packed.
    public var comparisonName: [UInt8] { name.comparison }
}

public enum TreeStoreError: Error, Equatable, Sendable {
    case invalidParent(NodeID)
    case invalidNode(NodeID)
    case parentIsNotContainer(NodeID)
    case capacityExceeded
    case scanIsCancelling
    case invalidLifecycleTransition(NodeID)
}
