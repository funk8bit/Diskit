import Testing
@testable import DiskitWindowsMFT

@Suite("NTFS allocation breakdown")
struct NTFSAllocationBreakdownTests {
    @Test func splitsAllocationByCategoryAndStreamForm() throws {
        let cluster: UInt64 = 4_096
        var breakdown = NTFSAllocationBreakdown()
        let records: [(UInt64, NTFSFileRecord)] = [
            (0, record(0, name: "$MFT", parent: 5, attributes: [nonresident(held: 10)])),
            (5, record(5, name: ".", parent: 5, directory: true,
                       attributes: [nonresident(held: 2, type: NTFSAttribute.indexAllocationType)])),
            (11, record(11, name: "$Extend", parent: 5, directory: true)),
            (40, record(40, name: "$UsnJrnl", parent: 11, attributes: [nonresident(held: 3, sparse: 100)])),
            (67, record(67, name: "$ObjId", parent: 11,
                        attributes: [nonresident(held: 1, type: NTFSAttribute.indexAllocationType)])),
            (64, record(64, name: "a.txt", parent: 5, attributes: [resident(13)])),
            (65, record(65, name: "b.bin", parent: 5, links: 2, attributes: [nonresident(held: 4, sparse: 2)])),
            // An extension record's extent belongs to its base file.
            (66, record(66, base: 65, attributes: [nonresident(held: 1)])),
        ]
        for (number, record) in records {
            breakdown.consume(recordNumber: number, record: record)
        }
        let report = try breakdown.report(geometry: geometry(total: 1_000, free: 900))
        let lines = Set(report.split(separator: "\n").map(String.init))

        #expect(lines.contains("volumeUsedBytes=\(100 * cluster)"))
        #expect(lines.contains("inUseRecords=8"))
        #expect(lines.contains("baseRecords=7"))
        #expect(lines.contains(
            "category.system nodes=2 scan=\(10 * cluster) residentStreams=0 residentBytes=0 " +
                "dataHeld=\(10 * cluster) dataSparse=0 directoryIndex=0 uncountedIndex=0 uncountedOther=0"
        ))
        #expect(lines.contains(
            "category.extend nodes=2 scan=\(3 * cluster) residentStreams=0 residentBytes=0 " +
                "dataHeld=\(3 * cluster) dataSparse=\(100 * cluster) directoryIndex=0 " +
                "uncountedIndex=\(cluster) uncountedOther=0"
        ))
        // Resident data is counted at its 8-byte-aligned length, as the scan does.
        #expect(lines.contains(
            "category.user nodes=3 scan=\(2 * cluster + 16 + 5 * cluster) residentStreams=1 " +
                "residentBytes=16 dataHeld=\(5 * cluster) dataSparse=\(2 * cluster) " +
                "directoryIndex=\(2 * cluster) uncountedIndex=0 uncountedOther=0"
        ))
        #expect(lines.contains("multiLinkFiles=1 multiLinkScanBytes=\(5 * cluster)"))
        let scan = 10 * cluster + 3 * cluster + 2 * cluster + 16 + 5 * cluster
        #expect(lines.contains("scanEquivalentBytes=\(scan)"))
        #expect(lines.contains("scanMinusUsedBytes=\(Int64(scan) - Int64(100 * cluster))"))
        #expect(report.contains("system.0 name=$MFT scan=\(10 * cluster)"))
        #expect(report.contains("extend.40 name=$UsnJrnl scan=\(3 * cluster)"))
        #expect(lines.contains(
            "unresolvedExtensions records=0 residentStreams=0 residentBytes=0 dataHeld=0 dataSparse=0 index=0 other=0"
        ))
    }

    /// Overflowing cluster and byte arithmetic is an error naming
    /// the record; signed differences beyond Int64 are printed, not converted.
    @Test func overflowingAccountingIsReportedNotTrapped() throws {
        let normal = geometry(total: 1_000, free: 900)
        func breakdown(_ records: [(UInt64, NTFSFileRecord)]) -> NTFSAllocationBreakdown {
            var breakdown = NTFSAllocationBreakdown()
            for (number, record) in records { breakdown.consume(recordNumber: number, record: record) }
            return breakdown
        }
        // One run of 2^52 clusters is 2^64 bytes.
        #expect(throws: NTFSAllocationBreakdownError.arithmeticOverflow(recordNumber: 64)) {
            try breakdown([(64, record(64, attributes: [nonresident(held: 1 << 52)]))]).report(geometry: normal)
        }
        // Clusters summed within a record, and an extension joining its base.
        #expect(throws: NTFSAllocationBreakdownError.arithmeticOverflow(recordNumber: 64)) {
            try breakdown([
                (64, record(64, attributes: [nonresident(held: 1 << 63), nonresident(held: 1 << 63)])),
            ]).report(geometry: normal)
        }
        #expect(throws: NTFSAllocationBreakdownError.arithmeticOverflow(recordNumber: 66)) {
            try breakdown([
                (65, record(65, attributes: [nonresident(held: 1 << 63)])),
                (66, record(66, base: 65, attributes: [nonresident(held: 1 << 63)])),
            ]).report(geometry: normal)
        }
        // Two records of 2^63 bytes each: the category and scan totals overflow.
        #expect(throws: NTFSAllocationBreakdownError.arithmeticOverflow(recordNumber: 65)) {
            try breakdown([
                (64, record(64, attributes: [nonresident(held: 1 << 51)])),
                (65, record(65, attributes: [nonresident(held: 1 << 51)])),
            ]).report(geometry: normal)
        }
        // Volume byte counts that do not fit.
        #expect(throws: NTFSAllocationBreakdownError.invalidVolumeGeometry) {
            try breakdown([]).report(geometry: geometry(total: 1 << 52, free: 0))
        }
        #expect(throws: NTFSAllocationBreakdownError.invalidVolumeGeometry) {
            try breakdown([]).report(geometry: geometry(total: 10, free: 11))
        }

        // Totals above Int64.max still give an exact signed difference.
        let scan: UInt64 = ((1 << 51) + (1 << 50)) * 4_096
        let large = try breakdown([(64, record(64, attributes: [nonresident(held: (1 << 51) + (1 << 50))]))])
            .report(geometry: normal)
        let largeLines = Set(large.split(separator: "\n").map(String.init))
        #expect(largeLines.contains("scanEquivalentBytes=\(scan)"))
        #expect(largeLines.contains("scanMinusUsedBytes=\(scan - 100 * 4_096)"))
        let used = try breakdown([(64, record(64, attributes: [nonresident(held: 1)]))])
            .report(geometry: geometry(total: 1 << 51, free: 0))
        let usedLines = Set(used.split(separator: "\n").map(String.init))
        #expect(usedLines.contains("volumeUsedBytes=\(UInt64(1) << 63)"))
        #expect(usedLines.contains("scanMinusUsedBytes=-\((UInt64(1) << 63) - 4_096)"))
    }

    /// An extension joins only an in-use base of its full
    /// reference, in any order; the rest are counted as unresolved.
    @Test func extensionsJoinOnlyTheirFullBaseIdentity() throws {
        let cluster: UInt64 = 4_096
        let records: [(UInt64, NTFSFileRecord)] = [
            // Before its base, with the base's sequence: joins it.
            (66, record(66, base: 65, baseSequence: 2, attributes: [nonresident(held: 1)])),
            (65, record(65, name: "b.bin", sequence: 2, attributes: [nonresident(held: 4)])),
            // An older incarnation of 65.
            (67, record(67, base: 65, baseSequence: 1, attributes: [nonresident(held: 8)])),
            // A missing base, an unused base and an extension as base.
            (68, record(68, base: 90, attributes: [nonresident(held: 16)])),
            (70, record(70, name: "gone", inUse: false, attributes: [nonresident(held: 64)])),
            (71, record(71, base: 70, attributes: [nonresident(held: 32, sparse: 2)])),
            (72, record(72, base: 66, baseSequence: 1, attributes: [resident(5)])),
        ]
        for order in [records, Array(records.reversed())] {
            var breakdown = NTFSAllocationBreakdown()
            for (number, record) in order { breakdown.consume(recordNumber: number, record: record) }
            let report = try breakdown.report(geometry: geometry(total: 1_000, free: 900))
            let lines = Set(report.split(separator: "\n").map(String.init))

            #expect(lines.contains("inUseRecords=6"))
            #expect(lines.contains("baseRecords=1"))
            #expect(lines.contains("scanEquivalentBytes=\(5 * cluster)"))
            #expect(lines.contains(
                "category.user nodes=1 scan=\(5 * cluster) residentStreams=0 residentBytes=0 " +
                    "dataHeld=\(5 * cluster) dataSparse=0 directoryIndex=0 uncountedIndex=0 uncountedOther=0"
            ))
            #expect(lines.contains(
                "unresolvedExtensions records=4 residentStreams=1 residentBytes=8 " +
                    "dataHeld=\(56 * cluster) dataSparse=\(2 * cluster) index=0 other=0"
            ))
        }
    }

    private func record(
        _ number: UInt32,
        name: String = "",
        parent: UInt64 = 5,
        directory: Bool = false,
        links: UInt16 = 1,
        sequence: UInt16 = 1,
        inUse: Bool = true,
        base: UInt64 = 0,
        baseSequence: UInt64 = 1,
        attributes: [NTFSAttribute] = []
    ) -> NTFSFileRecord {
        NTFSFileRecord(
            header: NTFSFileRecordHeader(
                sequenceNumber: sequence,
                hardLinkCount: links,
                firstAttributeOffset: 56,
                flags: (inUse ? NTFSFileRecordHeader.inUseFlag : 0) |
                    (directory ? NTFSFileRecordHeader.directoryFlag : 0),
                usedSize: 1_024,
                allocatedSize: 1_024,
                baseFileRecord: NTFSFileReference(rawValue: base == 0 ? 0 : base | baseSequence << 48),
                recordNumber: number
            ),
            attributes: attributes,
            fileNames: base == 0 ? [NTFSFileName(
                parent: NTFSFileReference(rawValue: parent | 1 << 48),
                namespace: NTFSFileName.ntfsNamespace,
                name: Array(name.utf16)
            )] : [],
            attributeListEntries: []
        )
    }

    private func resident(_ length: Int) -> NTFSAttribute {
        NTFSAttribute(
            typeCode: NTFSAttribute.dataType, flags: 0, instance: 1, name: [],
            form: .resident(value: Array(repeating: 0, count: length))
        )
    }

    private func nonresident(
        held: UInt64,
        sparse: UInt64 = 0,
        type: UInt32 = NTFSAttribute.dataType
    ) -> NTFSAttribute {
        var runs = [NTFSDataRun(startingVCN: 0, clusterCount: held, startingLCN: 100)]
        if sparse > 0 { runs.append(NTFSDataRun(startingVCN: held, clusterCount: sparse, startingLCN: nil)) }
        return NTFSAttribute(
            typeCode: type, flags: 0, instance: 2, name: [],
            form: .nonresident(NTFSNonresidentAttribute(
                lowestVCN: 0,
                highestVCN: held + sparse - 1,
                allocatedLength: (held + sparse) &* 4_096,
                fileSize: (held + sparse) &* 4_096,
                validDataLength: (held + sparse) &* 4_096,
                totalAllocated: nil,
                runs: runs
            ))
        )
    }

    private func geometry(total: UInt64, free: UInt64) -> NTFSVolumeGeometry {
        NTFSVolumeGeometry(
            volumeSerialNumber: 1, numberOfSectors: total * 8, totalClusters: total, freeClusters: free,
            bytesPerSector: 512, bytesPerCluster: 4_096, bytesPerFileRecord: 1_024, clustersPerFileRecord: 0,
            mftValidDataLength: 0, mftStartLCN: 0, mftMirrorStartLCN: 0, majorVersion: 3, minorVersion: 1
        )
    }
}
