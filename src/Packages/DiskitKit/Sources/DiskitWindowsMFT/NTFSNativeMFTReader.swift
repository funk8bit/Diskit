import Dispatch
import WinSDK

public enum NTFSNativeMFTReadError: Error, Equatable, Sendable {
    case unsupportedNTFSVersion(major: UInt16, minor: UInt16)
    case invalidPhysicalOffset
    case recordNumberOverflow
    case recordNumberMismatch(expected: UInt64, actual: UInt32?)
    case recordParse(recordNumber: UInt64, error: NTFSParseError)
    case trailingRecordBytes(Int)
    case io(operation: String, code: UInt32)
}

public struct NTFSNativeMFTReadSummary: Equatable, Sendable {
    public let location: NTFSVolumeLocation
    public let geometry: NTFSVolumeGeometry
    public let extentPlan: NTFSMFTExtentPlan
    public let stream: NTFSMFTStreamSummary
    public let recordSlotsRead: UInt64
    public let parsedRecordCount: UInt64
    public let zeroRecordCount: UInt64
    public let mutationBoundary: NTFSMutationBoundary
    public let timings: NTFSNativeMFTSubstageTimings
}

public struct NTFSNativeMFTSubstageTimings: Equatable, Sendable {
    public let maximumReadSizeBytes: UInt64
    public let reusesReadBuffer: Bool
    public let rawReadMilliseconds: UInt64
    public let rawReadCount: UInt64
    public let rawReadBytes: UInt64
    public let rawReadBufferAllocationCount: UInt64
    public let recordFramingMilliseconds: UInt64
    public let recordParseMilliseconds: UInt64
    public let semanticConsumeMilliseconds: UInt64
    public let hydratedRecordMilliseconds: UInt64
    public let hydratedRecordCount: UInt64
}

public struct NTFSNativeMFTReadProgress: Equatable, Sendable {
    public let recordSlotsRead: UInt64
    public let parsedRecordCount: UInt64
    public let totalRecordSlots: UInt64
    public let logicalBytesRead: UInt64
    public let totalLogicalBytes: UInt64
}

public enum NTFSNativeMFTReader {
    final class TimingAccumulator {
        let maximumReadSizeBytes: UInt64
        let reusesReadBuffer: Bool
        var rawReadNanoseconds: UInt64 = 0
        var rawReadCount: UInt64 = 0
        var rawReadBytes: UInt64 = 0
        var rawReadBufferAllocationCount: UInt64 = 0
        var recordFramingNanoseconds: UInt64 = 0
        var recordParseNanoseconds: UInt64 = 0
        var semanticConsumeNanoseconds: UInt64 = 0
        var hydratedRecordNanoseconds: UInt64 = 0
        var hydratedRecordCount: UInt64 = 0

        init(maximumReadSize: Int, reusesReadBuffer: Bool) {
            maximumReadSizeBytes = UInt64(max(0, maximumReadSize))
            self.reusesReadBuffer = reusesReadBuffer
        }

        var result: NTFSNativeMFTSubstageTimings {
            NTFSNativeMFTSubstageTimings(
                maximumReadSizeBytes: maximumReadSizeBytes,
                reusesReadBuffer: reusesReadBuffer,
                rawReadMilliseconds: rawReadNanoseconds / 1_000_000,
                rawReadCount: rawReadCount,
                rawReadBytes: rawReadBytes,
                rawReadBufferAllocationCount: rawReadBufferAllocationCount,
                recordFramingMilliseconds:
                    recordFramingNanoseconds / 1_000_000,
                recordParseMilliseconds: recordParseNanoseconds / 1_000_000,
                semanticConsumeMilliseconds:
                    semanticConsumeNanoseconds / 1_000_000,
                hydratedRecordMilliseconds:
                    hydratedRecordNanoseconds / 1_000_000,
                hydratedRecordCount: hydratedRecordCount
            )
        }
    }

