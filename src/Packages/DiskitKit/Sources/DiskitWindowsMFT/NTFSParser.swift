public enum NTFSParseError: Error, Equatable, Sendable {
    case truncated
    case invalidSignature
    case invalidRecordSize
    case invalidUpdateSequence
    case invalidAttribute
    case invalidAttributeList
    case invalidFileName
    case invalidMappingPairs
    case arithmeticOverflow
}

public enum NTFSUpdateSequenceState: Equatable, Sendable {
    case protectedOnDisk
    case restoredByFilesystem
}

public struct NTFSFileReference: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public var recordNumber: UInt64 {
        rawValue & 0x0000_FFFF_FFFF_FFFF
    }

    public var sequenceNumber: UInt16 {
        UInt16(truncatingIfNeeded: rawValue >> 48)
    }
}

public struct NTFSFileRecordHeader: Equatable, Sendable {
    public static let inUseFlag: UInt16 = 0x0001
    public static let directoryFlag: UInt16 = 0x0002

    public let sequenceNumber: UInt16
    public let hardLinkCount: UInt16
    public let firstAttributeOffset: UInt16
    public let flags: UInt16
    public let usedSize: UInt32
    public let allocatedSize: UInt32
    public let baseFileRecord: NTFSFileReference
    public let recordNumber: UInt32?

    public var isInUse: Bool { flags & Self.inUseFlag != 0 }
    public var isDirectory: Bool { flags & Self.directoryFlag != 0 }
}

public struct NTFSDataRun: Equatable, Sendable {
    public let startingVCN: UInt64
    public let clusterCount: UInt64
    public let startingLCN: Int64?

    public init(startingVCN: UInt64, clusterCount: UInt64, startingLCN: Int64?) {
        self.startingVCN = startingVCN
        self.clusterCount = clusterCount
        self.startingLCN = startingLCN
    }
}

public struct NTFSNonresidentAttribute: Equatable, Sendable {
    public let lowestVCN: UInt64
    public let highestVCN: UInt64
    public let allocatedLength: UInt64
    public let fileSize: UInt64
    public let validDataLength: UInt64
    public let totalAllocated: UInt64?
    public let runs: [NTFSDataRun]
}

public enum NTFSAttributeForm: Equatable, Sendable {
    case resident(value: [UInt8])
    case nonresident(NTFSNonresidentAttribute)
}

public struct NTFSAttribute: Equatable, Sendable {
    public static let attributeListType: UInt32 = 0x20
    public static let fileNameType: UInt32 = 0x30
    public static let dataType: UInt32 = 0x80
    public static let indexAllocationType: UInt32 = 0xA0
    public static let reparsePointType: UInt32 = 0xC0

    public let typeCode: UInt32
    public let flags: UInt16
    public let instance: UInt16
    public let name: [UInt16]
    public let form: NTFSAttributeForm
}

public struct NTFSFileName: Equatable, Sendable {
    public static let ntfsNamespace: UInt8 = 0x01
    public static let dosNamespace: UInt8 = 0x02

    public let parent: NTFSFileReference
    public let namespace: UInt8
    public let name: [UInt16]
}

public struct NTFSAttributeListEntry: Equatable, Sendable {
    public let typeCode: UInt32
    public let lowestVCN: UInt64
    public let segmentReference: NTFSFileReference
    public let instance: UInt16
    public let name: [UInt16]
}

public struct NTFSFileRecord: Equatable, Sendable {
    public let header: NTFSFileRecordHeader
    public let attributes: [NTFSAttribute]
    public let fileNames: [NTFSFileName]
    public let attributeListEntries: [NTFSAttributeListEntry]
}

public enum NTFSParser {
    private static let minimumRecordHeaderSize = 42
    private static let minimumResidentHeaderSize = 24
    private static let minimumNonresidentHeaderSize = 64
    private static let extendedNonresidentHeaderSize = 72
    private static let attributeListEntryHeaderSize = 26
    private static let attributeEnd: UInt32 = 0xFFFF_FFFF
    private static let updateSequenceStride = 512

