import DiskitScanner
import WinSDK

/// Volume totals for reconciling a scan rooted at a whole volume. A folder's
/// total is never reconciled against its containing disk, so only volume roots
/// get a source. Totals are volume-wide (`GetDiskSpaceInformationW` actual
/// units). A volume whose caller-visible totals differ (a per-user quota) or
/// whose filesystem shares blocks between files gets no source, because its
/// used space cannot be compared with summed allocation.
public enum WindowsVolumeStatistics {
    /// A source for a scan whose canonical root is `root`, or nil below a
    /// volume root.
    public static func reconciliationSource(
        root: WindowsCanonicalPath
    ) -> VolumeReconciliationSource? {
        guard root.isVolumeRoot else { return nil }
        let prefix: [UInt16] = [0x005c, 0x005c, 0x003f, 0x005c]
        return reconciliationSource(
            volumePath: String(decoding: prefix + root.volume + [0x005c], as: UTF16.self)
        )
    }

    /// A source for a volume root path such as `C:\` or `\\?\Volume{…}\`.
    public static func reconciliationSource(
        volumePath: String
    ) -> VolumeReconciliationSource? {
        guard let initial = sample(volumePath: volumePath) else { return nil }
        return VolumeReconciliationSource(initial: initial) {
            sample(volumePath: volumePath)
        }
    }

    static func sample(volumePath: String) -> VolumeStatistics? {
        volumePath.withWindowsWideString { path in
            var serial: DWORD = 0
            var flags: DWORD = 0
            guard GetVolumeInformationW(path, nil, 0, &serial, nil, &flags, nil, 0) else {
                return nil
            }
            var space = DISK_SPACE_INFORMATION()
            guard GetDiskSpaceInformationW(path, &space) >= 0 else { return nil }
            return statistics(serial: serial, flags: flags, space: space)
        }
    }

    /// The statistics for queried volume values, or nil when the volume shares
    /// blocks between files, has a caller-visible quota, or reports totals
    /// that cannot be reconciled. Separate from the queries so tests can
    /// supply values no host volume needs to have.
    static func statistics(
        serial: DWORD,
        flags: DWORD,
        space: DISK_SPACE_INFORMATION
    ) -> VolumeStatistics? {
        guard flags & DWORD(FILE_SUPPORTS_BLOCK_REFCOUNTING) == 0 else { return nil }
        guard space.CallerTotalAllocationUnits == space.ActualTotalAllocationUnits,
              space.CallerAvailableAllocationUnits == space.ActualAvailableAllocationUnits,
              space.ActualAvailableAllocationUnits <= space.ActualTotalAllocationUnits else {
            return nil
        }
        let (unit, unitOverflow) = UInt64(space.SectorsPerAllocationUnit)
            .multipliedReportingOverflow(by: UInt64(space.BytesPerSector))
        let (capacity, capacityOverflow) = space.ActualTotalAllocationUnits
            .multipliedReportingOverflow(by: unit)
        let (used, usedOverflow) = (space.ActualTotalAllocationUnits - space.ActualAvailableAllocationUnits)
            .multipliedReportingOverflow(by: unit)
        guard !unitOverflow, !capacityOverflow, !usedOverflow, capacity > 0 else { return nil }
        return VolumeStatistics(
            identity: withUnsafeBytes(of: serial.littleEndian) { Array($0) },
            capacityBytes: capacity,
            usedBytes: used
        )
    }
}