    public static func read(
        driveRoot: String,
        maximumReadSize: Int = 4_194_304,
        reusesReadBuffer: Bool = true,
        isCancelled: () -> Bool = { false },
        progress: (NTFSNativeMFTReadProgress) -> Void = { _ in },
        consume: (_ recordNumber: UInt64, _ record: NTFSFileRecord) throws -> Void
    ) throws -> NTFSNativeMFTReadSummary {
        let timings = TimingAccumulator(
            maximumReadSize: maximumReadSize,
            reusesReadBuffer: reusesReadBuffer
        )
        return try readRecords(
            driveRoot: driveRoot,
            maximumReadSize: maximumReadSize,
            reusesReadBuffer: reusesReadBuffer,
            isCancelled: isCancelled,
            progress: progress,
            parse: { number, recordBytes in
                try parseFullSlot(number, &recordBytes)
            },
            complete: { number, record, _, handle, geometry in
                try completeFullRecord(
                    number,
                    record,
                    bytesPerCluster: geometry.bytesPerCluster,
                    maximumReadSize: maximumReadSize,
                    readPhysical: { try readPhysical(handle: handle, request: $0) }
                )
            },
            consume: consume,
            timings: timings
        )
    }

    /// The full reader's slot parse. An unused slot is skipped (nil) before
    /// its signature, fixups or attributes are checked, as in the compact
    /// path; a slot in use is parsed strictly.
    static func parseFullSlot(
        _ recordNumber: UInt64,
        _ recordBytes: inout [UInt8]
    ) throws -> (NTFSFileRecord, retainsBytes: Bool)? {
        guard try NTFSParser.slotIsInUse(recordBytes) else { return nil }
        return (try NTFSParser.parseFileRecordInPlace(&recordBytes), false)
    }

    /// The full reader's in-order completion of a parsed slot: the header's
    /// record number must match the slot, then nonresident semantic values
    /// are hydrated.
    static func completeFullRecord(
        _ recordNumber: UInt64,
        _ record: NTFSFileRecord,
        bytesPerCluster: UInt32,
        maximumReadSize: Int,
        readPhysical: (NTFSMFTReadRequest) throws -> [UInt8]
    ) throws -> NTFSFileRecord {
        if let header = record.header.recordNumber,
           header != UInt32(recordNumber) {
            throw NTFSNativeMFTReadError.recordNumberMismatch(
                expected: recordNumber,
                actual: header
            )
        }
        return try hydrateNonresidentSemanticValues(
            record,
            bytesPerCluster: bytesPerCluster,
            maximumReadSize: maximumReadSize,
            readPhysical: readPhysical
        )
    }

    static func readCompact(
        driveRoot: String,
        maximumReadSize: Int = 4_194_304,
        reusesReadBuffer: Bool = true,
        isCancelled: () -> Bool = { false },
        progress: (NTFSNativeMFTReadProgress) -> Void = { _ in },
        consume: (_ record: CompactRecord) throws -> Void
    ) throws -> NTFSNativeMFTReadSummary {
        let timings = TimingAccumulator(
            maximumReadSize: maximumReadSize,
            reusesReadBuffer: reusesReadBuffer
        )
        return try readRecords(
            driveRoot: driveRoot,
            maximumReadSize: maximumReadSize,
            reusesReadBuffer: reusesReadBuffer,
            isCancelled: isCancelled,
            progress: progress,
            parse: { number, recordBytes in
                let parsed = try NTFSParser.parseCompactFileRecord(
                    &recordBytes,
                    recordNumber: number
                )
                return (parsed, parsed.requiresHydration)
            },
            complete: { number, parsed, fixedBytes, handle, geometry in
                if let header = parsed.record?.headerRecordNumber,
                   header != UInt32(number) {
                    throw NTFSNativeMFTReadError.recordNumberMismatch(
                        expected: number,
                        actual: header
                    )
                }
                guard parsed.requiresHydration, let fixedBytes else {
                    return parsed.record
                }
                let hydrationStartedAt = DispatchTime.now().uptimeNanoseconds
                timings.hydratedRecordCount += 1
                defer {
                    timings.hydratedRecordNanoseconds +=
                        DispatchTime.now().uptimeNanoseconds -
                        hydrationStartedAt
                }
                let fullRecord = try NTFSParser.parseFileRecord(
                    fixedBytes,
                    updateSequenceState: .restoredByFilesystem
                )
                let hydrated = try hydrateNonresidentSemanticValues(
                    fullRecord,
                    bytesPerCluster: geometry.bytesPerCluster,
                    maximumReadSize: maximumReadSize,
                    readPhysical: { try readPhysical(handle: handle, request: $0) }
                )
                return CompactRecord(recordNumber: number, record: hydrated)
            },
            consume: { _, record in
                try consume(record)
            },
            timings: timings
        )
    }