    public static func parseFileRecord(
        _ bytes: [UInt8],
        updateSequenceState: NTFSUpdateSequenceState = .protectedOnDisk
    ) throws -> NTFSFileRecord {
        guard bytes.count >= 4 else { throw NTFSParseError.truncated }
        guard bytes[0] == 0x46, bytes[1] == 0x49,
              bytes[2] == 0x4C, bytes[3] == 0x45
        else {
            throw NTFSParseError.invalidSignature
        }
        let fixed: [UInt8]
        switch updateSequenceState {
        case .protectedOnDisk:
            fixed = try applyUpdateSequenceFixups(bytes)
        case .restoredByFilesystem:
            fixed = bytes
        }
        guard fixed.count >= minimumRecordHeaderSize else { throw NTFSParseError.truncated }

        let firstAttributeOffset = try readUInt16(fixed, at: 20)
        let usedSize = try readUInt32(fixed, at: 24)
        let allocatedSize = try readUInt32(fixed, at: 28)
        guard Int(firstAttributeOffset) >= minimumRecordHeaderSize,
              Int(firstAttributeOffset) <= fixed.count,
              usedSize >= UInt32(firstAttributeOffset),
              UInt64(usedSize) <= UInt64(fixed.count),
              allocatedSize >= usedSize
        else {
            throw NTFSParseError.invalidRecordSize
        }

        let header = NTFSFileRecordHeader(
            sequenceNumber: try readUInt16(fixed, at: 16),
            hardLinkCount: try readUInt16(fixed, at: 18),
            firstAttributeOffset: firstAttributeOffset,
            flags: try readUInt16(fixed, at: 22),
            usedSize: usedSize,
            allocatedSize: allocatedSize,
            baseFileRecord: NTFSFileReference(rawValue: try readUInt64(fixed, at: 32)),
            recordNumber: try headerRecordNumber(fixed)
        )

        let attributes = try parseAttributes(
            fixed,
            from: Int(firstAttributeOffset),
            through: Int(usedSize)
        )
        var fileNames: [NTFSFileName] = []
        var attributeListEntries: [NTFSAttributeListEntry] = []
        for attribute in attributes {
            guard case let .resident(value) = attribute.form else { continue }
            if attribute.typeCode == NTFSAttribute.fileNameType {
                fileNames.append(try parseFileName(value))
            } else if attribute.typeCode == NTFSAttribute.attributeListType {
                attributeListEntries += try parseAttributeListValue(value)
            }
        }
        return NTFSFileRecord(
            header: header,
            attributes: attributes,
            fileNames: fileNames,
            attributeListEntries: attributeListEntries
        )
    }

    /// `parseFileRecord` of on-disk bytes the caller does not keep: the
    /// fixups run in place instead of on a copy, with the same checks first.
    static func parseFileRecordInPlace(
        _ bytes: inout [UInt8]
    ) throws -> NTFSFileRecord {
        guard bytes.count >= 4 else { throw NTFSParseError.truncated }
        guard bytes[0] == 0x46, bytes[1] == 0x49,
              bytes[2] == 0x4C, bytes[3] == 0x45
        else {
            throw NTFSParseError.invalidSignature
        }
        try applyUpdateSequenceFixupsInPlace(&bytes)
        return try parseFileRecord(bytes, updateSequenceState: .restoredByFilesystem)
    }

    /// The record's own number, present only in the NTFS 3.1 header layout.
    /// A 3.0-layout record (update sequence array at 0x2A, still written by
    /// some drivers on 3.1 volumes) has no such field: offset 44 lies inside
    /// its update sequence array.
    static func headerRecordNumber(_ bytes: [UInt8]) throws -> UInt32? {
        guard bytes.count >= 48, try readUInt16(bytes, at: 4) >= 48 else {
            return nil
        }
        return try readUInt32(bytes, at: 44)
    }

    public static func applyUpdateSequenceFixups(
        _ bytes: [UInt8]
    ) throws -> [UInt8] {
        var result = bytes
        try applyUpdateSequenceFixupsInPlace(&result)
        return result
    }

    static func applyUpdateSequenceFixupsInPlace(
        _ bytes: inout [UInt8]
    ) throws {
        try validateUpdateSequenceLayout(bytes)
        let arrayOffset = Int(try readUInt16(bytes, at: 4))
        let sectorCount = bytes.count / updateSequenceStride

        let sequence = try readUInt16(bytes, at: arrayOffset)
        for sector in 1...sectorCount {
            let trailer = try checkedAdd(
                try checkedMultiply(sector, updateSequenceStride),
                -2
            )
            guard try readUInt16(bytes, at: trailer) == sequence else {
                throw NTFSParseError.invalidUpdateSequence
            }
            let replacement = try readUInt16(bytes, at: arrayOffset + sector * 2)
            bytes[trailer] = UInt8(truncatingIfNeeded: replacement)
            bytes[trailer + 1] = UInt8(truncatingIfNeeded: replacement >> 8)
        }
    }

    /// An unused slot contributes nothing, and its signature and update
    /// sequence may be stale, torn or marked bad ("BAAD"). Both readers check
    /// the in-use flag (offset 22, in the first sector, which fixups never
    /// touch) first, so such a slot is skipped instead of failing the volume.
    static func slotIsInUse(_ bytes: [UInt8]) throws -> Bool {
        guard bytes.count >= 24 else { throw NTFSParseError.truncated }
        return (try readUInt16(bytes, at: 22)) & NTFSFileRecordHeader.inUseFlag != 0
    }

