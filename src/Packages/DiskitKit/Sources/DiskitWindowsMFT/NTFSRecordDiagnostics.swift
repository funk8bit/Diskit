import WinSDK

/// Read-only diagnosis of MFT slots whose header does not name the slot.
/// It compares the sequential stream (the extent plan the scanner reads)
/// with the filesystem's own FSCTL_GET_NTFS_FILE_RECORD answer.
public enum NTFSRecordDiagnostics {
    public static func describe(
        driveRoot: String,
        recordNumber focus: UInt64,
        reportLimit: Int = 24
    ) throws -> String {
        let location = try NTFSVolumeLocation(driveRoot: driveRoot)
        try NTFSNativeInventory.validateLocalNTFS(location)
        let handle = try NTFSNativeInventory.openVolume(location)
        defer { CloseHandle(handle) }
        let geometry = try NTFSNativeInventory.queryGeometry(handle)
        let bootstrap = try NTFSNativeMFTReader.bootstrap(
            bytesPerCluster: geometry.bytesPerCluster,
            maximumReadSize: 4_194_304,
            queryRecord: {
                try NTFSNativeInventory.queryFileRecord(
                    handle,
                    recordNumber: $0,
                    geometry: geometry
                )
            },
            readPhysical: { try NTFSNativeMFTReader.readPhysical(handle: handle, request: $0) }
        )
        let (base, extensions, plan) =
            (bootstrap.base, bootstrap.extensions, bootstrap.plan)
        let recordSize = Int(geometry.bytesPerFileRecord)
        var lines: [String] = [
            "volume=\(location.driveRoot)",
            "ntfsVersion=\(geometry.majorVersion).\(geometry.minorVersion)",
            "bytesPerSector=\(geometry.bytesPerSector)",
            "bytesPerCluster=\(geometry.bytesPerCluster)",
            "bytesPerFileRecord=\(recordSize)",
            "mftValidDataLength=\(plan.validDataLength)",
            "mftRecordSlots=\(plan.validDataLength / UInt64(recordSize))",
            "mftExtents=\(plan.runs.count)",
            "baseAttributeListEntries=\(base.attributeListEntries.count)",
            "extensionRecords=\(extensions.keys.sorted())",
        ]
        // The record number comes from the command line and the runs from
        // disk, so neither may trap: as the production reader, reject an
        // overflowing slot and compare runs without adding to their start.
        let (focusOffset, focusOverflow) = focus.multipliedReportingOverflow(by: UInt64(recordSize))
        guard !focusOverflow, focus < UInt64.max else {
            throw NTFSNativeMFTReadError.recordNumberOverflow
        }
        let focusVCN = focusOffset / UInt64(geometry.bytesPerCluster)
        for (index, run) in plan.runs.enumerated() {
            let contains = run.startingVCN <= focusVCN &&
                focusVCN - run.startingVCN < run.clusterCount
            lines.append(
                "run[\(index)] vcn=\(run.startingVCN) clusters=\(run.clusterCount) " +
                "lcn=\(run.startingLCN.map(String.init) ?? "sparse")" +
                (contains ? " <- slot \(focus)" : "")
            )
        }

        var streamFocus: [UInt8]?
        var pending: [UInt8] = []
        var slot: UInt64 = 0
        var inUse: UInt64 = 0
        var mismatches: UInt64 = 0
        var zeroHeaderMismatches: UInt64 = 0
        var legacyLayouts: UInt64 = 0
        var reported = 0
        var usaOffsets: [UInt16: UInt64] = [:]
        _ = try NTFSMFTStreamReader.read(
            plan: plan,
            bytesPerCluster: geometry.bytesPerCluster,
            maximumReadSize: 4_194_304,
            readPhysical: { request in
                try NTFSNativeMFTReader.readPhysical(handle: handle, request: request)
            },
            consume: { _, bytes in
                pending.append(contentsOf: bytes)
                var consumed = 0
                while pending.count - consumed >= recordSize {
                    let record = Array(pending[consumed..<(consumed + recordSize)])
                    consumed += recordSize
                    defer { slot += 1 }
                    if slot == focus { streamFocus = record }
                    let kind = classify(record, slot: slot)
                    guard kind != .unused else { continue }
                    inUse += 1
                    usaOffsets[u16(record, 4), default: 0] += 1
                    switch kind {
                    case .unused, .matching:
                        break
                    case .legacyLayout:
                        legacyLayouts += 1
                    case let .mismatch(header):
                        mismatches += 1
                        if header == 0 { zeroHeaderMismatches += 1 }
                        if reported < reportLimit {
                            reported += 1
                            lines.append(
                                "mismatch slot=\(slot) " + headerSummary(record)
                            )
                        }
                    }
                }
                pending.removeFirst(consumed)
            }
        )
        lines.append("inUseRecords=\(inUse)")
        lines.append("inUseHeaderMismatches=\(mismatches)")
        lines.append("inUseZeroHeaderMismatches=\(zeroHeaderMismatches)")
        lines.append("inUseLegacyLayoutRecords=\(legacyLayouts)")
        lines.append(
            "inUseUpdateSequenceOffsets=" +
            usaOffsets.sorted { $0.key < $1.key }
                .map { "0x\(hex($0.key)):\($0.value)" }
                .joined(separator: ",")
        )
        if let streamFocus {
            lines.append("stream slot=\(focus) " + headerSummary(streamFocus))
            lines.append("stream slot=\(focus) bytes[0..<64]=" +
                streamFocus.prefix(64).map { hex(UInt16($0), width: 2) }
                    .joined(separator: " "))
        }
        lines.append(fsctlSummary(handle, recordNumber: focus, recordSize: recordSize))
        if focus > 0 {
            lines.append(fsctlSummary(handle, recordNumber: focus - 1, recordSize: recordSize))
        }
        lines.append(fsctlSummary(handle, recordNumber: focus + 1, recordSize: recordSize))
        return lines.joined(separator: "\n") + "\n"
    }