    struct Bootstrap {
        let base: NTFSFileRecord
        let extensions: [UInt64: NTFSFileRecord]
        let plan: NTFSMFTExtentPlan
    }

    /// Plans the `$MFT` stream from record 0 and the extension records its
    /// `$ATTRIBUTE_LIST` names. Each queried record is hydrated first, so a
    /// nonresident list still names its `$DATA` continuations. The reader
    /// and `NTFSRecordDiagnostics` share this bootstrap.
    static func bootstrap(
        bytesPerCluster: UInt32,
        maximumReadSize: Int,
        queryRecord: (UInt64) throws -> NTFSFileRecordSample,
        readPhysical: (NTFSMFTReadRequest) throws -> [UInt8]
    ) throws -> Bootstrap {
        func query(_ number: UInt64) throws -> NTFSFileRecord {
            try NTFSNativeInventory.queryHydratedFileRecord(
                recordNumber: number,
                bytesPerCluster: bytesPerCluster,
                maximumReadSize: maximumReadSize,
                queryRecord: queryRecord,
                readPhysical: readPhysical
            ).record
        }
        let base = try query(0)
        var extensions: [UInt64: NTFSFileRecord] = [:]
        for entry in base.attributeListEntries
        where entry.typeCode == NTFSAttribute.dataType &&
            entry.name.isEmpty &&
            entry.segmentReference.recordNumber != 0 {
            let number = entry.segmentReference.recordNumber
            if extensions[number] == nil {
                extensions[number] = try query(number)
            }
        }
        return Bootstrap(
            base: base,
            extensions: extensions,
            plan: try NTFSMFTExtentPlanner.makePlan(
                baseRecord: base,
                extensionRecords: extensions
            )
        )
    }

    /// One record slot of a chunk. Parsing runs concurrently; completion,
    /// hydration and consumption then run in record order, so the first
    /// failing record and every side effect keep the sequential order.
    enum ParsedSlot<Parsed> {
        case zero
        case unused
        case parsed(Parsed, fixedBytes: [UInt8]?)
        case failed(any Error)
    }

    /// The slot counts of a read. A slot `parse` skips as unused is read but
    /// neither parsed nor zero.
    struct SlotCounts: Equatable {
        var read: UInt64 = 0
        var parsed: UInt64 = 0
        var zero: UInt64 = 0
    }