    static func parseCompactFileRecord(
        _ bytes: inout [UInt8],
        recordNumber: UInt64
    ) throws -> (record: CompactRecord?, requiresHydration: Bool) {
        guard try slotIsInUse(bytes) else { return (nil, false) }
        guard bytes[0] == 0x46, bytes[1] == 0x49,
              bytes[2] == 0x4C, bytes[3] == 0x45
        else {
            throw NTFSParseError.invalidSignature
        }
        try applyUpdateSequenceFixupsInPlace(&bytes)
        guard bytes.count >= minimumRecordHeaderSize else {
            throw NTFSParseError.truncated
        }

        let firstAttributeOffset = try readUInt16(bytes, at: 20)
        let flags = try readUInt16(bytes, at: 22)
        let usedSize = try readUInt32(bytes, at: 24)
        let allocatedSize = try readUInt32(bytes, at: 28)
        guard Int(firstAttributeOffset) >= minimumRecordHeaderSize,
              Int(firstAttributeOffset) <= bytes.count,
              usedSize >= UInt32(firstAttributeOffset),
              UInt64(usedSize) <= UInt64(bytes.count),
              allocatedSize >= usedSize
        else {
            throw NTFSParseError.invalidRecordSize
        }

        let isDirectory = flags & NTFSFileRecordHeader.directoryFlag != 0
        var attributes: [CompactAttribute] = []
        attributes.reserveCapacity(4)
        var fileNames: [NTFSFileName] = []
        fileNames.reserveCapacity(1)
        var attributeListEntries: [NTFSAttributeListEntry] = []
        var hasNonresidentAttributeList = false
        var requiresHydration = false
        var cursor = Int(firstAttributeOffset)
        let end = Int(usedSize)
        var foundEnd = false

        while cursor < end {
            guard end - cursor >= 4 else {
                throw NTFSParseError.invalidAttribute
            }
            let typeCode = try readUInt32(bytes, at: cursor)
            if typeCode == attributeEnd {
                foundEnd = true
                break
            }
            guard end - cursor >= 16 else {
                throw NTFSParseError.invalidAttribute
            }
            let recordLength = Int(try readUInt32(bytes, at: cursor + 4))
            guard recordLength >= minimumResidentHeaderSize,
                  recordLength.isMultiple(of: 8)
            else {
                throw NTFSParseError.invalidAttribute
            }
            let recordEnd = try checkedAdd(cursor, recordLength)
            guard recordEnd <= end else {
                throw NTFSParseError.invalidAttribute
            }

            let formCode = bytes[cursor + 8]
            let nameLength = Int(bytes[cursor + 9])
            let nameOffset = Int(try readUInt16(bytes, at: cursor + 10))
            let attributeFlags = try readUInt16(bytes, at: cursor + 12)
            let instance = try readUInt16(bytes, at: cursor + 14)
            let retained = typeCode == 0x10 ||
                typeCode == NTFSAttribute.attributeListType ||
                typeCode == NTFSAttribute.dataType ||
                (isDirectory && typeCode == NTFSAttribute.indexAllocationType) ||
                typeCode == NTFSAttribute.reparsePointType
            let compactForm: CompactAttribute.Form
            let name: [UInt16]

            switch formCode {
            case 0:
                let valueLength = Int(try readUInt32(bytes, at: cursor + 16))
                let valueOffset = Int(try readUInt16(bytes, at: cursor + 20))
                let valueStart = try checkedAdd(cursor, valueOffset)
                let valueEnd = try checkedAdd(valueStart, valueLength)
                guard valueOffset >= minimumResidentHeaderSize,
                      valueStart <= recordEnd,
                      valueEnd <= recordEnd
                else {
                    throw NTFSParseError.invalidAttribute
                }
                name = try readAttributeName(
                    bytes,
                    attributeStart: cursor,
                    offset: nameOffset,
                    count: nameLength,
                    headerSize: minimumResidentHeaderSize,
                    limit: valueOffset
                )

                if typeCode == NTFSAttribute.fileNameType {
                    if let fileName = try parseCompactFileName(
                        bytes,
                        from: valueStart,
                        through: valueEnd
                    ), fileName.namespace != NTFSFileName.dosNamespace {
                        fileNames.append(fileName)
                    }
                } else if typeCode == NTFSAttribute.attributeListType {
                    attributeListEntries += try parseCompactAttributeList(
                        bytes,
                        from: valueStart,
                        through: valueEnd
                    )
                }

                if retained {
                    let semanticValue: [UInt8]?
                    if typeCode == 0x10 {
                        semanticValue = Array(
                            bytes[valueStart..<min(valueEnd, valueStart + 36)]
                        )
                    } else if typeCode == NTFSAttribute.reparsePointType {
                        semanticValue = Array(bytes[valueStart..<valueEnd])
                    } else {
                        semanticValue = nil
                    }
                    compactForm = .resident(
                        length: UInt64(valueLength),
                        semanticValue: semanticValue
                    )
                } else {
                    compactForm = .reconciliationOnly(lowestVCN: 0)
                }

            case 1:
                guard recordLength >= minimumNonresidentHeaderSize else {
                    throw NTFSParseError.invalidAttribute
                }
                let lowestVCN = try readUInt64(bytes, at: cursor + 16)
                let highestVCN = try readUInt64(bytes, at: cursor + 24)
                let pairsOffset = Int(try readUInt16(bytes, at: cursor + 32))
                let headerSize = nonresidentHeaderSize(
                    flags: attributeFlags,
                    lowestVCN: lowestVCN,
                    recordLength: recordLength
                )
                guard pairsOffset >= headerSize,
                      pairsOffset < recordLength
                else {
                    throw NTFSParseError.invalidAttribute
                }
                name = try readAttributeName(
                    bytes,
                    attributeStart: cursor,
                    offset: nameOffset,
                    count: nameLength,
                    headerSize: headerSize,
                    limit: pairsOffset
                )
                let summary = try parseMappingPairsSummary(
                    bytes[(cursor + pairsOffset)..<recordEnd],
                    lowestVCN: lowestVCN
                )
                let allocatedLength = try readUInt64(bytes, at: cursor + 40)
                let fileSize = try readUInt64(bytes, at: cursor + 48)
                let validDataLength = try readUInt64(bytes, at: cursor + 56)
                if summary.hasRuns {
                    let (expected, overflow) = summary.nextVCN
                        .subtractingReportingOverflow(1)
                    guard !overflow, highestVCN != UInt64.max,
                          expected == highestVCN
                    else {
                        throw NTFSParseError.invalidMappingPairs
                    }
                } else {
                    guard lowestVCN == 0,
                          highestVCN == 0 || highestVCN == UInt64.max,
                          allocatedLength == 0,
                          fileSize == 0,
                          validDataLength == 0
                    else {
                        throw NTFSParseError.invalidMappingPairs
                    }
                }

                if typeCode == NTFSAttribute.attributeListType {
                    hasNonresidentAttributeList = true
                    requiresHydration = true
                } else if typeCode == NTFSAttribute.reparsePointType {
                    requiresHydration = true
                }

                if retained {
                    compactForm = .nonresident(
                        lowestVCN: lowestVCN,
                        highestVCN: highestVCN,
                        allocatedLength: allocatedLength,
                        fileSize: fileSize,
                        totalAllocated: headerSize == extendedNonresidentHeaderSize
                            ? try readUInt64(bytes, at: cursor + 64)
                            : nil,
                        hasRuns: summary.hasRuns,
                        physicalClusters: summary.physicalClusters,
                        physicalClusterOverflow: summary.physicalClusterOverflow
                    )
                } else {
                    compactForm = .reconciliationOnly(lowestVCN: lowestVCN)
                }

            default:
                throw NTFSParseError.invalidAttribute
            }

            attributes.append(CompactAttribute(
                typeCode: typeCode,
                instance: instance,
                name: name,
                form: compactForm
            ))
            cursor = recordEnd
        }
        guard foundEnd else { throw NTFSParseError.invalidAttribute }

        return (
            CompactRecord(
                recordNumber: recordNumber,
                headerRecordNumber: try headerRecordNumber(bytes),
                sequenceNumber: try readUInt16(bytes, at: 16),
                hardLinkCount: try readUInt16(bytes, at: 18),
                isInUse: true,
                isDirectory: isDirectory,
                baseFileRecord: NTFSFileReference(
                    rawValue: try readUInt64(bytes, at: 32)
                ),
                attributes: attributes,
                fileNames: fileNames,
                attributeListEntries: attributeListEntries,
                hasNonresidentAttributeList: hasNonresidentAttributeList
            ),
            requiresHydration
        )
    }

