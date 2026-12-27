import WinSDK

private enum NTFSControlCode {
    // Swift cannot import CTL_CODE-based winioctl.h macros. These are the
    // documented macro expansions, kept local to the native adapter.
    static let getVolumeData = DWORD(0x0009_0064)
    static let getFileRecord = DWORD(0x0009_0068)
    static let enumerateUSNData = DWORD(0x0009_00B3)
}

public enum NTFSInventoryError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidDriveRoot
    case unsupportedVolume
    case unsupportedNTFSVersion(major: UInt16, minor: UInt16)
    case unsupportedUSNVersion(major: UInt16, minor: UInt16)
    case invalidGeometry
    case invalidUSNBuffer
    case invalidFileRecordBuffer
    case recordMismatch(requested: UInt64, returned: UInt64)
    case io(operation: String, code: UInt32)

    public var description: String {
        switch self {
        case .invalidDriveRoot:
            "expected a drive root such as C:\\"
        case .unsupportedVolume:
            "MFT inventory requires a local fixed or removable NTFS volume"
        case let .unsupportedNTFSVersion(major, minor):
            "unsupported NTFS version \(major).\(minor)"
        case let .unsupportedUSNVersion(major, minor):
            "unsupported USN record version \(major).\(minor)"
        case .invalidGeometry:
            "invalid NTFS volume geometry"
        case .invalidUSNBuffer:
            "invalid FSCTL_ENUM_USN_DATA response"
        case .invalidFileRecordBuffer:
            "invalid FSCTL_GET_NTFS_FILE_RECORD response"
        case let .recordMismatch(requested, returned):
            "requested MFT record \(requested), received \(returned)"
        case let .io(operation, code):
            "\(operation) failed with Windows error \(code)"
        }
    }
}

public struct NTFSVolumeLocation: Equatable, Sendable {
    public let driveRoot: String
    public let devicePath: String

    public init(driveRoot: String) throws {
        let units = Array(driveRoot.utf16)
        guard units.count == 2 || units.count == 3,
              units[1] == 0x003a,
              (units.count == 2 || units[2] == 0x005c),
              (0x0041...0x005a).contains(units[0]) ||
                (0x0061...0x007a).contains(units[0])
        else {
            throw NTFSInventoryError.invalidDriveRoot
        }
        let letter = String(decoding: [units[0]], as: UTF16.self).uppercased()
        self.driveRoot = "\(letter):\\"
        devicePath = "\\\\.\\" + "\(letter):"
    }
}

public struct NTFSVolumeGeometry: Equatable, Sendable {
    public let volumeSerialNumber: UInt64
    public let numberOfSectors: UInt64
    public let totalClusters: UInt64
    public let freeClusters: UInt64
    public let bytesPerSector: UInt32
    public let bytesPerCluster: UInt32
    public let bytesPerFileRecord: UInt32
    public let clustersPerFileRecord: UInt32
    public let mftValidDataLength: UInt64
    public let mftStartLCN: UInt64
    public let mftMirrorStartLCN: UInt64
    public let majorVersion: UInt16
    public let minorVersion: UInt16

    public var isSupportedVersion: Bool {
        majorVersion == 3 && (minorVersion == 0 || minorVersion == 1)
    }
}

public struct NTFSUSNRecord: Equatable, Sendable {
    public let fileReference: NTFSFileReference
    public let parentReference: NTFSFileReference
    public let usn: Int64
    public let reason: UInt32
    public let fileAttributes: UInt32
    public let name: [UInt16]
}

public struct NTFSUSNEnumeration: Equatable, Sendable {
    public let nextFileReferenceNumber: UInt64
    public let records: [NTFSUSNRecord]
}

public struct NTFSFileRecordSample: Equatable, Sendable {
    public let requestedRecordNumber: UInt64
    public let returnedRecordNumber: UInt64
    public let record: NTFSFileRecord
}

public struct NTFSInventoryResult: Equatable, Sendable {
    public let location: NTFSVolumeLocation
    public let geometry: NTFSVolumeGeometry
    public let usnRecords: [NTFSUSNRecord]
    public let fileRecordSamples: [NTFSFileRecordSample]
}

public enum NTFSInventoryParser {
    private static let volumeDataSize = 96
    private static let extendedVolumeDataSize = 8
    private static let minimumUSNRecordSize = 60
    private static let fileRecordBufferOffset = 12