    private static func readRecords<Parsed, Record>(
        driveRoot: String,
        maximumReadSize: Int,
        reusesReadBuffer: Bool,
        isCancelled: () -> Bool,
        progress: (NTFSNativeMFTReadProgress) -> Void,
        // Pure, and called on several threads at once. `retainsBytes` keeps
        // the fixed-up record bytes for `complete`; nil skips an unused slot.
        parse: @Sendable (
            _ recordNumber: UInt64,
            _ recordBytes: inout [UInt8]
        ) throws -> (Parsed, retainsBytes: Bool)?,
        complete: (
            _ recordNumber: UInt64,
            _ parsed: Parsed,
            _ fixedBytes: [UInt8]?,
            _ handle: HANDLE,
            _ geometry: NTFSVolumeGeometry
        ) throws -> Record?,
        consume: (_ recordNumber: UInt64, _ record: Record) throws -> Void,
        timings: TimingAccumulator
    ) throws -> NTFSNativeMFTReadSummary {
        let location = try NTFSVolumeLocation(driveRoot: driveRoot)
        try NTFSNativeInventory.validateLocalNTFS(location)
        let handle = try NTFSNativeInventory.openVolume(location)
        defer { CloseHandle(handle) }
        // The main-stream reads only; hydration keeps the main handle.
        let readAhead = reusesReadBuffer
            ? ReadAhead(handle: try NTFSNativeInventory.openVolume(location))
            : nil
        defer { readAhead?.close() }

        let geometry = try NTFSNativeInventory.queryGeometry(handle)
        guard geometry.isSupportedVersion else {
            throw NTFSNativeMFTReadError.unsupportedNTFSVersion(
                major: geometry.majorVersion,
                minor: geometry.minorVersion
            )
        }
        let mutationBefore = NTFSNativeUSNBoundary.observe(handle)
        let plan = try bootstrap(
            bytesPerCluster: geometry.bytesPerCluster,
            maximumReadSize: maximumReadSize,
            queryRecord: {
                try NTFSNativeInventory.queryFileRecord(
                    handle,
                    recordNumber: $0,
                    geometry: geometry
                )
            },
            readPhysical: { try readPhysical(handle: handle, request: $0) }
        ).plan

        let recordSize = Int(geometry.bytesPerFileRecord)
        var pending: [UInt8] = []
        pending.reserveCapacity(recordSize)
        var slots: [ParsedSlot<Parsed>] = []
        var counts = SlotCounts()
        progress(NTFSNativeMFTReadProgress(
            recordSlotsRead: 0,
            parsedRecordCount: 0,
            totalRecordSlots: plan.validDataLength / UInt64(recordSize),
            logicalBytesRead: 0,
            totalLogicalBytes: plan.validDataLength
        ))
        let stream = try NTFSMFTStreamReader.read(
            plan: plan,
            bytesPerCluster: geometry.bytesPerCluster,
            maximumReadSize: maximumReadSize,
            isCancelled: isCancelled,
            readPhysical: { request in
                let startedAt = DispatchTime.now().uptimeNanoseconds
                defer {
                    timings.rawReadNanoseconds +=
                        DispatchTime.now().uptimeNanoseconds - startedAt
                }
                let bytes: [UInt8]
                if let readAhead {
                    bytes = try readAhead.read(request) { request, buffer in
                        _ = try readPhysical(
                            handle: handle,
                            request: request,
                            buffer: &buffer
                        )
                    }
                    timings.rawReadBufferAllocationCount =
                        readAhead.allocationCount
                } else {
                    bytes = try readPhysical(handle: handle, request: request)
                    timings.rawReadBufferAllocationCount += 1
                }
                timings.rawReadCount += 1
                timings.rawReadBytes += UInt64(bytes.count)
                return bytes
            },
            consume: { logicalOffset, bytes in
                guard logicalOffset ==
                        counts.read * UInt64(recordSize) + UInt64(pending.count)
                else {
                    throw NTFSMFTStreamError.invalidPlan
                }
                let framingStartedAt = DispatchTime.now().uptimeNanoseconds
                pending.append(contentsOf: bytes)
                timings.recordFramingNanoseconds +=
                    DispatchTime.now().uptimeNanoseconds - framingStartedAt
                try frameSlots(
                    &pending,
                    slots: &slots,
                    recordSize: recordSize,
                    counts: &counts,
                    timings: timings,
                    parse: parse,
                    complete: { number, parsed, fixedBytes in
                        try complete(number, parsed, fixedBytes, handle, geometry)
                    },
                    consume: consume
                )
                progress(NTFSNativeMFTReadProgress(
                    recordSlotsRead: counts.read,
                    parsedRecordCount: counts.parsed,
                    totalRecordSlots: plan.validDataLength / UInt64(recordSize),
                    logicalBytesRead: logicalOffset + UInt64(bytes.count),
                    totalLogicalBytes: plan.validDataLength
                ))
            }
        )
        if !stream.wasCancelled, !pending.isEmpty {
            throw NTFSNativeMFTReadError.trailingRecordBytes(pending.count)
        }
        let mutationAfter = NTFSNativeUSNBoundary.observe(handle)
        return NTFSNativeMFTReadSummary(
            location: location,
            geometry: geometry,
            extentPlan: plan,
            stream: stream,
            recordSlotsRead: counts.read,
            parsedRecordCount: counts.parsed,
            zeroRecordCount: counts.zero,
            mutationBoundary: NTFSMutationBoundary(
                before: mutationBefore,
                after: mutationAfter
            ),
            timings: timings.result
        )
    }