    private struct MappingPairsSummary {
        let hasRuns: Bool
        let nextVCN: UInt64
        let physicalClusters: UInt64
        let physicalClusterOverflow: Bool
    }

    private static func parseMappingPairsSummary(
        _ bytes: ArraySlice<UInt8>,
        lowestVCN: UInt64
    ) throws -> MappingPairsSummary {
        var cursor = bytes.startIndex
        var currentVCN = lowestVCN
        var currentLCN: Int64 = 0
        var hasRuns = false
        var terminated = false
        var physicalClusters: UInt64 = 0
        var physicalClusterOverflow = false

        while cursor < bytes.endIndex {
            let header = bytes[cursor]
            cursor += 1
            if header == 0 {
                terminated = true
                break
            }
            let lengthBytes = Int(header & 0x0F)
            let offsetBytes = Int(header >> 4)
            guard (1...8).contains(lengthBytes),
                  (0...8).contains(offsetBytes)
            else {
                throw NTFSParseError.invalidMappingPairs
            }
            let required = try checkedAdd(lengthBytes, offsetBytes)
            guard bytes.distance(from: cursor, to: bytes.endIndex) >= required
            else {
                throw NTFSParseError.invalidMappingPairs
            }
            let clusterCount = decodeUnsigned(
                bytes[cursor..<(cursor + lengthBytes)]
            )
            guard clusterCount > 0 else {
                throw NTFSParseError.invalidMappingPairs
            }
            cursor += lengthBytes

            if offsetBytes > 0 {
                let delta = decodeSigned(bytes[cursor..<(cursor + offsetBytes)])
                let (nextLCN, overflow) = currentLCN.addingReportingOverflow(delta)
                guard !overflow, nextLCN >= 0 else {
                    throw NTFSParseError.arithmeticOverflow
                }
                currentLCN = nextLCN
                cursor += offsetBytes
                if !physicalClusterOverflow {
                    let (next, clusterOverflow) =
                        physicalClusters.addingReportingOverflow(clusterCount)
                    physicalClusters = next
                    physicalClusterOverflow = clusterOverflow
                }
            }
            let (nextVCN, overflow) =
                currentVCN.addingReportingOverflow(clusterCount)
            guard !overflow else { throw NTFSParseError.arithmeticOverflow }
            currentVCN = nextVCN
            hasRuns = true
        }
        guard terminated else { throw NTFSParseError.invalidMappingPairs }
        return MappingPairsSummary(
            hasRuns: hasRuns,
            nextVCN: currentVCN,
            physicalClusters: physicalClusters,
            physicalClusterOverflow: physicalClusterOverflow
        )
    }

