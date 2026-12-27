import Testing
@testable import DiskitWindowsMFT

@Suite("NTFS MFT bounded stream reader")
struct NTFSMFTStreamReaderTests {
    @Test func fragmentedRunsBecomeBoundedPhysicalReads() throws {
        let plan = NTFSMFTExtentPlan(
            runs: [
                NTFSDataRun(startingVCN: 0, clusterCount: 2, startingLCN: 10),
                NTFSDataRun(startingVCN: 2, clusterCount: 2, startingLCN: 50),
            ],
            fileSize: 16_384,
            validDataLength: 14_336,
            allocatedLength: 16_384
        )
        var requests: [NTFSMFTReadRequest] = []
        var deliveries: [(UInt64, Int)] = []

        let summary = try NTFSMFTStreamReader.read(
            plan: plan,
            bytesPerCluster: 4_096,
            maximumReadSize: 4_096,
            readPhysical: { request in
                requests.append(request)
                return [UInt8](repeating: 0xA5, count: request.byteCount)
            },
            consume: { deliveries.append(($0, $1.count)) }
        )

        #expect(requests == [
            NTFSMFTReadRequest(physicalOffset: 40_960, byteCount: 4_096),
            NTFSMFTReadRequest(physicalOffset: 45_056, byteCount: 4_096),
            NTFSMFTReadRequest(physicalOffset: 204_800, byteCount: 4_096),
            NTFSMFTReadRequest(physicalOffset: 208_896, byteCount: 4_096),
        ])
        #expect(deliveries.map(\.0) == [0, 4_096, 8_192, 12_288])
        #expect(deliveries.map(\.1) == [4_096, 4_096, 4_096, 2_048])
        #expect(summary.logicalBytesConsumed == 14_336)
        #expect(summary.physicalBytesRead == 16_384)
        #expect(summary.readCount == 4)
        #expect(!summary.wasCancelled)
    }

    @Test func cancellationStopsBetweenBoundedReads() throws {
        let plan = NTFSMFTExtentPlan(
            runs: [
                NTFSDataRun(startingVCN: 0, clusterCount: 4, startingLCN: 10),
            ],
            fileSize: 16_384,
            validDataLength: 16_384,
            allocatedLength: 16_384
        )
        var completedReads = 0

        let summary = try NTFSMFTStreamReader.read(
            plan: plan,
            bytesPerCluster: 4_096,
            maximumReadSize: 4_096,
            isCancelled: { completedReads == 2 },
            readPhysical: { request in
                completedReads += 1
                return [UInt8](repeating: 0, count: request.byteCount)
            },
            consume: { _, _ in }
        )

        #expect(summary.wasCancelled)
        #expect(summary.logicalBytesConsumed == 8_192)
        #expect(summary.physicalBytesRead == 8_192)
        #expect(summary.readCount == 2)
    }

    /// A one-cluster plan claiming two clusters of valid data.
    private static let insufficientPlan = NTFSMFTExtentPlan(
        runs: [
            NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 10),
        ],
        fileSize: 8_192,
        validDataLength: 8_192,
        allocatedLength: 8_192
    )

    @Test func shortReadsFailClosed() throws {
        #expect(throws: NTFSMFTStreamError.shortRead(expected: 4_096, actual: 1)) {
            try NTFSMFTStreamReader.read(
                plan: Self.insufficientPlan,
                bytesPerCluster: 4_096,
                readPhysical: { _ in [0] },
                consume: { _, _ in }
            )
        }
    }

    /// Every read is whole, so only the exhausted plan fails.
    @Test func insufficientPlansFailClosed() throws {
        var requests: [NTFSMFTReadRequest] = []
        #expect(throws: NTFSMFTStreamError.invalidPlan) {
            try NTFSMFTStreamReader.read(
                plan: Self.insufficientPlan,
                bytesPerCluster: 4_096,
                readPhysical: { request in
                    requests.append(request)
                    return [UInt8](repeating: 0, count: request.byteCount)
                },
                consume: { _, _ in }
            )
        }
        #expect(requests == [NTFSMFTReadRequest(physicalOffset: 40_960, byteCount: 4_096)])
    }
}