    /// Frames the whole record slots at the front of `pending`, numbered from
    /// `counts.read`, and removes them. Slots parse concurrently; completion,
    /// hydration and consumption then run in record order, so the first
    /// failing record and every side effect keep the sequential order.
    /// `slots` is the caller's scratch, held across chunks.
    static func frameSlots<Parsed, Record>(
        _ pending: inout [UInt8],
        slots: inout [ParsedSlot<Parsed>],
        recordSize: Int,
        counts: inout SlotCounts,
        timings: TimingAccumulator,
        parse: @Sendable (
            _ recordNumber: UInt64,
            _ recordBytes: inout [UInt8]
        ) throws -> (Parsed, retainsBytes: Bool)?,
        complete: (
            _ recordNumber: UInt64,
            _ parsed: Parsed,
            _ fixedBytes: [UInt8]?
        ) throws -> Record?,
        consume: (_ recordNumber: UInt64, _ record: Record) throws -> Void
    ) throws {
        let recordCount = pending.count / recordSize
        guard counts.read + UInt64(recordCount) <=
                UInt64(UInt32.max) + 1
        else {
            throw NTFSNativeMFTReadError.recordNumberOverflow
        }
        let firstSlot = counts.read
        let parseStartedAt = DispatchTime.now().uptimeNanoseconds
        // A slot the stripes skip as all-zero must read `.zero`, so every
        // slot is reset; the storage is kept from the last chunk.
        slots.removeAll(keepingCapacity: true)
        slots.append(contentsOf: repeatElement(.zero, count: recordCount))
        pending.withUnsafeBufferPointer { sourceBuffer in
            slots.withUnsafeMutableBufferPointer { outputBuffer in
                // Each stripe reads and writes only its own slots.
                nonisolated(unsafe) let source = sourceBuffer
                nonisolated(unsafe) let output = outputBuffer
                let stripes = min(recordCount, 32)
                guard stripes > 0 else { return }
                DispatchQueue.concurrentPerform(
                    iterations: stripes
                ) { stripe in
                    let lower = recordCount * stripe / stripes
                    let upper = recordCount * (stripe + 1) / stripes
                    // One record buffer per stripe, refilled for each slot
                    // (fixups run in place). A slot that keeps its bytes
                    // shares the storage, so the next refill allocates anew.
                    var recordBytes: [UInt8] = []
                    recordBytes.reserveCapacity(recordSize)
                    for index in lower..<upper {
                        let start = index * recordSize
                        let record = UnsafeBufferPointer(
                            rebasing: source[start..<(start + recordSize)]
                        )
                        if record.allSatisfy({ $0 == 0 }) {
                            continue
                        }
                        recordBytes.removeAll(keepingCapacity: true)
                        recordBytes.append(contentsOf: record)
                        do {
                            guard let result = try parse(
                                firstSlot + UInt64(index),
                                &recordBytes
                            ) else {
                                output[index] = .unused
                                continue
                            }
                            output[index] = .parsed(
                                result.0,
                                fixedBytes: result.retainsBytes
                                    ? recordBytes
                                    : nil
                            )
                        } catch {
                            output[index] = .failed(error)
                        }
                    }
                }
            }
        }
        timings.recordParseNanoseconds +=
            DispatchTime.now().uptimeNanoseconds - parseStartedAt
        for slot in slots {
            switch slot {
            case .zero:
                counts.zero += 1
                counts.read += 1
                continue
            case .unused:
                counts.read += 1
                continue
            case let .failed(error as NTFSParseError):
                throw NTFSNativeMFTReadError.recordParse(
                    recordNumber: counts.read,
                    error: error
                )
            case let .failed(error):
                throw error
            case let .parsed(parsed, fixedBytes):
                let record: Record?
                do {
                    record = try complete(
                        counts.read,
                        parsed,
                        fixedBytes
                    )
                } catch let error as NTFSParseError {
                    throw NTFSNativeMFTReadError.recordParse(
                        recordNumber: counts.read,
                        error: error
                    )
                }
                if let record {
                    let consumeStartedAt =
                        DispatchTime.now().uptimeNanoseconds
                    try consume(counts.read, record)
                    timings.semanticConsumeNanoseconds +=
                        DispatchTime.now().uptimeNanoseconds -
                        consumeStartedAt
                }
            }
            counts.read += 1
            counts.parsed += 1
        }
        let consumed = recordCount * recordSize
        if consumed > 0 {
            let framingStartedAt = DispatchTime.now().uptimeNanoseconds
            pending.removeFirst(consumed)
            timings.recordFramingNanoseconds +=
                DispatchTime.now().uptimeNanoseconds -
                framingStartedAt
        }
    }