    private static func parseCompactFileName(
        _ bytes: [UInt8],
        from start: Int,
        through end: Int
    ) throws -> NTFSFileName? {
        guard end - start >= 66 else {
            throw NTFSParseError.invalidFileName
        }
        let count = Int(bytes[start + 64])
        let namespace = bytes[start + 65]
        guard namespace & ~UInt8(0x03) == 0 else {
            throw NTFSParseError.invalidFileName
        }
        let byteCount = try checkedMultiply(count, 2)
        guard try checkedAdd(start + 66, byteCount) <= end else {
            throw NTFSParseError.invalidFileName
        }
        return NTFSFileName(
            parent: NTFSFileReference(rawValue: try readUInt64(bytes, at: start)),
            namespace: namespace,
            name: try readUTF16(
                bytes,
                recordStart: start,
                recordEnd: end,
                offset: 66,
                count: count,
                allowAbsent: false
            )
        )
    }

    private static func parseCompactAttributeList(
        _ bytes: [UInt8],
        from start: Int,
        through end: Int
    ) throws -> [NTFSAttributeListEntry] {
        var cursor = start
        var result: [NTFSAttributeListEntry] = []
        while cursor < end {
            guard end - cursor >= 26 else {
                throw NTFSParseError.invalidAttributeList
            }
            let recordLength = Int(try readUInt16(bytes, at: cursor + 4))
            let nameLength = Int(bytes[cursor + 6])
            let nameOffset = Int(bytes[cursor + 7])
            guard recordLength >= 26, recordLength.isMultiple(of: 8) else {
                throw NTFSParseError.invalidAttributeList
            }
            let recordEnd = try checkedAdd(cursor, recordLength)
            guard recordEnd <= end else {
                throw NTFSParseError.invalidAttributeList
            }
            result.append(NTFSAttributeListEntry(
                typeCode: try readUInt32(bytes, at: cursor),
                lowestVCN: try readUInt64(bytes, at: cursor + 8),
                segmentReference: NTFSFileReference(
                    rawValue: try readUInt64(bytes, at: cursor + 16)
                ),
                instance: try readUInt16(bytes, at: cursor + 24),
                name: try readListEntryName(
                    bytes,
                    entryStart: cursor,
                    entryEnd: recordEnd,
                    offset: nameOffset,
                    count: nameLength
                )
            ))
            cursor = recordEnd
        }
        return result
    }

    private static func validateUpdateSequenceLayout(
        _ bytes: [UInt8]
    ) throws {
        guard bytes.count >= 8,
              bytes.count.isMultiple(of: updateSequenceStride)
        else {
            throw NTFSParseError.invalidRecordSize
        }
        let arrayOffset = Int(try readUInt16(bytes, at: 4))
        let arrayCount = Int(try readUInt16(bytes, at: 6))
        let sectorCount = bytes.count / updateSequenceStride
        guard arrayCount == sectorCount + 1,
              arrayOffset >= 8,
              arrayCount > 1
        else {
            throw NTFSParseError.invalidUpdateSequence
        }
        let arrayBytes = try checkedMultiply(arrayCount, 2)
        let arrayEnd = try checkedAdd(arrayOffset, arrayBytes)
        guard arrayEnd <= updateSequenceStride - 2,
              arrayEnd <= bytes.count
        else {
            throw NTFSParseError.invalidUpdateSequence
        }
    }

