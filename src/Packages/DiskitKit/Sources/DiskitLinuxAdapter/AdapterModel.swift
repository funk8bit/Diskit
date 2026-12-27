import CDiskitLinux
import DiskitLocalization
import DiskitScanner
import Glibc

/// Namespace for the Linux filesystem adapter.
public enum DiskitLinuxAdapterModule {}

public typealias LinkPolicy = DiskitScanner.LinkPolicy
public typealias MountPolicy = DiskitScanner.MountPolicy

public enum LinuxAdapterError: Error, Equatable, Sendable {
    case invalidRoot
    case unsupportedRootKind
    case authorizationDenied
    case rootUnavailable
    case rootReplaced
    case io(operation: String, code: Int32)
}

/// People read the scanner's text for the same failure, or the system's text
/// for an errno code; the operation name stays in the Swift description only.
extension LinuxAdapterError: ProductMessageError {
    public var productMessage: ProductMessage {
        switch self {
        case .invalidRoot: ScanStartError.invalidOrExpiredRootToken.productMessage
        case .unsupportedRootKind: ScanStartError.unsupportedRootKind.productMessage
        case .authorizationDenied: ScanStartError.authorizationFailure.productMessage
        case .rootUnavailable: ScanStartError.unavailableRoot.productMessage
        case .rootReplaced: ScanFatalError.rootLost.productMessage
        case let .io(_, code):
            ProductMessage(.issues_errno_detail, arguments: ["code": String(code), "detail": String(cString: strerror(code))])
        }
    }
}

public enum LinuxEntryIssue: Error, Hashable, Sendable {
    case permissionDenied
    case vanished
    case replaced
    case metadataUnavailable
    case mountBoundary
    case targetOutsideRoot
    case brokenSymbolicLink
    case recoverableIO(code: Int32)
}

public struct LinuxEntryFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let mountPoint = Self(rawValue: 1 << 0)
    public static let followedSymbolicLink = Self(rawValue: 1 << 1)
}

struct LinuxFileIdentity: Hashable, Sendable {
    let scope: VolumeScopeID
    let inode: UInt64
}

struct LinuxFileMetadata: Sendable {
    let identity: LinuxFileIdentity
    let mode: mode_t
    let linkCount: UInt64
    let allocatedBytes: UInt64?
    let usedStatx: Bool
    let mountIDAvailable: Bool
}

public struct LinuxRootMetadata: Sendable {
    public let displayName: String
    public let reportedBytes: UInt64?
    let identity: LinuxFileIdentity

    public var discoveredEntry: DiscoveredEntry {
        DiscoveredEntry(
            displayName: displayName,
            kind: .directory,
            reportedBytes: reportedBytes,
            storageIdentity: .hardLink(StorageObjectKey(
                scope: identity.scope,
                object: identity.inode
            )),
            inspectionIdentity: AdapterInspectionIdentity(
                high: identity.scope.low,
                low: identity.inode
            )
        )
    }
}

public struct LinuxDirectoryEnumeration<Entry: Sendable>: Sendable {
    public let entries: [Entry]
    public let issues: [LinuxEntryIssue]
    public let stageTimings: TraversalStageTimings

    public var isComplete: Bool { issues.isEmpty }
}

public struct LinuxEntry: Sendable {
    /// Packed in the folder's names buffer when listed.
    public let name: DiscoveredName
    public let kind: NodeKind
    public let reportedBytes: UInt64?
    public let storageIdentity: StorageIdentity?
    public let inspectionIdentity: AdapterInspectionIdentity?
    public let flags: LinuxEntryFlags
    public let issues: [LinuxEntryIssue]
    public let directory: LinuxDirectoryHandle?

    /// Made on each read.
    public var displayName: String { name.display }
    /// Made on each read.
    public var comparisonName: [UInt8] { name.comparison }