    /// Reads the next contiguous range of the same size on its own volume
    /// handle while the caller processes the current one. A prefetched range
    /// is used only when the next request is exactly that range and the read
    /// returned all of it; any other request, or a failed prefetch, is read
    /// directly, so the bytes and errors are those of a direct read.
    private final class ReadAhead: @unchecked Sendable {
        private let handle: HANDLE
        private let queue = DispatchQueue(label: "diskit.mft.read-ahead")
        private let finished = DispatchSemaphore(value: 0)
        // `ahead` belongs to the queue from `start` until `finished` signals.
        private var current: [UInt8] = []
        private var ahead: [UInt8] = []
        private var aheadRequest: NTFSMFTReadRequest?
        private var aheadSucceeded = false
        private var aheadCapacity = 0
        private(set) var allocationCount: UInt64 = 0

        init(handle: HANDLE) {
            self.handle = handle
        }

        func read(
            _ request: NTFSMFTReadRequest,
            direct: (NTFSMFTReadRequest, inout [UInt8]) throws -> Void
        ) throws -> [UInt8] {
            if let pending = aheadRequest {
                finished.wait()
                aheadRequest = nil
                if ahead.capacity != aheadCapacity { allocationCount += 1 }
                if pending == request, aheadSucceeded {
                    swap(&current, &ahead)
                } else {
                    try readDirect(request, direct: direct)
                }
            } else {
                try readDirect(request, direct: direct)
            }
            let (next, overflow) = request.physicalOffset
                .addingReportingOverflow(UInt64(request.byteCount))
            if !overflow, next <= UInt64(Int64.max) {
                start(NTFSMFTReadRequest(
                    physicalOffset: next,
                    byteCount: request.byteCount
                ))
            }
            return current
        }

        func close() {
            if aheadRequest != nil {
                finished.wait()
                aheadRequest = nil
            }
            CloseHandle(handle)
        }

        private func readDirect(
            _ request: NTFSMFTReadRequest,
            direct: (NTFSMFTReadRequest, inout [UInt8]) throws -> Void
        ) throws {
            let capacity = current.capacity
            try direct(request, &current)
            if current.capacity != capacity { allocationCount += 1 }
        }

        private func start(_ request: NTFSMFTReadRequest) {
            aheadRequest = request
            aheadCapacity = ahead.capacity
            queue.async { [self] in
                do {
                    _ = try NTFSNativeMFTReader.readPhysical(
                        handle: handle,
                        request: request,
                        buffer: &ahead
                    )
                    aheadSucceeded = ahead.count == request.byteCount
                } catch {
                    aheadSucceeded = false
                }
                finished.signal()
            }
        }
    }