    public static func parseMappingPairs(
        _ bytes: ArraySlice<UInt8>,
        lowestVCN: UInt64
    ) throws -> [NTFSDataRun] {
        var cursor = bytes.startIndex
        var currentVCN = lowestVCN
        var currentLCN: Int64 = 0
        var runs: [NTFSDataRun] = []
        var terminated = false

        while cursor < bytes.endIndex {
            let header = bytes[cursor]
            cursor += 1
            if header == 0 {
                terminated = true
                break
            }
            let lengthBytes = Int(header & 0x0F)
            let offsetBytes = Int(header >> 4)
            guard (1...8).contains(lengthBytes), (0...8).contains(offsetBytes) else {
                throw NTFSParseError.invalidMappingPairs
            }
            let required = try checkedAdd(lengthBytes, offsetBytes)
            guard bytes.distance(from: cursor, to: bytes.endIndex) >= required else {
                throw NTFSParseError.invalidMappingPairs
            }

            let clusterCount = decodeUnsigned(bytes[cursor..<(cursor + lengthBytes)])
            guard clusterCount > 0 else { throw NTFSParseError.invalidMappingPairs }
            cursor += lengthBytes

            let startingLCN: Int64?
            if offsetBytes == 0 {
                startingLCN = nil
            } else {
                let delta = decodeSigned(bytes[cursor..<(cursor + offsetBytes)])
                let (nextLCN, overflow) = currentLCN.addingReportingOverflow(delta)
                guard !overflow, nextLCN >= 0 else {
                    throw NTFSParseError.arithmeticOverflow
                }
                currentLCN = nextLCN
                startingLCN = currentLCN
                cursor += offsetBytes
            }

            runs.append(NTFSDataRun(
                startingVCN: currentVCN,
                clusterCount: clusterCount,
                startingLCN: startingLCN
            ))
            let (nextVCN, overflow) = currentVCN.addingReportingOverflow(clusterCount)
            guard !overflow else { throw NTFSParseError.arithmeticOverflow }
            currentVCN = nextVCN
        }
        guard terminated else { throw NTFSParseError.invalidMappingPairs }
        return runs
    }

