public enum NTFSNonresidentAttributeValueError: Error, Equatable, Sendable {
    case wrongAttributeForm
    case unsupportedFlags(UInt16)
    case unsupportedContinuation(UInt64)
    case invalidLength
    case valueTooLarge(UInt64)
}

public enum NTFSNonresidentAttributeValueReader {
    /// The largest nonresident value the MFT reader hydrates for an attribute
    /// type: NTFS's own maxima for reparse data (16 KB) and attribute lists
    /// (256 KB). Every hydrated value is kept with its record until the index
    /// consumes it, so a crafted volume must not choose the size.
    public static func maximumHydratedValueSize(typeCode: UInt32) -> UInt64 {
        switch typeCode {
        case NTFSAttribute.reparsePointType: 16 * 1_024
        case NTFSAttribute.attributeListType: 256 * 1_024
        default: 16 * 1_024 * 1_024
        }
    }

    /// Reads a reparse-point or attribute-list value within its type's limit.
    public static func readHydratedValue(
        attribute: NTFSAttribute,
        bytesPerCluster: UInt32,
        maximumReadSize: Int,
        readPhysical: (NTFSMFTReadRequest) throws -> [UInt8]
    ) throws -> [UInt8] {
        try read(
            attribute: attribute,
            bytesPerCluster: bytesPerCluster,
            maximumValueSize: maximumHydratedValueSize(typeCode: attribute.typeCode),
            maximumReadSize: maximumReadSize,
            readPhysical: readPhysical
        )
    }

    public static func read(
        attribute: NTFSAttribute,
        bytesPerCluster: UInt32,
        maximumValueSize: UInt64 = 16 * 1_024 * 1_024,
        maximumReadSize: Int = 1_048_576,
        readPhysical: (NTFSMFTReadRequest) throws -> [UInt8]
    ) throws -> [UInt8] {
        guard case let .nonresident(value) = attribute.form
        else {
            throw NTFSNonresidentAttributeValueError.wrongAttributeForm
        }
        guard attribute.flags == 0 else {
            throw NTFSNonresidentAttributeValueError.unsupportedFlags(attribute.flags)
        }
        guard value.lowestVCN == 0 else {
            throw NTFSNonresidentAttributeValueError.unsupportedContinuation(
                value.lowestVCN
            )
        }
        guard value.validDataLength == value.fileSize,
              value.fileSize <= value.allocatedLength
        else {
            throw NTFSNonresidentAttributeValueError.invalidLength
        }
        // The value must fit an array whatever the caller's limit.
        guard value.fileSize <= maximumValueSize,
              value.fileSize <= UInt64(Int.max)
        else {
            throw NTFSNonresidentAttributeValueError.valueTooLarge(value.fileSize)
        }
        // The runs must hold the claimed size before anything is reserved or read.
        var coveredClusters: UInt64 = 0
        for run in value.runs {
            let (sum, overflow) = coveredClusters.addingReportingOverflow(run.clusterCount)
            guard !overflow else { throw NTFSNonresidentAttributeValueError.invalidLength }
            coveredClusters = sum
        }
        let (coveredBytes, overflow) =
            coveredClusters.multipliedReportingOverflow(by: UInt64(bytesPerCluster))
        guard !overflow, coveredBytes >= value.fileSize else {
            throw NTFSNonresidentAttributeValueError.invalidLength
        }
        if value.fileSize == 0 { return [] }

        let plan = NTFSMFTExtentPlan(
            runs: value.runs,
            fileSize: value.fileSize,
            validDataLength: value.validDataLength,
            allocatedLength: value.allocatedLength
        )
        var result: [UInt8] = []
        result.reserveCapacity(Int(value.fileSize))
        _ = try NTFSMFTStreamReader.read(
            plan: plan,
            bytesPerCluster: bytesPerCluster,
            maximumReadSize: maximumReadSize,
            readPhysical: readPhysical,
            consume: { logicalOffset, bytes in
                guard logicalOffset == UInt64(result.count) else {
                    throw NTFSMFTStreamError.invalidPlan
                }
                result.append(contentsOf: bytes)
            }
        )
        guard UInt64(result.count) == value.fileSize else {
            throw NTFSNonresidentAttributeValueError.invalidLength
        }
        return result
    }
}
