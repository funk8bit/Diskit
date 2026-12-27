import Darwin
import DiskitLocalization
import DiskitScanner

/// Namespace for the macOS filesystem adapter.
public enum DiskitMacAdapterModule {}

public typealias LinkPolicy = DiskitScanner.LinkPolicy
public typealias MountPolicy = DiskitScanner.MountPolicy

public enum MacScanSource: Hashable, Sendable {
    case localAllocated
    case fileProvider
    case mountedNonLocal

    public var metric: ScanMetric {
        self == .localAllocated ? .allocatedBytes : .providerReportedBytes
    }
}

struct MacRootClassificationEvidence: Hashable, Sendable {
    let volumeIsLocal: Bool
    let isFileProviderManaged: Bool
}

public enum MacAdapterError: Error, Equatable, Sendable {
    case invalidRoot
    case unsupportedRootKind
    case authorizationDenied
    case rootUnavailable
    case rootReplaced
    case metadataOnlyPolicyUnavailable(Int32)
    case io(operation: String, code: Int32)
}

/// People read the scanner's text for the same failure, or the system's text
/// for an errno code; the operation name stays in the Swift description only.
extension MacAdapterError: ProductMessageError {
    public var productMessage: ProductMessage {
        switch self {
        case .invalidRoot: ScanStartError.invalidOrExpiredRootToken.productMessage
        case .unsupportedRootKind: ScanStartError.unsupportedRootKind.productMessage
        case .authorizationDenied: ScanStartError.authorizationFailure.productMessage
        case .rootUnavailable: ScanStartError.unavailableRoot.productMessage
        case .rootReplaced: ScanFatalError.rootLost.productMessage
        case .metadataOnlyPolicyUnavailable: ScanStartError.unsupportedMetricSource.productMessage
        case let .io(_, code):
            ProductMessage(.issues_errno_detail, arguments: ["code": String(code), "detail": String(cString: strerror(code))])
        }
    }
}

public enum MacEntryIssue: Error, Hashable, Sendable {
    case permissionDenied
    case vanished
    case replaced
    case metadataUnavailable
    case mountBoundary
    case targetOutsideRoot
    case brokenSymbolicLink
    case providerSizeOmitted
    case materializationRequired
    case recoverableIO(code: Int32)
}

public struct MacEntryFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let dataless = Self(rawValue: 1 << 0)
    public static let package = Self(rawValue: 1 << 1)
    public static let mountPoint = Self(rawValue: 1 << 2)
    public static let followedSymbolicLink = Self(rawValue: 1 << 3)
    public static let cloneMetadataAvailable = Self(rawValue: 1 << 4)
    public static let nonLocal = Self(rawValue: 1 << 5)
}

/// Raw, read-only evidence used by the opt-in APFS clone validation harness.
/// Production accounting still requires every gate represented here.
public struct MacCloneEvidence: Hashable, Sendable {
    public let cloneMappingSupported: Bool
    public let objectID: UInt64?
    public let allocatedBytes: UInt64?
    public let cloneID: UInt64?
    public let cloneReferenceCount: UInt32?
    public let sharesAllBlocks: Bool
    public let storageIdentity: StorageIdentity?
}

public struct MacRootMetadata: Hashable, Sendable {
    public let displayName: String
    public let kind: NodeKind
    public let scope: VolumeScopeID
    public let objectID: UInt64
    public let reportedBytes: UInt64?
    public let storageIdentity: StorageIdentity?
    public let flags: MacEntryFlags
    public let cloneMappingSupported: Bool
    public let isVolumeRoot: Bool
    public let scanSource: MacScanSource

    public var discoveredEntry: DiscoveredEntry {
        var nodeFlags: NodeFlags = []
        if scanSource != .localAllocated { nodeFlags.insert(.nonLocal) }
        if flags.contains(.dataless) { nodeFlags.insert(.dataless) }
        return DiscoveredEntry(
            displayName: displayName,
            kind: kind,
            reportedBytes: reportedBytes,
            storageIdentity: storageIdentity,
            flags: nodeFlags,
            inspectionIdentity: AdapterInspectionIdentity(high: scope.low, low: objectID)
        )
    }
}

public struct MacDirectoryEnumeration<Entry: Sendable>: Sendable {
    public let entries: [Entry]
    public let issues: [MacEntryIssue]
    public let stageTimings: TraversalStageTimings

    public var isComplete: Bool { issues.isEmpty }
}

public struct MacEntry: Sendable {
    /// Packed in the folder's names buffer when listed.
    public let name: DiscoveredName
    public let kind: NodeKind
    public let reportedBytes: UInt64?
    public let storageIdentity: StorageIdentity?
    public let inspectionIdentity: AdapterInspectionIdentity?
    public let flags: MacEntryFlags
    public let issues: [MacEntryIssue]
    public let directory: MacDirectoryHandle?