    private static func parseAttributes(
        _ bytes: [UInt8],
        from start: Int,
        through end: Int
    ) throws -> [NTFSAttribute] {
        var cursor = start
        var attributes: [NTFSAttribute] = []
        var foundEnd = false

        while cursor < end {
            guard end - cursor >= 4 else { throw NTFSParseError.invalidAttribute }
            let typeCode = try readUInt32(bytes, at: cursor)
            if typeCode == attributeEnd {
                foundEnd = true
                break
            }
            guard end - cursor >= 16 else { throw NTFSParseError.invalidAttribute }
            let recordLength = Int(try readUInt32(bytes, at: cursor + 4))
            guard recordLength >= minimumResidentHeaderSize,
                  recordLength.isMultiple(of: 8)
            else {
                throw NTFSParseError.invalidAttribute
            }
            let recordEnd = try checkedAdd(cursor, recordLength)
            guard recordEnd <= end else { throw NTFSParseError.invalidAttribute }

            let formCode = bytes[cursor + 8]
            let nameLength = Int(bytes[cursor + 9])
            let nameOffset = Int(try readUInt16(bytes, at: cursor + 10))
            let attributeFlags = try readUInt16(bytes, at: cursor + 12)
            let form: NTFSAttributeForm
            let name: [UInt16]
            switch formCode {
            case 0:
                let valueLength = Int(try readUInt32(bytes, at: cursor + 16))
                let valueOffset = Int(try readUInt16(bytes, at: cursor + 20))
                let valueStart = try checkedAdd(cursor, valueOffset)
                let valueEnd = try checkedAdd(valueStart, valueLength)
                guard valueOffset >= minimumResidentHeaderSize,
                      valueStart <= recordEnd,
                      valueEnd <= recordEnd
                else {
                    throw NTFSParseError.invalidAttribute
                }
                name = try readAttributeName(
                    bytes,
                    attributeStart: cursor,
                    offset: nameOffset,
                    count: nameLength,
                    headerSize: minimumResidentHeaderSize,
                    limit: valueOffset
                )
                form = .resident(value: Array(bytes[valueStart..<valueEnd]))
            case 1:
                guard recordLength >= minimumNonresidentHeaderSize else {
                    throw NTFSParseError.invalidAttribute
                }
                let lowestVCN = try readUInt64(bytes, at: cursor + 16)
                let highestVCN = try readUInt64(bytes, at: cursor + 24)
                let pairsOffset = Int(try readUInt16(bytes, at: cursor + 32))
                let headerSize = nonresidentHeaderSize(
                    flags: attributeFlags,
                    lowestVCN: lowestVCN,
                    recordLength: recordLength
                )
                guard pairsOffset >= headerSize,
                      pairsOffset < recordLength
                else {
                    throw NTFSParseError.invalidAttribute
                }
                name = try readAttributeName(
                    bytes,
                    attributeStart: cursor,
                    offset: nameOffset,
                    count: nameLength,
                    headerSize: headerSize,
                    limit: pairsOffset
                )
                let runs = try parseMappingPairs(
                    bytes[(cursor + pairsOffset)..<recordEnd],
                    lowestVCN: lowestVCN
                )
                let allocatedLength = try readUInt64(bytes, at: cursor + 40)
                let fileSize = try readUInt64(bytes, at: cursor + 48)
                let validDataLength = try readUInt64(bytes, at: cursor + 56)
                if let last = runs.last {
                    let (afterLast, overflow) =
                        last.startingVCN.addingReportingOverflow(last.clusterCount)
                    guard !overflow, highestVCN != UInt64.max, afterLast == highestVCN + 1 else {
                        throw NTFSParseError.invalidMappingPairs
                    }
                } else {
                    guard lowestVCN == 0,
                          (highestVCN == 0 || highestVCN == UInt64.max),
                          allocatedLength == 0,
                          fileSize == 0,
                          validDataLength == 0
                    else {
                        throw NTFSParseError.invalidMappingPairs
                    }
                }
                form = .nonresident(NTFSNonresidentAttribute(
                    lowestVCN: lowestVCN,
                    highestVCN: highestVCN,
                    allocatedLength: allocatedLength,
                    fileSize: fileSize,
                    validDataLength: validDataLength,
                    totalAllocated: headerSize == extendedNonresidentHeaderSize
                        ? try readUInt64(bytes, at: cursor + 64)
                        : nil,
                    runs: runs
                ))
            default:
                throw NTFSParseError.invalidAttribute
            }

            attributes.append(NTFSAttribute(
                typeCode: typeCode,
                flags: attributeFlags,
                instance: try readUInt16(bytes, at: cursor + 14),
                name: name,
                form: form
            ))
            cursor = recordEnd
        }
        guard foundEnd else { throw NTFSParseError.invalidAttribute }
        return attributes
    }

    private static func parseFileName(_ value: [UInt8]) throws -> NTFSFileName {
        guard value.count >= 66 else { throw NTFSParseError.invalidFileName }
        let count = Int(value[64])
        guard value[65] & ~UInt8(0x03) == 0 else {
            throw NTFSParseError.invalidFileName
        }
        let byteCount = try checkedMultiply(count, 2)
        guard try checkedAdd(66, byteCount) <= value.count else {
            throw NTFSParseError.invalidFileName
        }
        return NTFSFileName(
            parent: NTFSFileReference(rawValue: try readUInt64(value, at: 0)),
            namespace: value[65],
            name: try readUTF16(
                value,
                recordStart: 0,
                recordEnd: value.count,
                offset: 66,
                count: count,
                allowAbsent: false
            )
        )
    }

    public static func parseAttributeListValue(
        _ value: [UInt8]
    ) throws -> [NTFSAttributeListEntry] {
        var cursor = 0
        var result: [NTFSAttributeListEntry] = []
        while cursor < value.count {
            guard value.count - cursor >= 26 else {
                throw NTFSParseError.invalidAttributeList
            }
            let recordLength = Int(try readUInt16(value, at: cursor + 4))
            let nameLength = Int(value[cursor + 6])
            let nameOffset = Int(value[cursor + 7])
            guard recordLength >= 26, recordLength.isMultiple(of: 8) else {
                throw NTFSParseError.invalidAttributeList
            }
            let recordEnd = try checkedAdd(cursor, recordLength)
            guard recordEnd <= value.count else {
                throw NTFSParseError.invalidAttributeList
            }
            result.append(NTFSAttributeListEntry(
                typeCode: try readUInt32(value, at: cursor),
                lowestVCN: try readUInt64(value, at: cursor + 8),
                segmentReference: NTFSFileReference(
                    rawValue: try readUInt64(value, at: cursor + 16)
                ),
                instance: try readUInt16(value, at: cursor + 24),
                name: try readListEntryName(
                    value,
                    entryStart: cursor,
                    entryEnd: recordEnd,
                    offset: nameOffset,
                    count: nameLength
                )
            ))
            cursor = recordEnd
        }
        return result
    }

