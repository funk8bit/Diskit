import Darwin
import DiskitScanner
import Foundation

extension MacMetadataAdapter {
    func reconciliationSource(atPath path: String, isVolumeRoot: Bool) -> VolumeReconciliationSource? {
        guard isVolumeRoot, let initial = Self.volumeStatistics(atPath: path) else { return nil }
        return VolumeReconciliationSource(initial: initial) {
            Self.volumeStatistics(atPath: path)
        }
    }

    static func volumeStatistics(atPath path: String) -> VolumeStatistics? {
        let keys: Set<URLResourceKey> = [
            .volumeIdentifierKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
        ]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
              let identifier = values.volumeIdentifier as? Data,
              let capacity = values.volumeTotalCapacity,
              let available = values.volumeAvailableCapacity,
              capacity >= 0,
              available >= 0,
              available <= capacity else {
            return nil
        }
        return VolumeStatistics(
            identity: Array(identifier),
            capacityBytes: UInt64(capacity),
            usedBytes: UInt64(capacity - available)
        )
    }

    /// The size-relevant change watch for a local scan root.
    func invalidationMonitor(atPath path: String, root: ResolvedMacRoot) -> FSEventsInvalidationMonitor {
        FSEventsInvalidationMonitor(root: MacChangeRoot(
            path: path,
            identity: root.directory.identity,
            cloneMappingSupported: root.metadata.cloneMappingSupported
        ))
    }

    /// Reacquires the root only for the duration of an inspection action.
    /// Retained scan results must not keep a volume or directory descriptor open.
    func inspectionResolver(atPath rootPath: String, expectedRoot: FileIdentity) -> InspectionResolver {
        return InspectionResolver { path, expected in
            try Self.validateInspectionTarget(
                rootPath: rootPath,
                expectedRoot: expectedRoot,
                path: path,
                expected: expected
            )
            return AdapterInspectionTarget {
                try Self.validateInspectionTarget(
                    rootPath: rootPath,
                    expectedRoot: expectedRoot,
                    path: path,
                    expected: expected
                )
            }
        }
    }

    /// Checks that `path` beneath the root still names the scanned object.
    /// Folders on the way are opened without following links. A link on the
    /// way is one the scan followed, since a scanned path passes through no
    /// other; the path up to it is resolved as the scan resolved it, following
    /// links but confined beneath the root. The item itself
    /// is only examined beside its parent. Opening it would need read access,
    /// so an item the user can see but not read would count as changed, and a
    /// FIFO would block until a writer appeared.
    private static func validateInspectionTarget(
        rootPath: String,
        expectedRoot: FileIdentity,
        path: [[UInt8]],
        expected: AdapterInspectionIdentity
    ) throws {
        let root = open(rootPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard root >= 0 else {
            throw MacAdapterError.io(operation: "open inspection root", code: errno)
        }
        var current = root
        defer {
            if current != root { close(current) }
            close(root)
        }
        var status = stat()
        guard fstat(root, &status) == 0 else {
            throw MacAdapterError.io(operation: "validate inspection root", code: errno)
        }
        guard unsignedDeviceID(status.st_dev) == expectedRoot.device,
              UInt64(status.st_ino) == expectedRoot.object else {
            throw MacAdapterError.rootReplaced
        }
        for (offset, component) in path.enumerated() {
            let isLast = offset == path.count - 1
            status = try withNullTerminatedBytes(component) { name in
                var entry = stat()
                guard fstatat(current, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw MacAdapterError.rootUnavailable
                }
                if isLast { return entry }
                let next: Int32
                if entry.st_mode & S_IFMT == S_IFLNK {
                    var followed = path[...offset].joined(separator: [47]).map { CChar(bitPattern: $0) }
                    followed.append(0)
                    next = openat(root, followed, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_RESOLVE_BENEATH | O_NONBLOCK)
                } else {
                    next = openat(current, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
                }
                guard next >= 0 else {
                    throw MacAdapterError.io(operation: "open inspection target", code: errno)
                }
                if current != root { close(current) }
                current = next
                return entry
            }
        }
        guard unsignedDeviceID(status.st_dev) == expected.high,
              UInt64(status.st_ino) == expected.low else {
            throw MacAdapterError.rootReplaced
        }
    }

    private static func withNullTerminatedBytes<T>(
        _ bytes: [UInt8],
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        var terminated = bytes.map { CChar(bitPattern: $0) }
        terminated.append(0)
        return try terminated.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}