    /// This entry with its packed name in the folder's finished buffer.
    func packing(_ names: [UInt8]) -> LinuxEntry {
        LinuxEntry(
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

extension LinuxEntry {
    /// An entry with an owned name, as entries were made before names were
    /// packed; declared here so the memberwise initializer stays.
    init(
        displayName: String,
        comparisonName: [UInt8],
        kind: NodeKind,
        reportedBytes: UInt64?,
        storageIdentity: StorageIdentity?,
        inspectionIdentity: AdapterInspectionIdentity?,
        flags: LinuxEntryFlags,
        issues: [LinuxEntryIssue],
        directory: LinuxDirectoryHandle?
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

public final class LinuxDirectoryHandle: @unchecked Sendable {
    enum ReopenPolicy: Sendable {
        case noFollowComponents
        case followBeneathRoot
    }

    private var retainedDescriptor: Int32?
    let rootLease: LinuxRootLease
    /// The folder's path beneath the root; nil for the root itself.
    let path: LinuxRelativePath?
    let identity: LinuxFileIdentity
    let reopenPolicy: ReopenPolicy
    /// Whether the scan's change monitor watched this folder when it was
    /// found, so its listing does not add the same watch again.
    var isWatched = false
    /// The scan that found this folder, set on the root before its listing
    /// and passed to each folder found beneath it; nil outside a scan.
    var scan: LinuxScanTraversal?

    var descriptor: Int32 {
        precondition(retainedDescriptor != nil, "directory descriptor was released")
        return retainedDescriptor!
    }

    var hasRetainedDescriptor: Bool { retainedDescriptor != nil }

    init(
        descriptor: Int32,
        rootLease: LinuxRootLease,
        path: LinuxRelativePath?,
        identity: LinuxFileIdentity,
        reopenPolicy: ReopenPolicy = .noFollowComponents,
        scan: LinuxScanTraversal? = nil
    ) {
        retainedDescriptor = descriptor
        self.rootLease = rootLease
        self.path = path
        self.identity = identity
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
/// (nil). The change monitor keeps the paths of the folders it watches after
/// their handles are gone. Never changed once made. Not `Sendable`, as
/// `ManagedBuffer`'s conformance is unavailable; only `@unchecked Sendable`
/// owners hold one.
final class LinuxRelativePath: ManagedBuffer<LinuxRelativePath.Shape, UInt8> {
    struct Shape {
        /// The parent folder's path; nil for a folder directly in the root.
        let parent: LinuxRelativePath?
        /// The bytes of this folder's own name.
        let count: Int32
        /// The names in the path, this folder's included.
        let depth: Int32
        /// The bytes of the whole path, separators included.
        let length: Int32
    }

    /// `parent`'s path followed by `name`, copied in.
    static func make(parent: LinuxRelativePath?, name: UnsafeRawBufferPointer) -> LinuxRelativePath {
        let count = Int32(name.count)
        let path = unsafeDowncast(create(minimumCapacity: name.count) { _ in
            Shape(
                parent: parent,
                count: count,
                depth: (parent?.header.depth ?? 0) + 1,
                length: parent.map { $0.header.length + 1 + count } ?? count
            )
        }, to: LinuxRelativePath.self)
        if let source = name.baseAddress {
            path.withUnsafeMutablePointerToElements {
                UnsafeMutableRawPointer($0).copyMemory(from: source, byteCount: name.count)
            }
        }
        return path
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
        try withUnsafeTemporaryAllocation(of: Unmanaged<LinuxRelativePath>.self, capacity: depth) { chain in
            // `self` holds every link, so the chain needs no retains.
            var node: LinuxRelativePath? = self
            var index = depth
            while let current = node {
                index -= 1
                (chain.baseAddress! + index).initialize(to: .passUnretained(current))
                node = current.header.parent
            }
            for link in chain { try link.takeUnretainedValue().withName(body) }
        }
    }

    /// The names from the root down, each copied, as the change monitor's
    /// notices carry them.
    static func components(_ path: LinuxRelativePath?) -> [[UInt8]] {
        guard let path else { return [] }
        var components: [[UInt8]] = []
        components.reserveCapacity(Int(path.header.depth))
        path.forEachName { components.append(Array($0)) }
        return components
    }

    /// Whether `prefix` is `path` or a path above it, compared in place.
    static func path(_ path: LinuxRelativePath?, startsWith prefix: [[UInt8]]) -> Bool {
        var excess = Int(path?.header.depth ?? 0) - prefix.count
        guard excess >= 0 else { return false }
        var node = path
        while excess > 0, let current = node {
            node = current.header.parent
            excess -= 1
        }
        var index = prefix.count
        while let current = node {
            index -= 1
            let component = prefix[index]
            guard current.withName({ $0.count == component.count && $0.elementsEqual(component) }) else {
                return false
            }
            node = current.header.parent
        }
        return true
    }

    /// Whether `names` are exactly `path`'s names, compared in place.
    static func path(_ path: LinuxRelativePath?, equals names: [[UInt8]]) -> Bool {
        Int(path?.header.depth ?? 0) == names.count && Self.path(path, startsWith: names)
    }

    /// Whether two paths name the same folder, compared in place.
    static func same(_ first: LinuxRelativePath?, _ second: LinuxRelativePath?) -> Bool {
        var first = first
        var second = second
        while let one = first, let other = second {
            if one === other { return true }
            guard one.header.length == other.header.length,
                  one.header.depth == other.header.depth,
                  one.withName({ name in other.withName { $0.elementsEqual(name) } }) else { return false }
            first = one.header.parent
            second = other.header.parent
        }
        return first == nil && second == nil
    }

    /// `path`, followed by `name` when given, joined by "/" and ended with a
    /// NUL, built on the stack, not zeroed, for the system call `body` makes.
    static func withNullTerminated<T>(
        _ path: LinuxRelativePath?,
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

public struct ResolvedLinuxRoot: Sendable {
    public let metadata: LinuxRootMetadata
    public let directory: LinuxDirectoryHandle
    /// What resolveRoot read from `directory`'s descriptor.
    let fileMetadata: LinuxFileMetadata
}

final class LinuxRootLease: @unchecked Sendable {
    let descriptor: Int32
    let identity: LinuxFileIdentity

    init(descriptor: Int32, identity: LinuxFileIdentity) {
        self.descriptor = descriptor
        self.identity = identity
    }

    deinit { close(descriptor) }
}