    /// How the scan counts one stream slot.
    enum SlotHeader: Equatable {
        /// Not a FILE record, or not in use.
        case unused
        case matching
        /// NTFS 3.0 layout: no header record number to compare.
        case legacyLayout
        case mismatch(UInt32)
    }

    static func classify(_ record: [UInt8], slot: UInt64) -> SlotHeader {
        guard record.starts(with: [0x46, 0x49, 0x4C, 0x45]),
              u16(record, 22) & NTFSFileRecordHeader.inUseFlag != 0
        else {
            return .unused
        }
        // headerRecordNumber guards its reads with its 48-byte check, so it
        // never throws and `try?` hides no error.
        guard let header = try? NTFSParser.headerRecordNumber(record) else {
            return .legacyLayout
        }
        return header == UInt32(truncatingIfNeeded: slot) ? .matching : .mismatch(header)
    }

    /// The header's own record number, or `absent` for the NTFS 3.0 layout,
    /// whose offset 44 lies inside the update sequence array.
    static func headerField(_ record: [UInt8]) -> String {
        "header=" + ((try? NTFSParser.headerRecordNumber(record)).map { String($0) } ?? "absent")
    }

    static func headerSummary(_ record: [UInt8]) -> String {
        guard record.count >= 48 else { return "truncated" }
        var fixed = record
        let fixups = (try? NTFSParser.applyUpdateSequenceFixupsInPlace(&fixed)) != nil
        var summary =
            "usaOffset=0x\(hex(u16(record, 4))) usaCount=\(u16(record, 6)) " +
            "lsn=\(u64(record, 8)) seq=\(u16(record, 16)) links=\(u16(record, 18)) " +
            "firstAttr=\(u16(record, 20)) flags=0x\(hex(u16(record, 22))) " +
            "used=\(u32(record, 24)) alloc=\(u32(record, 28)) " +
            "base=\(u64(record, 32) & 0x0000_FFFF_FFFF_FFFF) " +
            "nextAttrId=\(u16(record, 40)) \(headerField(record)) " +
            "fixups=\(fixups ? "ok" : "fail")"
        if fixups,
           let parsed = try? NTFSParser.parseFileRecord(
               fixed,
               updateSequenceState: .restoredByFilesystem
           ) {
            summary += " attrs=" + parsed.attributes
                .map { "0x\(hex(UInt16(truncatingIfNeeded: $0.typeCode)))" }
                .joined(separator: ",")
            if let name = parsed.fileNames.first {
                summary += " name=\"\(String(decoding: name.name, as: UTF16.self))\"" +
                    " parent=\(name.parent.recordNumber)"
            }
        }
        return summary
    }

    private static func fsctlSummary(
        _ handle: HANDLE,
        recordNumber: UInt64,
        recordSize: Int
    ) -> String {
        var input = [UInt8](repeating: 0, count: 8)
        for index in 0..<8 {
            input[index] = UInt8(truncatingIfNeeded: recordNumber >> UInt64(index * 8))
        }
        var output = [UInt8](repeating: 0, count: recordSize + 16)
        var returned: DWORD = 0
        let ok = input.withUnsafeMutableBytes { inputBytes in
            output.withUnsafeMutableBytes { outputBytes in
                DeviceIoControl(
                    handle,
                    DWORD(0x0009_0068),
                    inputBytes.baseAddress,
                    DWORD(inputBytes.count),
                    outputBytes.baseAddress,
                    DWORD(outputBytes.count),
                    &returned,
                    nil
                )
            }
        }
        guard ok else {
            return "fsctl requested=\(recordNumber) error=\(GetLastError())"
        }
        let returnedNumber = u64(output, 0)
        // FSCTL output is already restored by the filesystem.
        let record = Array(output[12..<min(output.count, 12 + recordSize)])
        return "fsctl requested=\(recordNumber) returned=\(returnedNumber) " +
            "usaOffset=0x\(hex(u16(record, 4))) seq=\(u16(record, 16)) " +
            "flags=0x\(hex(u16(record, 22))) " +
            "base=\(u64(record, 32) & 0x0000_FFFF_FFFF_FFFF) " +
            headerField(record)
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << UInt32($1 * 8) }
    }

    private static func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 | UInt64(bytes[offset + $1]) << UInt64($1 * 8) }
    }

    private static func hex(_ value: UInt16, width: Int = 4) -> String {
        let digits = String(value, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
