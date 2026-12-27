import Testing
@testable import DiskitWindowsMFT

/// Record queries (FSCTL_GET_NTFS_FILE_RECORD) return nonresident list and
/// reparse values unread. These tests drive the bootstrap and the inventory
/// samples through injected record-query and cluster-read closures.
@Suite("NTFS hydrated record queries")
struct NTFSHydratedRecordQueryTests {
    private static let cluster: UInt32 = 4_096

    private struct ListReadFailure: Error, Equatable {}

    @Test func nonresidentRecordZeroListPlansItsDataContinuation() throws {
        let disk = [UInt64(10): listValue([
            (lowestVCN: 0, reference: UInt64(7) << 48, instance: 3),
            (lowestVCN: 4, reference: UInt64(8) << 48 | 27, instance: 9),
        ])]
        var queried: [UInt64] = []
        let bootstrap = try NTFSNativeMFTReader.bootstrap(
            bytesPerCluster: Self.cluster,
            maximumReadSize: 65_536,
            queryRecord: { number in
                queried.append(number)
                return try sample(mftRecords[number], number)
            },
            readPhysical: { try read(disk, $0) }
        )
        #expect(queried == [0, 27])
        #expect(bootstrap.base.attributeListEntries.count == 2)
        #expect(bootstrap.extensions.keys.sorted() == [27])
        #expect(bootstrap.plan.runs.map(\.startingVCN) == [0, 4])
        #expect(bootstrap.plan.runs.map(\.startingLCN) == [40, 400])
        #expect(bootstrap.plan.validDataLength == 28_000)
    }

    @Test func failingRecordZeroListReadPropagates() {
        var queried: [UInt64] = []
        var thrown: (any Error)?
        do {
            _ = try NTFSNativeMFTReader.bootstrap(
                bytesPerCluster: Self.cluster,
                maximumReadSize: 65_536,
                queryRecord: { number in
                    queried.append(number)
                    return try sample(mftRecords[number], number)
                },
                readPhysical: { _ in throw ListReadFailure() }
            )
        } catch {
            thrown = error
        }
        #expect(thrown as? ListReadFailure == ListReadFailure())
        #expect(queried == [0])
    }

    @Test func nonresidentListAndReparseSamplesMatchTheStreamRecord() throws {
        let reparse: [UInt8] = [0x03, 0x00, 0x00, 0xA0] + (1...20).map { UInt8($0) }
        let disk: [UInt64: [UInt8]] = [
            20: listValue([(lowestVCN: 0, reference: UInt64(1) << 48 | 42, instance: 2)]),
            30: reparse,
        ]
        let raw: [UInt64: NTFSFileRecord] = [
            42: record(number: 42, attributes: [
                nonresident(NTFSAttribute.attributeListType, size: disk[20]!.count, lcn: 20),
            ]),
            43: record(number: 43, attributes: [
                nonresident(NTFSAttribute.reparsePointType, size: reparse.count, lcn: 30),
            ]),
        ]
        let samples = try NTFSNativeInventory.querySamples(
            of: [usn(42), usn(43)],
            limit: 2,
            bytesPerCluster: Self.cluster,
            queryRecord: { try sample(raw[$0], $0) },
            readPhysical: { try read(disk, $0) }
        )
        // The sequential reader hydrates every record it streams.
        func streamed(_ number: UInt64, _ disk: [UInt64: [UInt8]]) throws -> NTFSFileRecord {
            try NTFSNativeMFTReader.hydrateNonresidentSemanticValues(
                raw[number]!,
                bytesPerCluster: Self.cluster,
                maximumReadSize: 4_194_304,
                readPhysical: { try read(disk, $0) }
            )
        }
        let streamedList = try streamed(42, disk)
        let streamedReparse = try streamed(43, disk)
        #expect(samples.map(\.returnedRecordNumber) == [42, 43])
        #expect(samples.first?.record.attributeListEntries.count == 1)
        #expect(samples.first?.record == streamedList)
        #expect(samples.last?.record == streamedReparse)

        // A record whose reparse data changed between the reads still differs.
        var changed = disk
        changed[30] = [0x03, 0x00, 0x00, 0xA0] + [UInt8](repeating: 0x7f, count: 20)
        let changedReparse = try streamed(43, changed)
        #expect(samples.last?.record != changedReparse)
    }

    @Test func sampleLimitBoundsTheQueries() throws {
        let records = [10, 11, 10, 12, 13, 14].map { usn(UInt64($0)) }
        var queried: [UInt64] = []
        func samples(_ limit: Int) throws -> [NTFSFileRecordSample] {
            queried = []
            return try NTFSNativeInventory.querySamples(
                of: records,
                limit: limit,
                bytesPerCluster: Self.cluster,
                queryRecord: { number in
                    queried.append(number)
                    return try sample(record(number: UInt32(number), attributes: []), number)
                },
                readPhysical: { request in
                    Issue.record("unexpected cluster read \(request)")
                    return []
                }
            )
        }
        let none = try samples(0)
        #expect(none.isEmpty)
        #expect(queried.isEmpty)
        let three = try samples(3)
        #expect(three.map(\.requestedRecordNumber) == [10, 11, 12])
        #expect(queried == [10, 11, 12])
        let one = try samples(1)
        #expect(one.map(\.requestedRecordNumber) == [10])
        #expect(queried == [10])
        _ = try samples(6)
        #expect(queried == [10, 11, 12, 13, 14])
    }

