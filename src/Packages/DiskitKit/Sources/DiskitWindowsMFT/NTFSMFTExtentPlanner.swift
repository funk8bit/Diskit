public enum NTFSMFTExtentError: Error, Equatable, Sendable {
    case invalidBaseRecord
    case missingBaseData
    case residentMFTData
    case missingExtension(recordNumber: UInt64)
    case invalidExtension(recordNumber: UInt64)
    case missingListedAttribute(recordNumber: UInt64, instance: UInt16)
    case duplicateExtent(lowestVCN: UInt64)
    case discontinuousExtent(expectedVCN: UInt64, actualVCN: UInt64)
    case sparseMFTData(startingVCN: UInt64)
    case invalidLength
    case arithmeticOverflow
}

public struct NTFSMFTExtentPlan: Equatable, Sendable {
    public let runs: [NTFSDataRun]
    public let fileSize: UInt64
    public let validDataLength: UInt64
    public let allocatedLength: UInt64
}

public enum NTFSMFTExtentPlanner {
    public static func makePlan(
        baseRecord: NTFSFileRecord,
        extensionRecords: [UInt64: NTFSFileRecord]
    ) throws -> NTFSMFTExtentPlan {
        guard (baseRecord.header.recordNumber ?? 0) == 0,
              baseRecord.header.isInUse,
              baseRecord.header.baseFileRecord.rawValue == 0
        else {
            throw NTFSMFTExtentError.invalidBaseRecord
        }

        var extents: [UInt64: NTFSNonresidentAttribute] = [:]
        for attribute in baseRecord.attributes
        where attribute.typeCode == NTFSAttribute.dataType && attribute.name.isEmpty {
            try insert(attribute: attribute, into: &extents)
        }

        let listedData = baseRecord.attributeListEntries.filter {
            $0.typeCode == NTFSAttribute.dataType && $0.name.isEmpty
        }
        for entry in listedData {
            let recordNumber = entry.segmentReference.recordNumber
            // Identity matching as NTFSSemanticIndexer's: a listed record and
            // an extension's base reference carry their full reference.
            let record: NTFSFileRecord
            if recordNumber == 0 {
                guard entry.segmentReference.sequenceNumber == baseRecord.header.sequenceNumber else {
                    throw NTFSMFTExtentError.invalidBaseRecord
                }
                record = baseRecord
            } else {
                guard let extensionRecord = extensionRecords[recordNumber] else {
                    throw NTFSMFTExtentError.missingExtension(recordNumber: recordNumber)
                }
                let baseReference = extensionRecord.header.baseFileRecord
                guard extensionRecord.header.isInUse,
                      extensionRecord.header.recordNumber.map({ UInt64($0) == recordNumber }) ?? true,
                      extensionRecord.header.sequenceNumber == entry.segmentReference.sequenceNumber,
                      baseReference.rawValue != 0,
                      baseReference.recordNumber == 0,
                      baseReference.sequenceNumber == baseRecord.header.sequenceNumber
                else {
                    throw NTFSMFTExtentError.invalidExtension(recordNumber: recordNumber)
                }
                record = extensionRecord
            }
            guard let attribute = record.attributes.first(where: { attribute in
                guard attribute.typeCode == NTFSAttribute.dataType,
                      attribute.name.isEmpty,
                      attribute.instance == entry.instance,
                      case let .nonresident(value) = attribute.form
                else {
                    return false
                }
                return value.lowestVCN == entry.lowestVCN
            }) else {
                throw NTFSMFTExtentError.missingListedAttribute(
                    recordNumber: recordNumber,
                    instance: entry.instance
                )
            }
            // Record zero's own extents are already planned.
            if recordNumber != 0 {
                try insert(attribute: attribute, into: &extents)
            }
        }

        guard let base = extents[0] else {
            throw NTFSMFTExtentError.missingBaseData
        }
        guard base.validDataLength <= base.fileSize,
              base.fileSize <= base.allocatedLength
        else {
            throw NTFSMFTExtentError.invalidLength
        }

        var orderedRuns: [NTFSDataRun] = []
        var expectedVCN: UInt64 = 0
        for extent in extents.values.sorted(by: { $0.lowestVCN < $1.lowestVCN }) {
            guard extent.lowestVCN == expectedVCN else {
                throw NTFSMFTExtentError.discontinuousExtent(
                    expectedVCN: expectedVCN,
                    actualVCN: extent.lowestVCN
                )
            }
            for run in extent.runs {
                guard run.startingVCN == expectedVCN else {
                    throw NTFSMFTExtentError.discontinuousExtent(
                        expectedVCN: expectedVCN,
                        actualVCN: run.startingVCN
                    )
                }
                guard run.startingLCN != nil else {
                    throw NTFSMFTExtentError.sparseMFTData(
                        startingVCN: run.startingVCN
                    )
                }
                orderedRuns.append(run)
                let (next, overflow) =
                    expectedVCN.addingReportingOverflow(run.clusterCount)
                guard !overflow else {
                    throw NTFSMFTExtentError.arithmeticOverflow
                }
                expectedVCN = next
            }
        }
        guard !orderedRuns.isEmpty else {
            throw NTFSMFTExtentError.missingBaseData
        }
        return NTFSMFTExtentPlan(
            runs: orderedRuns,
            fileSize: base.fileSize,
            validDataLength: base.validDataLength,
            allocatedLength: base.allocatedLength
        )
    }

    private static func insert(
        attribute: NTFSAttribute,
        into extents: inout [UInt64: NTFSNonresidentAttribute]
    ) throws {
        guard case let .nonresident(value) = attribute.form else {
            throw NTFSMFTExtentError.residentMFTData
        }
        guard extents[value.lowestVCN] == nil else {
            throw NTFSMFTExtentError.duplicateExtent(
                lowestVCN: value.lowestVCN
            )
        }
        extents[value.lowestVCN] = value
    }
}