    /// The fixed header of a nonresident attribute: 72 bytes when the
    /// compressed or sparse total-allocated field is present (the condition
    /// under which `totalAllocated` is read), else 64. NTFS writes that field
    /// only in an attribute's first extent (lowest VCN 0); a later extent of
    /// a sparse stream, such as `$UsnJrnl:$J`'s, has its name at 64.
    private static func nonresidentHeaderSize(
        flags: UInt16,
        lowestVCN: UInt64,
        recordLength: Int
    ) -> Int {
        flags & 0x80ff != 0 && lowestVCN == 0 &&
            recordLength >= extendedNonresidentHeaderSize
            ? extendedNonresidentHeaderSize
            : minimumNonresidentHeaderSize
    }

    /// A nonempty attribute name lies after the form's fixed header and ends
    /// at or before the resident value or the mapping pairs (`limit`, an
    /// offset from the attribute start, already checked to lie inside the
    /// attribute). An absent name's offset is undefined and is not checked.
    private static func readAttributeName(
        _ bytes: [UInt8],
        attributeStart: Int,
        offset: Int,
        count: Int,
        headerSize: Int,
        limit: Int
    ) throws -> [UInt16] {
        guard count == 0 ||
                (offset >= headerSize && offset + count * 2 <= limit)
        else {
            throw NTFSParseError.invalidAttribute
        }
        return try readUTF16(
            bytes,
            recordStart: attributeStart,
            recordEnd: try checkedAdd(attributeStart, limit),
            offset: offset,
            count: count,
            allowAbsent: true
        )
    }

    /// A nonempty attribute-list entry name lies after the entry's 26-byte
    /// fixed part and inside the entry.
    private static func readListEntryName(
        _ bytes: [UInt8],
        entryStart: Int,
        entryEnd: Int,
        offset: Int,
        count: Int
    ) throws -> [UInt16] {
        guard count == 0 || offset >= attributeListEntryHeaderSize else {
            throw NTFSParseError.invalidAttributeList
        }
        return try readUTF16(
            bytes,
            recordStart: entryStart,
            recordEnd: entryEnd,
            offset: offset,
            count: count,
            allowAbsent: true
        )
    }

    private static func readUTF16(
        _ bytes: [UInt8],
        recordStart: Int,
        recordEnd: Int,
        offset: Int,
        count: Int,
        allowAbsent: Bool
    ) throws -> [UInt16] {
        if count == 0 {
            guard allowAbsent || offset <= recordEnd - recordStart else {
                throw NTFSParseError.truncated
            }
            return []
        }
        let byteCount = try checkedMultiply(count, 2)
        let start = try checkedAdd(recordStart, offset)
        let end = try checkedAdd(start, byteCount)
        guard offset >= 0, start >= recordStart, end <= recordEnd else {
            throw NTFSParseError.truncated
        }
        var result: [UInt16] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            result.append(try readUInt16(bytes, at: start + index * 2))
        }
        return result
    }

    private static func readUInt16(_ bytes: [UInt8], at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset <= bytes.count - 2 else { throw NTFSParseError.truncated }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func readUInt32(_ bytes: [UInt8], at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= bytes.count - 4 else { throw NTFSParseError.truncated }
        var result: UInt32 = 0
        for index in 0..<4 {
            result |= UInt32(bytes[offset + index]) << UInt32(index * 8)
        }
        return result
    }

    private static func readUInt64(_ bytes: [UInt8], at offset: Int) throws -> UInt64 {
        guard offset >= 0, offset <= bytes.count - 8 else { throw NTFSParseError.truncated }
        var result: UInt64 = 0
        for index in 0..<8 {
            result |= UInt64(bytes[offset + index]) << UInt64(index * 8)
        }
        return result
    }

    private static func decodeUnsigned(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        var result: UInt64 = 0
        for (index, byte) in bytes.enumerated() {
            result |= UInt64(byte) << UInt64(index * 8)
        }
        return result
    }

    private static func decodeSigned(_ bytes: ArraySlice<UInt8>) -> Int64 {
        let unsigned = decodeUnsigned(bytes)
        let bitCount = bytes.count * 8
        if bitCount == 64 {
            return Int64(bitPattern: unsigned)
        }
        let signBit = UInt64(1) << UInt64(bitCount - 1)
        if unsigned & signBit == 0 {
            return Int64(unsigned)
        }
        let mask = UInt64.max << UInt64(bitCount)
        return Int64(bitPattern: unsigned | mask)
    }

    private static func checkedAdd(_ lhs: Int, _ rhs: Int) throws -> Int {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw NTFSParseError.arithmeticOverflow }
        return value
    }

    private static func checkedMultiply(_ lhs: Int, _ rhs: Int) throws -> Int {
        let (value, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        guard !overflow else { throw NTFSParseError.arithmeticOverflow }
        return value
    }
}
