public enum NTFSMFTStreamError: Error, Equatable, Sendable {
    case invalidGeometry
    case invalidPlan
    case shortRead(expected: Int, actual: Int)
    case arithmeticOverflow
}

public struct NTFSMFTReadRequest: Equatable, Sendable {
    public let physicalOffset: UInt64
    public let byteCount: Int
}

public struct NTFSMFTStreamSummary: Equatable, Sendable {
    public let logicalBytesConsumed: UInt64
    public let physicalBytesRead: UInt64
    public let readCount: UInt64
    public let wasCancelled: Bool
}

public enum NTFSMFTStreamReader {
    public static func read(
        plan: NTFSMFTExtentPlan,
        bytesPerCluster: UInt32,
        maximumReadSize: Int = 1_048_576,
        isCancelled: () -> Bool = { false },
        readPhysical: (NTFSMFTReadRequest) throws -> [UInt8],
        consume: (_ logicalOffset: UInt64, _ bytes: ArraySlice<UInt8>) throws -> Void
    ) throws -> NTFSMFTStreamSummary {
        let clusterSize = Int(bytesPerCluster)
        guard bytesPerCluster != 0,
              bytesPerCluster & (bytesPerCluster - 1) == 0,
              clusterSize >= 512,
              maximumReadSize >= clusterSize
        else {
            throw NTFSMFTStreamError.invalidGeometry
        }
        let alignedMaximum = maximumReadSize - maximumReadSize % clusterSize
        guard alignedMaximum > 0 else {
            throw NTFSMFTStreamError.invalidGeometry
        }

        var logicalConsumed: UInt64 = 0
        var physicalRead: UInt64 = 0
        var readCount: UInt64 = 0
        for run in plan.runs {
            guard run.startingVCN ==
                    logicalConsumed / UInt64(bytesPerCluster),
                  let startingLCN = run.startingLCN,
                  startingLCN >= 0
            else {
                throw NTFSMFTStreamError.invalidPlan
            }
            let runBytes = try multiply(run.clusterCount, UInt64(bytesPerCluster))
            let physicalStart = try multiply(
                UInt64(startingLCN),
                UInt64(bytesPerCluster)
            )
            let remainingValid = plan.validDataLength - logicalConsumed
            let logicalBytesInRun = min(runBytes, remainingValid)
            var offsetInRun: UInt64 = 0
            while offsetInRun < logicalBytesInRun {
                if isCancelled() {
                    return NTFSMFTStreamSummary(
                        logicalBytesConsumed: logicalConsumed + offsetInRun,
                        physicalBytesRead: physicalRead,
                        readCount: readCount,
                        wasCancelled: true
                    )
                }
                let logicalRemaining = logicalBytesInRun - offsetInRun
                let desired = min(logicalRemaining, UInt64(alignedMaximum))
                let requestBytes = try roundedUp(
                    desired,
                    multiple: UInt64(bytesPerCluster)
                )
                guard requestBytes <= UInt64(Int.max) else {
                    throw NTFSMFTStreamError.arithmeticOverflow
                }
                let request = NTFSMFTReadRequest(
                    physicalOffset: try add(physicalStart, offsetInRun),
                    byteCount: Int(requestBytes)
                )
                let bytes = try readPhysical(request)
                guard bytes.count == request.byteCount else {
                    throw NTFSMFTStreamError.shortRead(
                        expected: request.byteCount,
                        actual: bytes.count
                    )
                }
                let delivered = Int(desired)
                try consume(
                    try add(logicalConsumed, offsetInRun),
                    bytes.prefix(delivered)
                )
                offsetInRun = try add(offsetInRun, desired)
                physicalRead = try add(physicalRead, requestBytes)
                readCount = try add(readCount, 1)
            }
            logicalConsumed = try add(logicalConsumed, logicalBytesInRun)
            if logicalConsumed == plan.validDataLength {
                return NTFSMFTStreamSummary(
                    logicalBytesConsumed: logicalConsumed,
                    physicalBytesRead: physicalRead,
                    readCount: readCount,
                    wasCancelled: false
                )
            }
            guard logicalBytesInRun == runBytes else {
                throw NTFSMFTStreamError.invalidPlan
            }
        }
        guard logicalConsumed == plan.validDataLength else {
            throw NTFSMFTStreamError.invalidPlan
        }
        return NTFSMFTStreamSummary(
            logicalBytesConsumed: logicalConsumed,
            physicalBytesRead: physicalRead,
            readCount: readCount,
            wasCancelled: false
        )
    }

    private static func roundedUp(
        _ value: UInt64,
        multiple: UInt64
    ) throws -> UInt64 {
        let remainder = value % multiple
        if remainder == 0 { return value }
        return try add(value, multiple - remainder)
    }

    private static func add(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw NTFSMFTStreamError.arithmeticOverflow }
        return result
    }

    private static func multiply(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
        let (result, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        guard !overflow else { throw NTFSMFTStreamError.arithmeticOverflow }
        return result
    }
}