    static func readPhysical(
        handle: HANDLE,
        request: NTFSMFTReadRequest
    ) throws -> [UInt8] {
        guard request.physicalOffset <= UInt64(Int64.max),
              request.byteCount <= Int(DWORD.max)
        else {
            throw NTFSNativeMFTReadError.invalidPhysicalOffset
        }
        var distance = LARGE_INTEGER()
        distance.QuadPart = Int64(request.physicalOffset)
        guard SetFilePointerEx(handle, distance, nil, DWORD(FILE_BEGIN)) else {
            throw NTFSNativeMFTReadError.io(
                operation: "seek raw NTFS volume",
                code: UInt32(GetLastError())
            )
        }
        var output = [UInt8](repeating: 0, count: request.byteCount)
        var returned: DWORD = 0
        let ok = output.withUnsafeMutableBytes {
            ReadFile(
                handle,
                $0.baseAddress,
                DWORD($0.count),
                &returned,
                nil
            )
        }
        guard ok else {
            throw NTFSNativeMFTReadError.io(
                operation: "read raw NTFS volume",
                code: UInt32(GetLastError())
            )
        }
        output.removeLast(output.count - Int(returned))
        return output
    }

    fileprivate static func readPhysical(
        handle: HANDLE,
        request: NTFSMFTReadRequest,
        buffer: inout [UInt8]
    ) throws -> [UInt8] {
        guard request.physicalOffset <= UInt64(Int64.max),
              request.byteCount <= Int(DWORD.max)
        else {
            throw NTFSNativeMFTReadError.invalidPhysicalOffset
        }
        if buffer.count < request.byteCount {
            buffer.append(
                contentsOf: repeatElement(
                    0,
                    count: request.byteCount - buffer.count
                )
            )
        } else if buffer.count > request.byteCount {
            buffer.removeLast(buffer.count - request.byteCount)
        }
        var distance = LARGE_INTEGER()
        distance.QuadPart = Int64(request.physicalOffset)
        guard SetFilePointerEx(handle, distance, nil, DWORD(FILE_BEGIN)) else {
            throw NTFSNativeMFTReadError.io(
                operation: "seek raw NTFS volume",
                code: UInt32(GetLastError())
            )
        }
        var returned: DWORD = 0
        let ok = buffer.withUnsafeMutableBytes {
            ReadFile(
                handle,
                $0.baseAddress,
                DWORD($0.count),
                &returned,
                nil
            )
        }
        guard ok else {
            throw NTFSNativeMFTReadError.io(
                operation: "read raw NTFS volume",
                code: UInt32(GetLastError())
            )
        }
        buffer.removeLast(buffer.count - Int(returned))
        return buffer
    }

    static func hydrateNonresidentSemanticValues(
        _ record: NTFSFileRecord,
        bytesPerCluster: UInt32,
        maximumReadSize: Int,
        readPhysical: (NTFSMFTReadRequest) throws -> [UInt8]
    ) throws -> NTFSFileRecord {
        var attributes: [NTFSAttribute] = []
        attributes.reserveCapacity(record.attributes.count)
        var entries = record.attributeListEntries
        for attribute in record.attributes {
            guard (attribute.typeCode == NTFSAttribute.attributeListType ||
                    attribute.typeCode == NTFSAttribute.reparsePointType),
                  case .nonresident = attribute.form
            else {
                attributes.append(attribute)
                continue
            }
            let value = try NTFSNonresidentAttributeValueReader.readHydratedValue(
                attribute: attribute,
                bytesPerCluster: bytesPerCluster,
                maximumReadSize: maximumReadSize,
                readPhysical: readPhysical
            )
            if attribute.typeCode == NTFSAttribute.attributeListType {
                entries += try NTFSParser.parseAttributeListValue(value)
            }
            attributes.append(NTFSAttribute(
                typeCode: attribute.typeCode,
                flags: attribute.flags,
                instance: attribute.instance,
                name: attribute.name,
                form: .resident(value: value)
            ))
        }
        return NTFSFileRecord(
            header: record.header,
            attributes: attributes,
            fileNames: record.fileNames,
            attributeListEntries: entries
        )
    }
}