    /// Made on each read.
    public var displayName: String { name.display }
    /// Made on each read.
    public var comparisonName: [UInt8] { name.comparison }

    /// This entry with its packed name in the folder's finished buffer.
    func packing(_ names: [UInt8]) -> MacEntry {
        MacEntry(
            name: name.repacked(in: names),
            kind: kind,
            reportedBytes: reportedBytes,
            storageIdentity: storageIdentity,
            inspectionIdentity: inspectionIdentity,
            flags: flags,
            issues: issues,
            directory: directory
        )
    }

    public var discoveredEntry: DiscoveredEntry {
        var nodeFlags: NodeFlags = []
        if issues.contains(.permissionDenied) { nodeFlags.insert(.inaccessible) }
        if issues.contains(.vanished) { nodeFlags.insert(.vanished) }
        if issues.contains(.metadataUnavailable) { nodeFlags.insert(.metadataUnavailable) }
        if issues.contains(.mountBoundary) { nodeFlags.insert(.mountBoundary) }
        if flags.contains(.dataless) { nodeFlags.insert(.dataless) }
        if flags.contains(.nonLocal) { nodeFlags.insert(.nonLocal) }
        if flags.contains(.followedSymbolicLink) { nodeFlags.insert(.followedSymbolicLink) }
        return DiscoveredEntry(
            name: name,
            kind: kind,
            reportedBytes: reportedBytes,
            storageIdentity: storageIdentity,
            flags: nodeFlags,
            inspectionIdentity: inspectionIdentity
        )
    }
}

extension MacEntry {
    /// An entry with an owned name, as entries were made before names were
    /// packed; declared here so the memberwise initializer stays.
    init(
        displayName: String,
        comparisonName: [UInt8],
        kind: NodeKind,
        reportedBytes: UInt64?,
        storageIdentity: StorageIdentity?,
        inspectionIdentity: AdapterInspectionIdentity?,
        flags: MacEntryFlags,
        issues: [MacEntryIssue],
        directory: MacDirectoryHandle?
    ) {
        self.init(
            name: DiscoveredName(display: displayName, comparison: comparisonName),
            kind: kind,
            reportedBytes: reportedBytes,
            storageIdentity: storageIdentity,
            inspectionIdentity: inspectionIdentity,
            flags: flags,
            issues: issues,
            directory: directory
        )
    }
}

/// Owns a validated descriptor. The absolute display path is deliberately not
/// exposed; traversal authority remains the descriptor and root-relative bytes.
public final class MacDirectoryHandle: @unchecked Sendable {
    enum ReopenPolicy: Sendable {
        case noFollowComponents
        case followBeneathRoot
    }

    private var retainedDescriptor: Int32?
    let rootLease: RootDescriptorLease
    /// The folder's path beneath the root; nil for the root itself.
    let path: MacRelativePath?
    let identity: FileIdentity
    let scope: VolumeScopeID
    let reopenPolicy: ReopenPolicy
    /// The scan that found this folder, set on the root before its listing
    /// and passed to each folder found beneath it; nil outside a scan.
    var scan: MacScanTraversal?

    /// The path's names from the root down, each copied.
    var relativeComponents: [[UInt8]] { MacRelativePath.components(path) }

    var descriptor: Int32 {
        precondition(retainedDescriptor != nil, "directory descriptor was released")
        return retainedDescriptor!
    }

    var hasRetainedDescriptor: Bool { retainedDescriptor != nil }

    init(
        descriptor: Int32,
        rootLease: RootDescriptorLease,
        path: MacRelativePath?,
        identity: FileIdentity,
        scope: VolumeScopeID,
        reopenPolicy: ReopenPolicy = .noFollowComponents,
        scan: MacScanTraversal? = nil
    ) {
        retainedDescriptor = descriptor
        self.rootLease = rootLease
        self.path = path
        self.identity = identity
        self.scope = scope
        self.reopenPolicy = reopenPolicy
        self.scan = scan
    }

    func releaseDescriptor() {
        guard let retainedDescriptor else { return }
        self.retainedDescriptor = nil
        close(retainedDescriptor)
    }

    deinit {
        if let retainedDescriptor { close(retainedDescriptor) }
    }
}