    public static func parseVolumeData(
        _ bytes: [UInt8],
        bytesReturned: Int
    ) throws -> NTFSVolumeGeometry {
        guard bytesReturned >= volumeDataSize + extendedVolumeDataSize,
              bytesReturned <= bytes.count
        else {
            throw NTFSInventoryError.invalidGeometry
        }
        let extensionSize = try readUInt32(bytes, at: volumeDataSize)
        let numberOfSectors = try nonnegativeInt64(bytes, at: 8)
        let totalClusters = try nonnegativeInt64(bytes, at: 16)
        let freeClusters = try nonnegativeInt64(bytes, at: 24)
        let bytesPerSector = try readUInt32(bytes, at: 40)
        let bytesPerCluster = try readUInt32(bytes, at: 44)
        let bytesPerFileRecord = try readUInt32(bytes, at: 48)
        let mftValidDataLength = try nonnegativeInt64(bytes, at: 56)
        let mftStartLCN = try nonnegativeInt64(bytes, at: 64)
        let mftMirrorStartLCN = try nonnegativeInt64(bytes, at: 72)
        guard extensionSize >= UInt32(extendedVolumeDataSize),
              Int(extensionSize) <= bytesReturned - volumeDataSize,
              isPowerOfTwo(bytesPerSector),
              bytesPerSector >= 512,
              isPowerOfTwo(bytesPerCluster),
              bytesPerCluster >= bytesPerSector,
              bytesPerCluster.isMultiple(of: bytesPerSector),
              isPowerOfTwo(bytesPerFileRecord),
              bytesPerFileRecord >= 512,
              freeClusters <= totalClusters
        else {
            throw NTFSInventoryError.invalidGeometry
        }
        return NTFSVolumeGeometry(
            volumeSerialNumber: try readUInt64(bytes, at: 0),
            numberOfSectors: numberOfSectors,
            totalClusters: totalClusters,
            freeClusters: freeClusters,
            bytesPerSector: bytesPerSector,
            bytesPerCluster: bytesPerCluster,
            bytesPerFileRecord: bytesPerFileRecord,
            clustersPerFileRecord: try readUInt32(bytes, at: 52),
            mftValidDataLength: mftValidDataLength,
            mftStartLCN: mftStartLCN,
            mftMirrorStartLCN: mftMirrorStartLCN,
            majorVersion: try readUInt16(bytes, at: volumeDataSize + 4),
            minorVersion: try readUInt16(bytes, at: volumeDataSize + 6)
        )
    }

    public static func parseUSNEnumeration(
        _ bytes: [UInt8],
        bytesReturned: Int
    ) throws -> NTFSUSNEnumeration {
        guard bytesReturned >= 8, bytesReturned <= bytes.count else {
            throw NTFSInventoryError.invalidUSNBuffer
        }
        let next = try readUInt64(bytes, at: 0)
        var cursor = 8
        var records: [NTFSUSNRecord] = []
        while cursor < bytesReturned {
            guard bytesReturned - cursor >= minimumUSNRecordSize else {
                throw NTFSInventoryError.invalidUSNBuffer
            }
            let recordLength = Int(try readUInt32(bytes, at: cursor))
            let major = try readUInt16(bytes, at: cursor + 4)
            let minor = try readUInt16(bytes, at: cursor + 6)
            guard major == 2 else {
                throw NTFSInventoryError.unsupportedUSNVersion(
                    major: major,
                    minor: minor
                )
            }
            guard recordLength >= minimumUSNRecordSize,
                  recordLength.isMultiple(of: 8)
            else {
                throw NTFSInventoryError.invalidUSNBuffer
            }
            let (recordEnd, overflow) = cursor.addingReportingOverflow(recordLength)
            guard !overflow, recordEnd <= bytesReturned else {
                throw NTFSInventoryError.invalidUSNBuffer
            }
            let nameLength = Int(try readUInt16(bytes, at: cursor + 56))
            let nameOffset = Int(try readUInt16(bytes, at: cursor + 58))
            guard nameLength.isMultiple(of: 2),
                  nameOffset >= minimumUSNRecordSize
            else {
                throw NTFSInventoryError.invalidUSNBuffer
            }
            let (nameStart, nameStartOverflow) = cursor.addingReportingOverflow(nameOffset)
            let (nameEnd, nameEndOverflow) = nameStart.addingReportingOverflow(nameLength)
            guard !nameStartOverflow, !nameEndOverflow,
                  nameEnd <= recordEnd
            else {
                throw NTFSInventoryError.invalidUSNBuffer
            }
            records.append(NTFSUSNRecord(
                fileReference: NTFSFileReference(
                    rawValue: try readUInt64(bytes, at: cursor + 8)
                ),
                parentReference: NTFSFileReference(
                    rawValue: try readUInt64(bytes, at: cursor + 16)
                ),
                usn: Int64(bitPattern: try readUInt64(bytes, at: cursor + 24)),
                reason: try readUInt32(bytes, at: cursor + 40),
                fileAttributes: try readUInt32(bytes, at: cursor + 52),
                name: try readUTF16(bytes, from: nameStart, through: nameEnd)
            ))
            cursor = recordEnd
        }
        return NTFSUSNEnumeration(nextFileReferenceNumber: next, records: records)
    }

