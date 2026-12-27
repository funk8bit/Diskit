import CDiskitLinux
import DiskitScanner
import Glibc

extension LinuxMetadataAdapter {
    /// `metadata` and `mountSource` are what the scan start already read from
    /// `descriptor` and `/proc/self/mountinfo`.
    func reconciliationSource(
        atPath path: String,
        descriptor: Int32,
        metadata: LinuxFileMetadata,
        mountSource: LinuxMountSource?
    ) -> VolumeReconciliationSource? {
        guard let initial = Self.volumeStatistics(
            descriptor: descriptor,
            metadata: metadata,
            mountSource: mountSource
        ) else { return nil }
        return VolumeReconciliationSource(initial: initial) {
            Self.volumeStatistics(atPath: path)
        }
    }

    static func volumeStatistics(atPath path: String) -> VolumeStatistics? {
        let descriptor = path.withCString(du_linux_open_root)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard let metadata = try? LinuxMetadataAdapter().fileMetadata(descriptor: descriptor) else {
            return nil
        }
        return volumeStatistics(
            descriptor: descriptor,
            metadata: metadata,
            mountSource: mountSource(metadata: metadata)
        )
    }

    private static func volumeStatistics(
        descriptor: Int32,
        metadata: LinuxFileMetadata,
        mountSource: LinuxMountSource?
    ) -> VolumeStatistics? {
        guard isMountRoot(
            descriptor: descriptor,
            metadata: metadata,
            mountSource: mountSource
        ) else {
            return nil
        }

        var raw = statvfs()
        guard fstatvfs(descriptor, &raw) == 0 else { return nil }
        let blockSize = UInt64(raw.f_frsize)
        let blockCount = UInt64(raw.f_blocks)
        let freeBlockCount = UInt64(raw.f_bfree)
        guard blockSize > 0,
              blockCount > 0,
              freeBlockCount <= blockCount else {
            return nil
        }
        let (capacityBytes, capacityOverflow) = blockCount.multipliedReportingOverflow(
            by: blockSize
        )
        let (usedBytes, usedOverflow) = (blockCount - freeBlockCount)
            .multipliedReportingOverflow(by: blockSize)
        guard !capacityOverflow, !usedOverflow else { return nil }

        return VolumeStatistics(
            identity: identityBytes(metadata.identity.scope),
            capacityBytes: capacityBytes,
            usedBytes: usedBytes
        )
    }

    /// `mountSource` is nil when `metadata` has no mount ID.
    private static func isMountRoot(
        descriptor: Int32,
        metadata: LinuxFileMetadata,
        mountSource: LinuxMountSource?
    ) -> Bool {
        guard mountSource?.root == "/" else { return false }
        let parentDescriptor = du_linux_open_parent_directory(descriptor)
        guard parentDescriptor >= 0 else { return false }
        defer { close(parentDescriptor) }
        guard let parent = try? LinuxMetadataAdapter().fileMetadata(
            descriptor: parentDescriptor
        ) else {
            return false
        }

        if parent.identity == metadata.identity { return true }
        return parent.mountIDAvailable
            && parent.identity.scope != metadata.identity.scope
    }

    private static func identityBytes(_ scope: VolumeScopeID) -> [UInt8] {
        [scope.high, scope.low].flatMap { value in
            (0..<8).map { shift in
                UInt8(truncatingIfNeeded: value >> UInt64(shift * 8))
            }
        }
    }
}