/// A folder's path beneath the scan root: a link to its parent folder's path
/// and its own name, stored in this object, so a deep tree shares each prefix
/// rather than copying it for every folder. The root has no path
/// (nil). Never changed once made. Not `Sendable`, as `ManagedBuffer`'s
/// conformance is unavailable; only `@unchecked Sendable` handles hold one.
final class MacRelativePath: ManagedBuffer<MacRelativePath.Shape, UInt8> {
    struct Shape {
        /// The parent folder's path; nil for a folder directly in the root.
        let parent: MacRelativePath?
        /// The bytes of this folder's own name.
        let count: Int32
        /// The names in the path, this folder's included.
        let depth: Int32
        /// The bytes of the whole path, separators included.
        let length: Int32
    }

    /// `parent`'s path followed by `name`, copied in.
    static func make(parent: MacRelativePath?, name: UnsafeRawBufferPointer) -> MacRelativePath {
        let count = Int32(name.count)
        let path = unsafeDowncast(create(minimumCapacity: name.count) { _ in
            Shape(
                parent: parent,
                count: count,
                depth: (parent?.header.depth ?? 0) + 1,
                length: parent.map { $0.header.length + 1 + count } ?? count
            )
        }, to: MacRelativePath.self)
        if let source = name.baseAddress {
            path.withUnsafeMutablePointerToElements {
                UnsafeMutableRawPointer($0).copyMemory(from: source, byteCount: name.count)
            }
        }
        return path
    }

    /// The path's first name's folder, directly in the root.
    var first: MacRelativePath {
        var node = self
        while let parent = node.header.parent { node = parent }
        return node
    }

    /// This folder's own name, in place.
    func withName<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        try withUnsafeMutablePointerToElements {
            try body(UnsafeRawBufferPointer(start: $0, count: Int(header.count)))
        }
    }

    /// Calls `body` with each name in the path, from the root down, in place.
    func forEachName(_ body: (UnsafeRawBufferPointer) throws -> Void) rethrows {
        let depth = Int(header.depth)
        try withUnsafeTemporaryAllocation(of: Unmanaged<MacRelativePath>.self, capacity: depth) { chain in
            // `self` holds every link, so the chain needs no retains.
            var node: MacRelativePath? = self
            var index = depth
            while let current = node {
                index -= 1
                (chain.baseAddress! + index).initialize(to: .passUnretained(current))
                node = current.header.parent
            }
            for link in chain { try link.takeUnretainedValue().withName(body) }
        }
    }

    /// The names from the root down, each copied.
    static func components(_ path: MacRelativePath?) -> [[UInt8]] {
        guard let path else { return [] }
        var components: [[UInt8]] = []
        components.reserveCapacity(Int(path.header.depth))
        path.forEachName { components.append(Array($0)) }
        return components
    }

    /// `path`, followed by `name` when given, joined by "/" and ended with a
    /// NUL, built on the stack, not zeroed, for the system call `body` makes.
    static func withNullTerminated<T>(
        _ path: MacRelativePath?,
        appending name: UnsafeRawBufferPointer? = nil,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) rethrows -> T {
        let pathLength = Int(path?.header.length ?? 0)
        let count = name.map { pathLength + (path == nil ? 0 : 1) + $0.count } ?? pathLength
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count + 1) { buffer in
            let start = UnsafeMutableRawPointer(buffer.baseAddress!)
            var end = count
            buffer[end] = 0
            func prepend(_ bytes: UnsafeRawBufferPointer) {
                end -= bytes.count
                if let source = bytes.baseAddress { (start + end).copyMemory(from: source, byteCount: bytes.count) }
            }
            if let name {
                prepend(name)
                if path != nil {
                    end -= 1
                    buffer[end] = 47
                }
            }
            var node = path
            while let current = node {
                current.withName(prepend)
                node = current.header.parent
                if node != nil {
                    end -= 1
                    buffer[end] = 47
                }
            }
            return try buffer.withMemoryRebound(to: CChar.self) { try body($0.baseAddress!) }
        }
    }
}

public struct ResolvedMacRoot: Sendable {
    public let metadata: MacRootMetadata
    public let directory: MacDirectoryHandle
    /// What resolveRoot read the root's local volume to be mounted from; nil
    /// when the volume isn't local or couldn't be read.
    let localVolumeSource: String?
}

struct FileIdentity: Hashable, Sendable {
    let device: UInt64
    let object: UInt64
}

final class RootDescriptorLease: @unchecked Sendable {
    let descriptor: Int32
    let scope: VolumeScopeID
    let cloneMappingSupported: Bool
    let scanSource: MacScanSource

    init(
        descriptor: Int32,
        scope: VolumeScopeID,
        cloneMappingSupported: Bool,
        scanSource: MacScanSource
    ) {
        self.descriptor = descriptor
        self.scope = scope
        self.cloneMappingSupported = cloneMappingSupported
        self.scanSource = scanSource
    }

    deinit { close(descriptor) }
}