    public static func parseFileRecordOutput(
        _ bytes: [UInt8],
        bytesReturned: Int,
        requestedRecordNumber: UInt64,
        expectedRecordSize: Int
    ) throws -> NTFSFileRecordSample {
        guard bytesReturned >= fileRecordBufferOffset,
              bytesReturned <= bytes.count
        else {
            throw NTFSInventoryError.invalidFileRecordBuffer
        }
        let returned = try readUInt64(bytes, at: 0)
        let recordLength = Int(try readUInt32(bytes, at: 8))
        let (recordEnd, overflow) =
            fileRecordBufferOffset.addingReportingOverflow(recordLength)
        guard !overflow,
              recordLength == expectedRecordSize,
              recordEnd <= bytesReturned
        else {
            throw NTFSInventoryError.invalidFileRecordBuffer
        }
        guard returned == requestedRecordNumber else {
            throw NTFSInventoryError.recordMismatch(
                requested: requestedRecordNumber,
                returned: returned
            )
        }
        let record = try NTFSParser.parseFileRecord(
            Array(bytes[fileRecordBufferOffset..<recordEnd]),
            updateSequenceState: .restoredByFilesystem
        )
        return NTFSFileRecordSample(
            requestedRecordNumber: requestedRecordNumber,
            returnedRecordNumber: returned,
            record: record
        )
    }

    private static func isPowerOfTwo(_ value: UInt32) -> Bool {
        value != 0 && value & (value - 1) == 0
    }

    private static func nonnegativeInt64(_ bytes: [UInt8], at offset: Int) throws -> UInt64 {
        let value = try readUInt64(bytes, at: offset)
        guard value <= UInt64(Int64.max) else {
            throw NTFSInventoryError.invalidGeometry
        }
        return value
    }

    private static func readUTF16(
        _ bytes: [UInt8],
        from start: Int,
        through end: Int
    ) throws -> [UInt16] {
        guard start >= 0, end >= start, end <= bytes.count,
              (end - start).isMultiple(of: 2)
        else {
            throw NTFSInventoryError.invalidUSNBuffer
        }
        var result: [UInt16] = []
        result.reserveCapacity((end - start) / 2)
        for offset in stride(from: start, to: end, by: 2) {
            result.append(try readUInt16(bytes, at: offset))
        }
        return result
    }

    private static func readUInt16(_ bytes: [UInt8], at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset <= bytes.count - 2 else {
            throw NTFSInventoryError.invalidUSNBuffer
        }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func readUInt32(_ bytes: [UInt8], at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= bytes.count - 4 else {
            throw NTFSInventoryError.invalidUSNBuffer
        }
        var result: UInt32 = 0
        for index in 0..<4 {
            result |= UInt32(bytes[offset + index]) << UInt32(index * 8)
        }
        return result
    }

    private static func readUInt64(_ bytes: [UInt8], at offset: Int) throws -> UInt64 {
        guard offset >= 0, offset <= bytes.count - 8 else {
            throw NTFSInventoryError.invalidUSNBuffer
        }
        var result: UInt64 = 0
        for index in 0..<8 {
            result |= UInt64(bytes[offset + index]) << UInt64(index * 8)
        }
        return result
    }
}

public enum NTFSNativeInventory {
    private static let volumeDataCapacity = 128
    private static let usnBufferCapacity = 256 * 1_024