    // MARK: - Fixtures

    /// Record 0 as FSCTL returns it: `$DATA` VCNs 0-3 and a nonresident
    /// `$ATTRIBUTE_LIST` at LCN 10 whose entries are not yet parsed; record
    /// 27 holds the `$DATA` continuation from VCN 4.
    private var mftRecords: [UInt64: NTFSFileRecord] {
        [
            0: record(number: 0, sequence: 7, attributes: [
                data(instance: 3, lowestVCN: 0, highestVCN: 3, lcn: 40,
                     allocated: 32_768, fileSize: 30_000, valid: 28_000),
                nonresident(NTFSAttribute.attributeListType, size: 64, lcn: 10),
            ]),
            27: record(number: 27, sequence: 8, base: UInt64(7) << 48, attributes: [
                data(instance: 9, lowestVCN: 4, highestVCN: 7, lcn: 400,
                     allocated: 0, fileSize: 0, valid: 0),
            ]),
        ]
    }

    private func sample(_ record: NTFSFileRecord?, _ number: UInt64) throws -> NTFSFileRecordSample {
        guard let record else {
            throw NTFSInventoryError.recordMismatch(requested: number, returned: 0)
        }
        return NTFSFileRecordSample(
            requestedRecordNumber: number,
            returnedRecordNumber: number,
            record: record
        )
    }

    /// Serves whole clusters from `disk`, keyed by LCN, zero-padded.
    private func read(_ disk: [UInt64: [UInt8]], _ request: NTFSMFTReadRequest) throws -> [UInt8] {
        let lcn = request.physicalOffset / UInt64(Self.cluster)
        guard let value = disk[lcn] else {
            Issue.record("unexpected cluster read \(request)")
            return []
        }
        return value + [UInt8](repeating: 0, count: request.byteCount - value.count)
    }

    private func usn(_ number: UInt64) -> NTFSUSNRecord {
        NTFSUSNRecord(
            fileReference: NTFSFileReference(rawValue: UInt64(1) << 48 | number),
            parentReference: NTFSFileReference(rawValue: UInt64(5) << 48 | 5),
            usn: 0,
            reason: 0,
            fileAttributes: 0,
            name: []
        )
    }

    private func record(
        number: UInt32,
        sequence: UInt16 = 1,
        base: UInt64 = 0,
        attributes: [NTFSAttribute]
    ) -> NTFSFileRecord {
        NTFSFileRecord(
            header: NTFSFileRecordHeader(
                sequenceNumber: sequence,
                hardLinkCount: 1,
                firstAttributeOffset: 56,
                flags: NTFSFileRecordHeader.inUseFlag,
                usedSize: 1_024,
                allocatedSize: 1_024,
                baseFileRecord: NTFSFileReference(rawValue: base),
                recordNumber: number
            ),
            attributes: attributes,
            fileNames: [],
            attributeListEntries: []
        )
    }

    private func nonresident(_ typeCode: UInt32, size: Int, lcn: Int64) -> NTFSAttribute {
        NTFSAttribute(
            typeCode: typeCode,
            flags: 0,
            instance: 4,
            name: [],
            form: .nonresident(NTFSNonresidentAttribute(
                lowestVCN: 0,
                highestVCN: 0,
                allocatedLength: UInt64(Self.cluster),
                fileSize: UInt64(size),
                validDataLength: UInt64(size),
                totalAllocated: nil,
                runs: [NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: lcn)]
            ))
        )
    }

    private func data(
        instance: UInt16,
        lowestVCN: UInt64,
        highestVCN: UInt64,
        lcn: Int64,
        allocated: UInt64,
        fileSize: UInt64,
        valid: UInt64
    ) -> NTFSAttribute {
        NTFSAttribute(
            typeCode: NTFSAttribute.dataType,
            flags: 0,
            instance: instance,
            name: [],
            form: .nonresident(NTFSNonresidentAttribute(
                lowestVCN: lowestVCN,
                highestVCN: highestVCN,
                allocatedLength: allocated,
                fileSize: fileSize,
                validDataLength: valid,
                totalAllocated: nil,
                runs: [NTFSDataRun(
                    startingVCN: lowestVCN,
                    clusterCount: highestVCN - lowestVCN + 1,
                    startingLCN: lcn
                )]
            ))
        )
    }

    /// Unnamed `$DATA` attribute-list entries, 32 bytes each.
    private func listValue(
        _ entries: [(lowestVCN: UInt64, reference: UInt64, instance: UInt16)]
    ) -> [UInt8] {
        var bytes: [UInt8] = []
        for entry in entries {
            var raw = [UInt8](repeating: 0, count: 32)
            put(UInt64(NTFSAttribute.dataType), in: &raw, at: 0, width: 4)
            put(32, in: &raw, at: 4, width: 2)
            raw[7] = 26
            put(entry.lowestVCN, in: &raw, at: 8, width: 8)
            put(entry.reference, in: &raw, at: 16, width: 8)
            put(UInt64(entry.instance), in: &raw, at: 24, width: 2)
            bytes += raw
        }
        return bytes
    }

    private func put(_ value: UInt64, in bytes: inout [UInt8], at offset: Int, width: Int) {
        for index in 0..<width {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt64(index * 8))
        }
    }
}