    public static func inspect(
        driveRoot: String,
        maximumUSNRecords: Int = 128,
        sampleFileRecords: Int = 8
    ) throws -> NTFSInventoryResult {
        guard (1...10_000).contains(maximumUSNRecords),
              (0...maximumUSNRecords).contains(sampleFileRecords)
        else {
            throw NTFSInventoryError.invalidUSNBuffer
        }
        let location = try NTFSVolumeLocation(driveRoot: driveRoot)
        try validateLocalNTFS(location)
        let handle = try openVolume(location)
        defer { CloseHandle(handle) }

        let geometry = try queryGeometry(handle)
        guard geometry.isSupportedVersion else {
            throw NTFSInventoryError.unsupportedNTFSVersion(
                major: geometry.majorVersion,
                minor: geometry.minorVersion
            )
        }
        let records = try enumerateUSN(
            handle,
            maximumRecords: maximumUSNRecords
        )
        let samples = try querySamples(
            of: records,
            limit: sampleFileRecords,
            bytesPerCluster: geometry.bytesPerCluster,
            queryRecord: {
                try queryFileRecord(handle, recordNumber: $0, geometry: geometry)
            },
            readPhysical: {
                try NTFSNativeMFTReader.readPhysical(handle: handle, request: $0)
            }
        )
        return NTFSInventoryResult(
            location: location,
            geometry: geometry,
            usnRecords: records,
            fileRecordSamples: samples
        )
    }

    /// Queries each distinct enumerated record once, hydrated, issuing at
    /// most `limit` queries.
    static func querySamples(
        of records: [NTFSUSNRecord],
        limit: Int,
        bytesPerCluster: UInt32,
        maximumReadSize: Int = 4_194_304,
        queryRecord: (UInt64) throws -> NTFSFileRecordSample,
        readPhysical: (NTFSMFTReadRequest) throws -> [UInt8]
    ) throws -> [NTFSFileRecordSample] {
        var samples: [NTFSFileRecordSample] = []
        var seen: Set<UInt64> = []
        for record in records where samples.count < limit {
            let number = record.fileReference.recordNumber
            guard seen.insert(number).inserted else { continue }
            samples.append(try queryHydratedFileRecord(
                recordNumber: number,
                bytesPerCluster: bytesPerCluster,
                maximumReadSize: maximumReadSize,
                queryRecord: queryRecord,
                readPhysical: readPhysical
            ))
        }
        return samples
    }

    static func validateLocalNTFS(_ location: NTFSVolumeLocation) throws {
        let driveType = location.driveRoot.withWindowsWideString { GetDriveTypeW($0) }
        guard driveType == UINT(DRIVE_FIXED) || driveType == UINT(DRIVE_REMOVABLE) else {
            throw NTFSInventoryError.unsupportedVolume
        }
        var fileSystem = [WCHAR](repeating: 0, count: 32)
        let ok = location.driveRoot.withWindowsWideString { root in
            fileSystem.withUnsafeMutableBufferPointer {
                GetVolumeInformationW(
                    root,
                    nil,
                    0,
                    nil,
                    nil,
                    nil,
                    $0.baseAddress,
                    DWORD($0.count)
                )
            }
        }
        guard ok else {
            throw NTFSInventoryError.io(
                operation: "query filesystem",
                code: UInt32(GetLastError())
            )
        }
        let name = String(decoding: fileSystem.prefix { $0 != 0 }, as: UTF16.self)
        guard name.uppercased() == "NTFS" else {
            throw NTFSInventoryError.unsupportedVolume
        }
    }

    static func openVolume(_ location: NTFSVolumeLocation) throws -> HANDLE {
        let opened = location.devicePath.withWindowsWideString {
            CreateFileW(
                $0,
                DWORD(GENERIC_READ),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                nil,
                DWORD(OPEN_EXISTING),
                0,
                nil
            )
        }
        guard opened != INVALID_HANDLE_VALUE, let opened else {
            throw NTFSInventoryError.io(
                operation: "open read-only NTFS volume",
                code: UInt32(GetLastError())
            )
        }
        return opened
    }

    static func queryGeometry(_ handle: HANDLE) throws -> NTFSVolumeGeometry {
        var output = [UInt8](repeating: 0, count: volumeDataCapacity)
        var returned: DWORD = 0
        let ok = output.withUnsafeMutableBytes {
            DeviceIoControl(
                handle,
                NTFSControlCode.getVolumeData,
                nil,
                0,
                $0.baseAddress,
                DWORD($0.count),
                &returned,
                nil
            )
        }
        guard ok else {
            throw NTFSInventoryError.io(
                operation: "query NTFS volume geometry",
                code: UInt32(GetLastError())
            )
        }
        return try NTFSInventoryParser.parseVolumeData(
            output,
            bytesReturned: Int(returned)
        )
    }

    private static func enumerateUSN(
        _ handle: HANDLE,
        maximumRecords: Int
    ) throws -> [NTFSUSNRecord] {
        var start: UInt64 = 0
        var records: [NTFSUSNRecord] = []
        // Held for every page: the input is rewritten whole, and only the
        // returned bytes of the output are parsed.
        var input = [UInt8](repeating: 0, count: 24)
        var output = [UInt8](repeating: 0, count: usnBufferCapacity)
        while records.count < maximumRecords {
            writeUInt64(start, to: &input, at: 0)
            writeUInt64(0, to: &input, at: 8)
            writeUInt64(UInt64(Int64.max), to: &input, at: 16)
            var returned: DWORD = 0
            let ok = input.withUnsafeMutableBytes { inputBytes in
                output.withUnsafeMutableBytes { outputBytes in
                    DeviceIoControl(
                        handle,
                        NTFSControlCode.enumerateUSNData,
                        inputBytes.baseAddress,
                        DWORD(inputBytes.count),
                        outputBytes.baseAddress,
                        DWORD(outputBytes.count),
                        &returned,
                        nil
                    )
                }
            }
            if !ok {
                let code = GetLastError()
                if code == DWORD(ERROR_HANDLE_EOF) { break }
                throw NTFSInventoryError.io(
                    operation: "enumerate MFT USN records",
                    code: UInt32(code)
                )
            }
            let page = try NTFSInventoryParser.parseUSNEnumeration(
                output,
                bytesReturned: Int(returned)
            )
            let remaining = maximumRecords - records.count
            records.append(contentsOf: page.records.prefix(remaining))
            if page.nextFileReferenceNumber <= start || page.records.isEmpty {
                break
            }
            start = page.nextFileReferenceNumber
        }
        return records
    }

    static func queryFileRecord(
        _ handle: HANDLE,
        recordNumber: UInt64,
        geometry: NTFSVolumeGeometry
    ) throws -> NTFSFileRecordSample {
        var input = [UInt8](repeating: 0, count: 8)
        writeUInt64(recordNumber, to: &input, at: 0)
        let recordSize = Int(geometry.bytesPerFileRecord)
        var output = [UInt8](repeating: 0, count: recordSize + 16)
        var returned: DWORD = 0
        let ok = input.withUnsafeMutableBytes { inputBytes in
            output.withUnsafeMutableBytes { outputBytes in
                DeviceIoControl(
                    handle,
                    NTFSControlCode.getFileRecord,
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
            throw NTFSInventoryError.io(
                operation: "retrieve MFT file record",
                code: UInt32(GetLastError())
            )
        }
        return try NTFSInventoryParser.parseFileRecordOutput(
            output,
            bytesReturned: Int(returned),
            requestedRecordNumber: recordNumber,
            expectedRecordSize: recordSize
        )
    }

    /// A queried record with its nonresident `$ATTRIBUTE_LIST` and
    /// `$REPARSE_POINT` values hydrated, the form in which the sequential
    /// reader yields every record. The bootstrap, the inventory samples and
    /// `--verify` therefore see one representation.
    static func queryHydratedFileRecord(
        recordNumber: UInt64,
        bytesPerCluster: UInt32,
        maximumReadSize: Int,
        queryRecord: (UInt64) throws -> NTFSFileRecordSample,
        readPhysical: (NTFSMFTReadRequest) throws -> [UInt8]
    ) throws -> NTFSFileRecordSample {
        let sample = try queryRecord(recordNumber)
        return NTFSFileRecordSample(
            requestedRecordNumber: sample.requestedRecordNumber,
            returnedRecordNumber: sample.returnedRecordNumber,
            record: try NTFSNativeMFTReader.hydrateNonresidentSemanticValues(
                sample.record,
                bytesPerCluster: bytesPerCluster,
                maximumReadSize: maximumReadSize,
                readPhysical: readPhysical
            )
        )
    }

    private static func writeUInt64(_ value: UInt64, to bytes: inout [UInt8], at offset: Int) {
        for index in 0..<8 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt64(index * 8))
        }
    }
}

private extension String {
    func withWindowsWideString<Result>(
        _ body: (UnsafePointer<WCHAR>) throws -> Result
    ) rethrows -> Result {
        var units = Array(utf16)
        units.append(0)
        return try units.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}
