import Testing
@testable import DiskitWindowsMFT

@Suite("NTFS MFT parser")
struct NTFSParserTests {
    @Test func fileReferenceSeparatesRecordAndSequence() {
        let reference = NTFSFileReference(rawValue: 0x1234_0000_89ab_cdef)
        #expect(reference.recordNumber == 0x0000_89ab_cdef)
        #expect(reference.sequenceNumber == 0x1234)
    }

    @Test func recordFixupsAttributesNamesAndRunsAreParsed() throws {
        let parent = UInt64(0x0007_0000_0000_0005)
        let name = Array("alpha".utf16)
        let fileName = residentAttribute(
            type: NTFSAttribute.fileNameType,
            value: fileNameValue(parent: parent, namespace: 3, name: name)
        )
        let data = nonresidentAttribute(
            type: NTFSAttribute.dataType,
            name: Array("ads".utf16),
            lowestVCN: 0,
            highestVCN: 2,
            allocated: 12_288,
            fileSize: 9_000,
            validData: 9_000,
            mappingPairs: [0x11, 0x03, 0x05, 0]
        )
        let bytes = fileRecord(
            attributes: [fileName, data],
            sequence: 9,
            links: 2,
            flags: NTFSFileRecordHeader.inUseFlag,
            recordNumber: 42
        )

        let record = try NTFSParser.parseFileRecord(bytes)
        #expect(record.header.sequenceNumber == 9)
        #expect(record.header.hardLinkCount == 2)
        #expect(record.header.isInUse)
        #expect(!record.header.isDirectory)
        #expect(record.header.recordNumber == 42)
        #expect(record.fileNames == [
            NTFSFileName(
                parent: NTFSFileReference(rawValue: parent),
                namespace: 3,
                name: name
            ),
        ])
        #expect(record.attributes.count == 2)
        #expect(record.attributes[1].name == Array("ads".utf16))
        guard case let .nonresident(nonresident) = record.attributes[1].form else {
            Issue.record("Expected nonresident data")
            return
        }
        #expect(nonresident.allocatedLength == 12_288)
        #expect(nonresident.fileSize == 9_000)
        #expect(nonresident.totalAllocated == nil)
        #expect(nonresident.runs == [
            NTFSDataRun(startingVCN: 0, clusterCount: 3, startingLCN: 5),
        ])
    }

    // Some drivers still write NTFS 3.0 record headers on 3.1 volumes: the
    // update sequence array starts at 0x2A and there is no record number.
    @Test func legacyHeaderLayoutHasNoRecordNumber() throws {
        let name = Array("controlnet".utf16)
        let bytes = fileRecord(
            attributes: [residentAttribute(
                type: NTFSAttribute.fileNameType,
                value: fileNameValue(parent: 5 | 3 << 48, namespace: 1, name: name)
            )],
            sequence: 3,
            links: 1,
            flags: NTFSFileRecordHeader.inUseFlag | NTFSFileRecordHeader.directoryFlag,
            legacyHeader: true
        )
        let record = try NTFSParser.parseFileRecord(bytes)
        #expect(record.header.recordNumber == nil)
        #expect(record.fileNames.map(\.name) == [name])

        var compactBytes = bytes
        let parsed = try NTFSParser.parseCompactFileRecord(
            &compactBytes,
            recordNumber: 790_664
        )
        let compact = try #require(parsed.record)
        #expect(compact.headerRecordNumber == nil)
        #expect(compact.recordNumber == 790_664)

        let current = fileRecord(
            attributes: [],
            sequence: 1,
            links: 1,
            flags: NTFSFileRecordHeader.inUseFlag,
            recordNumber: 790_664
        )
        #expect(try NTFSParser.parseFileRecord(current).header.recordNumber == 790_664)
    }

    // `--record` diagnostics read raw stream slots, before fixups: the
    // legacy fixture keeps the saved sector words 0xaaaa, 0xbbbb at 44-47.
    @Test func diagnosticsCountLegacyLayoutSlotsApartFromHeaderMismatches() {
        let legacy = fileRecord(
            attributes: [], sequence: 3, links: 1,
            flags: NTFSFileRecordHeader.inUseFlag, legacyHeader: true
        )
        #expect(legacy[44...47] == [0xaa, 0xaa, 0xbb, 0xbb])
        for slot: UInt64 in [790_664, 0xbbbb_aaaa] {
            #expect(NTFSRecordDiagnostics.classify(legacy, slot: slot) == .legacyLayout)
        }
        #expect(NTFSRecordDiagnostics.headerField(legacy) == "header=absent")
        let summary = NTFSRecordDiagnostics.headerSummary(legacy)
        #expect(summary.contains(" header=absent "))
        #expect(!summary.contains(String(0xbbbb_aaaa as UInt32)))
    }

    @Test func diagnosticsCompareModernHeaderNumbersWithTheirSlot() {
        let modern = inUseRecord(number: 790_664)
        #expect(NTFSRecordDiagnostics.classify(modern, slot: 790_664) == .matching)
        #expect(NTFSRecordDiagnostics.classify(modern, slot: 7) == .mismatch(790_664))
        #expect(NTFSRecordDiagnostics.classify(inUseRecord(number: 0), slot: 5) == .mismatch(0))
        #expect(NTFSRecordDiagnostics.headerField(modern) == "header=790664")
        #expect(NTFSRecordDiagnostics.headerSummary(modern).contains(" header=790664 "))

        let deleted = fileRecord(
            attributes: [], sequence: 1, links: 1, flags: 0, recordNumber: 9
        )
        var notFile = modern
        notFile[0...3] = [0x42, 0x41, 0x41, 0x44]
        #expect(NTFSRecordDiagnostics.classify(deleted, slot: 7) == .unused)
        #expect(NTFSRecordDiagnostics.classify(notFile, slot: 7) == .unused)
    }

    @Test func updateSequenceRejectsTornRecordAndRestoresTrailers() throws {
        let bytes = fileRecord(attributes: [], sequence: 1, links: 1, flags: 1)
        let fixed = try NTFSParser.applyUpdateSequenceFixups(bytes)
        #expect(fixed[510] == 0xaa)
        #expect(fixed[511] == 0xaa)
        #expect(fixed[1022] == 0xbb)
        #expect(fixed[1023] == 0xbb)

        var torn = bytes
        torn[1022] = 0
        #expect(throws: NTFSParseError.invalidUpdateSequence) {
            try NTFSParser.parseFileRecord(torn)
        }

        let restored = try NTFSParser.parseFileRecord(
            fixed,
            updateSequenceState: .restoredByFilesystem
        )
        #expect(restored.header.sequenceNumber == 1)
    }

    @Test func mappingPairsHandleSparseAndSignedDeltas() throws {
        let runs = try NTFSParser.parseMappingPairs(
            [0x11, 0x03, 0x05, 0x01, 0x02, 0x11, 0x01, 0xfe, 0][...],
            lowestVCN: 0
        )
        #expect(runs == [
            NTFSDataRun(startingVCN: 0, clusterCount: 3, startingLCN: 5),
            NTFSDataRun(startingVCN: 3, clusterCount: 2, startingLCN: nil),
            NTFSDataRun(startingVCN: 5, clusterCount: 1, startingLCN: 3),
        ])
    }

    @Test func mappingPairsRejectMalformedAndOverflowingInput() {
        #expect(throws: NTFSParseError.invalidMappingPairs) {
            try NTFSParser.parseMappingPairs([0x11, 0x01][...], lowestVCN: 0)
        }
        #expect(throws: NTFSParseError.invalidMappingPairs) {
            try NTFSParser.parseMappingPairs([0x09, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0][...],
                                             lowestVCN: 0)
        }
        #expect(throws: NTFSParseError.arithmeticOverflow) {
            try NTFSParser.parseMappingPairs(
                [
                    0x81, 0x01, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f,
                    0x11, 0x01, 0x01, 0,
                ][...],
                lowestVCN: 0
            )
        }
    }

    @Test func residentAttributeListIsParsed() throws {
        var list = [UInt8](repeating: 0, count: 32)
        put32(NTFSAttribute.dataType, in: &list, at: 0)
        put16(32, in: &list, at: 4)
        put64(7, in: &list, at: 8)
        put64(0x0021_0000_0000_0042, in: &list, at: 16)
        put16(3, in: &list, at: 24)
        let bytes = fileRecord(
            attributes: [
                residentAttribute(type: NTFSAttribute.attributeListType, value: list),
            ],
            sequence: 2,
            links: 1,
            flags: 1
        )

        let record = try NTFSParser.parseFileRecord(bytes)
        #expect(record.attributeListEntries == [
            NTFSAttributeListEntry(
                typeCode: NTFSAttribute.dataType,
                lowestVCN: 7,
                segmentReference: NTFSFileReference(rawValue: 0x0021_0000_0000_0042),
                instance: 3,
                name: []
            ),
        ])
    }

    @Test func compressedOrSparseAttributeReadsTotalAllocatedField() throws {
        let data = nonresidentAttribute(
            type: NTFSAttribute.dataType,
            name: [],
            flags: 0x8000,
            lowestVCN: 0,
            highestVCN: 3,
            allocated: 16_384,
            fileSize: 16_384,
            validData: 16_384,
            totalAllocated: 4_096,
            mappingPairs: [0x01, 0x04, 0]
        )
        let record = try NTFSParser.parseFileRecord(
            fileRecord(attributes: [data], sequence: 1, links: 1, flags: 1)
        )
        guard case let .nonresident(nonresident) = record.attributes[0].form else {
            Issue.record("Expected nonresident data")
            return
        }
        #expect(nonresident.totalAllocated == 4_096)
        #expect(nonresident.runs == [
            NTFSDataRun(startingVCN: 0, clusterCount: 4, startingLCN: nil),
        ])
    }

    /// A later extent of a sparse stream has the 64-byte header: no
    /// total-allocated field, name at 64. Modelled on a live
    /// `$UsnJrnl:$J` extension record whose rejection ended an MFT scan.
    @Test func laterSparseExtentHasNoTotalAllocatedField() throws {
        let data = nonresidentAttribute(
            type: NTFSAttribute.dataType, name: Array("$J".utf16), flags: 0x8000,
            lowestVCN: 16, highestVCN: 17, allocated: 0, fileSize: 0,
            validData: 0, mappingPairs: [0x01, 0x01, 0x11, 0x01, 0x05, 0]
        )
        #expect(data[10] == 64 && data[32] == 72) // name and pairs offsets as captured
        let bytes = fileRecord(attributes: [data], sequence: 1, links: 0, flags: 1)
        let full = try NTFSParser.parseFileRecord(bytes)
        guard case let .nonresident(nonresident) = full.attributes[0].form else {
            Issue.record("Expected nonresident data")
            return
        }
        #expect(full.attributes[0].name == Array("$J".utf16))
        #expect(nonresident.totalAllocated == nil)
        #expect(nonresident.runs == [
            NTFSDataRun(startingVCN: 16, clusterCount: 1, startingLCN: nil),
            NTFSDataRun(startingVCN: 17, clusterCount: 1, startingLCN: 5),
        ])
        var compactBytes = bytes
        let compact = try #require(
            try NTFSParser.parseCompactFileRecord(&compactBytes, recordNumber: 0).record
        )
        #expect(compact.attributes[0].name == Array("$J".utf16))
        guard case let .nonresident(_, _, _, _, totalAllocated, _, _, _) =
            compact.attributes[0].form
        else {
            Issue.record("Expected compact nonresident data")
            return
        }
        #expect(totalAllocated == nil)
    }

    @Test func compactSemanticParserMatchesFullSemanticConstruction() throws {
        var standard = [UInt8](repeating: 0, count: 36)
        put32(0x20, in: &standard, at: 32)
        let parent = UInt64(0x0002_0000_0000_0005)
        let bytes = fileRecord(
            attributes: [
                residentAttribute(type: 0x10, value: standard),
                residentAttribute(
                    type: NTFSAttribute.fileNameType,
                    value: fileNameValue(
                        parent: parent,
                        namespace: NTFSFileName.ntfsNamespace,
                        name: Array("payload.bin".utf16)
                    )
                ),
                nonresidentAttribute(
                    type: NTFSAttribute.dataType,
                    name: Array("stream".utf16),
                    flags: 0x8000,
                    lowestVCN: 0,
                    highestVCN: 3,
                    allocated: 16_384,
                    fileSize: 12_000,
                    validData: 12_000,
                    totalAllocated: 12_288,
                    mappingPairs: [0x11, 0x03, 0x05, 0x01, 0x01, 0]
                ),
                residentAttribute(
                    type: 0x90,
                    value: [UInt8](repeating: 0xcc, count: 240)
                ),
            ],
            sequence: 2,
            links: 1,
            flags: NTFSFileRecordHeader.inUseFlag,
            recordNumber: 5
        )
        let full = try NTFSParser.parseFileRecord(bytes)
        var compactBytes = bytes
        let parsed = try NTFSParser.parseCompactFileRecord(
            &compactBytes,
            recordNumber: 5
        )
        #expect(!parsed.requiresHydration)
        let compact = try #require(parsed.record)
        let expected = try NTFSSemanticIndexer.build(
            records: [(5, full)],
            bytesPerCluster: 4_096
        )
        let actual = try NTFSSemanticIndexer.build(
            compactRecords: [compact],
            bytesPerCluster: 4_096
        )
        #expect(actual == expected)
        #expect(compactBytes[510] == 0xaa)
        #expect(compactBytes[1022] == 0xbb)
    }

    @Test func compactSemanticParserDefersNonresidentSemanticHydration() throws {
        let bytes = fileRecord(
            attributes: [
                nonresidentAttribute(
                    type: NTFSAttribute.reparsePointType,
                    name: [],
                    lowestVCN: 0,
                    highestVCN: 0,
                    allocated: 4_096,
                    fileSize: 16,
                    validData: 16,
                    mappingPairs: [0x11, 0x01, 0x05, 0]
                ),
            ],
            sequence: 1,
            links: 1,
            flags: NTFSFileRecordHeader.inUseFlag,
            recordNumber: 9
        )
        var compactBytes = bytes
        let parsed = try NTFSParser.parseCompactFileRecord(
            &compactBytes,
            recordNumber: 9
        )
        #expect(parsed.record != nil)
        #expect(parsed.requiresHydration)
    }

    @Test func compactSemanticParserSkipsDeletedRecordAttributes() throws {
        var bytes = fileRecord(
            attributes: [],
            sequence: 1,
            links: 0,
            flags: 0,
            recordNumber: 99
        )
        // A deleted record cannot contribute semantic state. Its stale
        // attribute area is intentionally not materialized or interpreted.
        put32(NTFSAttribute.dataType, in: &bytes, at: 56)
        let parsed = try NTFSParser.parseCompactFileRecord(
            &bytes,
            recordNumber: 99
        )
        #expect(parsed.record == nil)
        #expect(!parsed.requiresHydration)
    }

    @Test func unusedSlotsAreSkippedBeforeTheirSignatureOrFixupsAreChecked() throws {
        // An unused slot marked bad ("BAAD") or torn mid-write is skipped.
        var bad = fileRecord(attributes: [], sequence: 1, links: 0, flags: 0, recordNumber: 7)
        bad[0...3] = [0x42, 0x41, 0x41, 0x44]
        #expect(try NTFSParser.parseCompactFileRecord(&bad, recordNumber: 7).record == nil)
        var torn = fileRecord(attributes: [], sequence: 1, links: 0, flags: 0, recordNumber: 8)
        torn[1022] ^= 0xff
        #expect(try NTFSParser.parseCompactFileRecord(&torn, recordNumber: 8).record == nil)
        var zeroed = [UInt8](repeating: 0, count: 1024)
        #expect(try NTFSParser.parseCompactFileRecord(&zeroed, recordNumber: 9).record == nil)

        // The same damage in a slot in use still fails.
        var badInUse = fileRecord(attributes: [], sequence: 1, links: 1,
                                  flags: NTFSFileRecordHeader.inUseFlag, recordNumber: 10)
        badInUse[0...3] = [0x42, 0x41, 0x41, 0x44]
        #expect(throws: NTFSParseError.invalidSignature) {
            try NTFSParser.parseCompactFileRecord(&badInUse, recordNumber: 10)
        }
        var tornInUse = fileRecord(attributes: [], sequence: 1, links: 1,
                                   flags: NTFSFileRecordHeader.inUseFlag, recordNumber: 11)
        tornInUse[1022] ^= 0xff
        #expect(throws: NTFSParseError.invalidUpdateSequence) {
            try NTFSParser.parseCompactFileRecord(&tornInUse, recordNumber: 11)
        }
    }

    // The full reader (inventory --semantic and the other full-reader
    // commands) frames these slots exactly as the volume read does.
    @Test func fullReaderSkipsUnusedSlotsBeforeTheirSignatureOrFixups() {
        var bad = fileRecord(attributes: [], sequence: 1, links: 0, flags: 0, recordNumber: 1)
        bad[0...3] = [0x42, 0x41, 0x41, 0x44]
        var torn = fileRecord(attributes: [], sequence: 1, links: 0, flags: 0, recordNumber: 2)
        torn[1022] ^= 0xff
        var stale = fileRecord(attributes: [], sequence: 1, links: 0, flags: 0, recordNumber: 4)
        put32(NTFSAttribute.dataType, in: &stale, at: 56)
        let frame = frameFull([
            inUseRecord(number: 0),
            bad,
            torn,
            [UInt8](repeating: 0, count: 1024),
            stale,
            inUseRecord(number: 5),
        ])
        #expect(frame.failure == nil)
        #expect(frame.consumed == [0, 5])
        #expect(frame.counts == NTFSNativeMFTReader.SlotCounts(read: 6, parsed: 2, zero: 1))
        #expect(frame.pendingBytes == 0)
    }

    @Test func fullReaderNeverHydratesADeletedRecord() {
        // A deleted record's nonresident list names a cluster that has since
        // been reused and holds no list data.
        let list = nonresidentAttribute(
            type: NTFSAttribute.attributeListType,
            name: [],
            lowestVCN: 0,
            highestVCN: 0,
            allocated: 4_096,
            fileSize: 32,
            validData: 32,
            mappingPairs: [0x11, 0x01, 0x09, 0]
        )
        let deleted = frameFull([fileRecord(
            attributes: [list], sequence: 1, links: 0, flags: 0, recordNumber: 0
        )])
        #expect(deleted.failure == nil)
        #expect(deleted.reads == 0)
        #expect(deleted.consumed.isEmpty)
        #expect(deleted.counts == NTFSNativeMFTReader.SlotCounts(read: 1, parsed: 0, zero: 0))

        // The same record in use is still hydrated, and its bad list fails.
        let inUse = frameFull([fileRecord(
            attributes: [list], sequence: 1, links: 1,
            flags: NTFSFileRecordHeader.inUseFlag, recordNumber: 0
        )])
        #expect(inUse.reads == 1)
        #expect(inUse.failure == .recordParse(recordNumber: 0, error: .invalidAttributeList))
    }

    @Test func fullReaderKeepsStrictChecksForSlotsInUse() {
        var bad = inUseRecord(number: 1)
        bad[0...3] = [0x42, 0x41, 0x41, 0x44]
        var torn = inUseRecord(number: 1)
        torn[1022] ^= 0xff
        var stale = inUseRecord(number: 1)
        put32(NTFSAttribute.dataType, in: &stale, at: 56)
        for (slot, error) in [
            (bad, NTFSParseError.invalidSignature),
            (torn, .invalidUpdateSequence),
            (stale, .invalidAttribute),
        ] {
            let frame = frameFull([inUseRecord(number: 0), slot])
            #expect(frame.consumed == [0])
            #expect(frame.failure == .recordParse(recordNumber: 1, error: error))
        }
    }

    // Each stripe refills one held record buffer and the slot scratch is
    // held across chunks, so a slot must never see another slot's bytes or
    // the last chunk's result.
    @Test func framingRefillsHeldBuffersWithoutMixingSlots() throws {
        let zero = [UInt8](repeating: 0, count: 1024)
        // 70 slots, so each of the 32 stripes takes two or three; every
        // third slot keeps its fixed bytes, as a hydrating compact slot does.
        let first = (0..<70).map {
            $0 % 5 == 4 ? zero : inUseRecord(number: UInt32($0))
        }
        // A shorter chunk whose leading zero slots overlie parsed slots of
        // the first.
        let second = [zero, zero, inUseRecord(number: 72)]
        var slots: [NTFSNativeMFTReader.ParsedSlot<UInt64>] = []
        var counts = NTFSNativeMFTReader.SlotCounts()
        var consumed: [UInt64] = []
        for chunk in [first, second] {
            var pending = chunk.flatMap { $0 }
            try NTFSNativeMFTReader.frameSlots(
                &pending,
                slots: &slots,
                recordSize: 1024,
                counts: &counts,
                timings: NTFSNativeMFTReader.TimingAccumulator(
                    maximumReadSize: 65_536,
                    reusesReadBuffer: false
                ),
                parse: { number, recordBytes in
                    guard try NTFSParser.slotIsInUse(recordBytes) else { return nil }
                    try NTFSParser.applyUpdateSequenceFixupsInPlace(&recordBytes)
                    return (number, retainsBytes: number % 3 == 0)
                },
                complete: { number, parsed, fixedBytes in
                    #expect(parsed == number)
                    let expected = number % 3 == 0
                        ? try NTFSParser.applyUpdateSequenceFixups(
                            inUseRecord(number: UInt32(number))
                        )
                        : nil
                    #expect(fixedBytes == expected)
                    return number
                },
                consume: { _, record in consumed.append(record) }
            )
            #expect(pending.isEmpty)
        }
        #expect(consumed == (UInt64(0)..<70).filter { $0 % 5 != 4 } + [72])
        #expect(counts == NTFSNativeMFTReader.SlotCounts(read: 73, parsed: 57, zero: 16))
    }

    @Test func attributeNamesInsideFixedHeadersOrPayloadsAreRejected() {
        // Resident: name "ab" at 24-28, value at 32.
        let resident = residentAttribute(
            type: NTFSAttribute.dataType, value: [1, 2, 3, 4], name: Array("ab".utf16)
        )
        // Nonresident: name "ads" at 64-70, mapping pairs at 72.
        let nonresident = nonresidentAttribute(
            type: NTFSAttribute.dataType, name: Array("ads".utf16),
            lowestVCN: 0, highestVCN: 0, allocated: 4_096, fileSize: 100,
            validData: 100, mappingPairs: [0x11, 0x01, 0x05, 0]
        )
        // Sparse, with the 72-byte header: name at 72-78, pairs at 80.
        let extended = nonresidentAttribute(
            type: NTFSAttribute.dataType, name: Array("ads".utf16), flags: 0x8000,
            lowestVCN: 0, highestVCN: 0, allocated: 4_096, fileSize: 100,
            validData: 100, totalAllocated: 4_096, mappingPairs: [0x11, 0x01, 0x05, 0]
        )
        for (attribute, field, value) in [
            (resident, 10, UInt16(0)),       // name over the type field
            (resident, 10, 20),              // name straddles the header end
            (resident, 10, 30),              // name runs into the value
            (resident, 20, 24),              // value starts on the name
            (nonresident, 10, 16),           // name inside the 64-byte header
            (nonresident, 10, 68),           // name runs into the pairs
            (extended, 10, 64),              // name over the total-allocated field
        ] {
            var malformed = attribute
            put16(value, in: &malformed, at: field)
            expectBothPathsReject(malformed, .invalidAttribute)
        }
    }

    /// Mapping pairs start after the form's fixed header: a first sparse
    /// extent's pairs may not overlap its 64-72 total-allocated field, while a
    /// later extent's 64-byte header still allows pairs at 64.
    @Test func mappingPairsInsideTheExtendedHeaderAreRejected() throws {
        // Total-allocated bytes that also decode as one run: 1 cluster at LCN 5.
        var overlapping = nonresidentAttribute(
            type: NTFSAttribute.dataType, name: [], flags: 0x8000,
            lowestVCN: 0, highestVCN: 0, allocated: 4_096, fileSize: 100,
            validData: 100, totalAllocated: 0x0005_0111, mappingPairs: [0x11, 0x01, 0x05, 0]
        )
        #expect(overlapping[32] == 72)
        put16(64, in: &overlapping, at: 32)
        expectBothPathsReject(overlapping, .invalidAttribute)

        let laterExtent = nonresidentAttribute(
            type: NTFSAttribute.dataType, name: [], flags: 0x8000,
            lowestVCN: 16, highestVCN: 16, allocated: 0, fileSize: 0,
            validData: 0, mappingPairs: [0x11, 0x01, 0x05, 0]
        )
        #expect(laterExtent[32] == 64)
        let bytes = fileRecord(
            attributes: [laterExtent], sequence: 1, links: 0, flags: 1
        )
        let full = try NTFSParser.parseFileRecord(bytes)
        guard case let .nonresident(nonresident) = full.attributes[0].form else {
            Issue.record("Expected nonresident data")
            return
        }
        #expect(nonresident.runs == [
            NTFSDataRun(startingVCN: 16, clusterCount: 1, startingLCN: 5),
        ])
        var compactBytes = bytes
        #expect(try NTFSParser.parseCompactFileRecord(
            &compactBytes, recordNumber: 0
        ).record != nil)
    }

    @Test func attributeListNamesInsideTheFixedEntryAreRejected() {
        for nameOffset: UInt8 in [0, 24] {
            let entry = listEntry(nameOffset: nameOffset)
            #expect(throws: NTFSParseError.invalidAttributeList) {
                try NTFSParser.parseAttributeListValue(entry)
            }
            expectBothPathsReject(
                residentAttribute(type: NTFSAttribute.attributeListType, value: entry),
                .invalidAttributeList
            )
        }
    }

    @Test func validAndAbsentNamesStillParse() throws {
        var unnamed = residentAttribute(type: NTFSAttribute.dataType, value: [1, 2])
        put16(0xffff, in: &unnamed, at: 10) // undefined offset of an absent name
        var unnamedEntry = listEntry(nameOffset: 0)
        unnamedEntry[6] = 0
        let attributes = [
            residentAttribute(
                type: NTFSAttribute.dataType, value: [1, 2, 3, 4], name: Array("ab".utf16)
            ),
            nonresidentAttribute(
                type: NTFSAttribute.dataType, name: Array("ads".utf16),
                lowestVCN: 0, highestVCN: 0, allocated: 4_096, fileSize: 100,
                validData: 100, mappingPairs: [0x11, 0x01, 0x05, 0]
            ),
            nonresidentAttribute(
                type: NTFSAttribute.dataType, name: Array("sp".utf16), flags: 0x8000,
                lowestVCN: 0, highestVCN: 0, allocated: 4_096, fileSize: 100,
                validData: 100, totalAllocated: 4_096, mappingPairs: [0x11, 0x01, 0x05, 0]
            ),
            unnamed,
            residentAttribute(
                type: NTFSAttribute.attributeListType,
                value: listEntry(nameOffset: 26) + unnamedEntry
            ),
        ]
        let expectedNames = [Array("ab".utf16), Array("ads".utf16), Array("sp".utf16), [], []]
        let expectedEntryNames = [Array("s".utf16), []]
        let bytes = fileRecord(
            attributes: attributes, sequence: 1, links: 1,
            flags: NTFSFileRecordHeader.inUseFlag
        )
        let full = try NTFSParser.parseFileRecord(bytes)
        #expect(full.attributes.map(\.name) == expectedNames)
        #expect(full.attributeListEntries.map(\.name) == expectedEntryNames)
        var compactBytes = bytes
        let compact = try #require(
            try NTFSParser.parseCompactFileRecord(&compactBytes, recordNumber: 0).record
        )
        #expect(compact.attributes.map(\.name) == expectedNames)
        #expect(compact.attributeListEntries.map(\.name) == expectedEntryNames)
    }

    @Test func emptyNonresidentAttributeHasNoDataRuns() throws {
        let data = nonresidentAttribute(
            type: NTFSAttribute.dataType,
            name: [],
            lowestVCN: 0,
            highestVCN: UInt64.max,
            allocated: 0,
            fileSize: 0,
            validData: 0,
            mappingPairs: [0]
        )
        let record = try NTFSParser.parseFileRecord(
            fileRecord(attributes: [data], sequence: 1, links: 1, flags: 1)
        )
        guard case let .nonresident(value) = record.attributes[0].form else {
            Issue.record("expected nonresident data")
            return
        }
        #expect(value.runs.isEmpty)
        #expect(value.fileSize == 0)
    }

    @Test func malformedBoundsAndMissingTerminatorAreRejected() {
        var invalidLength = fileRecord(
            attributes: [residentAttribute(type: NTFSAttribute.dataType, value: [1])],
            sequence: 1,
            links: 1,
            flags: 1
        )
        put32(0, in: &invalidLength, at: 60)
        #expect(throws: NTFSParseError.invalidAttribute) {
            try NTFSParser.parseFileRecord(invalidLength)
        }

        var noEnd = fileRecord(attributes: [], sequence: 1, links: 1, flags: 1)
        put32(60, in: &noEnd, at: 24)
        put32(NTFSAttribute.dataType, in: &noEnd, at: 56)
        #expect(throws: NTFSParseError.invalidAttribute) {
            try NTFSParser.parseFileRecord(noEnd)
        }
    }

    private struct FullFrame {
        var counts: NTFSNativeMFTReader.SlotCounts
        var consumed: [UInt64]
        var reads: Int
        var pendingBytes: Int
        var failure: NTFSNativeMFTReadError?
    }

    /// Frames `slots` as one chunk of the full reader's volume read, with
    /// its slot parse and completion; every cluster read returns 0xff bytes.
    private func frameFull(_ slots: [[UInt8]]) -> FullFrame {
        var pending = slots.flatMap { $0 }
        var scratch: [NTFSNativeMFTReader.ParsedSlot<NTFSFileRecord>] = []
        var counts = NTFSNativeMFTReader.SlotCounts()
        var consumed: [UInt64] = []
        var reads = 0
        var failure: NTFSNativeMFTReadError?
        do {
            try NTFSNativeMFTReader.frameSlots(
                &pending,
                slots: &scratch,
                recordSize: 1024,
                counts: &counts,
                timings: NTFSNativeMFTReader.TimingAccumulator(
                    maximumReadSize: 65_536,
                    reusesReadBuffer: false
                ),
                parse: { number, recordBytes in
                    try NTFSNativeMFTReader.parseFullSlot(number, &recordBytes)
                },
                complete: { number, record, _ in
                    try NTFSNativeMFTReader.completeFullRecord(
                        number,
                        record,
                        bytesPerCluster: 4_096,
                        maximumReadSize: 65_536,
                        readPhysical: { request in
                            reads += 1
                            return [UInt8](repeating: 0xff, count: request.byteCount)
                        }
                    )
                },
                consume: { number, _ in consumed.append(number) }
            )
        } catch let error as NTFSNativeMFTReadError {
            failure = error
        } catch {
            Issue.record("unexpected error \(error)")
        }
        return FullFrame(
            counts: counts,
            consumed: consumed,
            reads: reads,
            pendingBytes: pending.count,
            failure: failure
        )
    }

    private func inUseRecord(number: UInt32) -> [UInt8] {
        fileRecord(
            attributes: [], sequence: 1, links: 1,
            flags: NTFSFileRecordHeader.inUseFlag, recordNumber: number
        )
    }

    /// One 32-byte `$DATA` entry with a one-unit name ("s", written only
    /// past the 26-byte fixed part) at `nameOffset`.
    private func listEntry(nameOffset: UInt8) -> [UInt8] {
        var entry = [UInt8](repeating: 0, count: 32)
        put32(NTFSAttribute.dataType, in: &entry, at: 0)
        put16(32, in: &entry, at: 4)
        entry[6] = 1
        entry[7] = nameOffset
        put64(0x0001_0000_0000_0005, in: &entry, at: 16)
        put16(3, in: &entry, at: 24)
        if nameOffset >= 26 { putUTF16(Array("s".utf16), in: &entry, at: Int(nameOffset)) }
        return entry
    }

    private func expectBothPathsReject(_ attribute: [UInt8], _ error: NTFSParseError) {
        let bytes = fileRecord(
            attributes: [attribute], sequence: 1, links: 1,
            flags: NTFSFileRecordHeader.inUseFlag
        )
        #expect(throws: error) { try NTFSParser.parseFileRecord(bytes) }
        var compactBytes = bytes
        #expect(throws: error) {
            try NTFSParser.parseCompactFileRecord(&compactBytes, recordNumber: 0)
        }
    }

    private func fileRecord(
        attributes: [[UInt8]],
        sequence: UInt16,
        links: UInt16,
        flags: UInt16,
        recordNumber: UInt32 = 0,
        legacyHeader: Bool = false
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 1024)
        bytes[0...3] = [0x46, 0x49, 0x4c, 0x45]
        let arrayOffset = legacyHeader ? 42 : 48
        put16(UInt16(arrayOffset), in: &bytes, at: 4)
        put16(3, in: &bytes, at: 6)
        put16(sequence, in: &bytes, at: 16)
        put16(links, in: &bytes, at: 18)
        put16(56, in: &bytes, at: 20)
        put16(flags, in: &bytes, at: 22)
        put32(1024, in: &bytes, at: 28)
        if !legacyHeader { put32(recordNumber, in: &bytes, at: 44) }

        var cursor = 56
        for attribute in attributes {
            bytes.replaceSubrange(cursor..<(cursor + attribute.count), with: attribute)
            cursor += attribute.count
        }
        put32(0xffff_ffff, in: &bytes, at: cursor)
        cursor += 4
        put32(UInt32(cursor), in: &bytes, at: 24)

        let updateSequence: UInt16 = 0xcccc
        put16(updateSequence, in: &bytes, at: arrayOffset)
        put16(0xaaaa, in: &bytes, at: arrayOffset + 2)
        put16(0xbbbb, in: &bytes, at: arrayOffset + 4)
        put16(updateSequence, in: &bytes, at: 510)
        put16(updateSequence, in: &bytes, at: 1022)
        return bytes
    }

    private func residentAttribute(
        type: UInt32,
        value: [UInt8],
        name: [UInt16] = []
    ) -> [UInt8] {
        let nameBytes = name.count * 2
        let valueOffset = aligned(24 + nameBytes)
        let length = aligned(valueOffset + value.count)
        var bytes = [UInt8](repeating: 0, count: length)
        put32(type, in: &bytes, at: 0)
        put32(UInt32(length), in: &bytes, at: 4)
        bytes[8] = 0
        bytes[9] = UInt8(name.count)
        put16(name.isEmpty ? 0 : 24, in: &bytes, at: 10)
        put32(UInt32(value.count), in: &bytes, at: 16)
        put16(UInt16(valueOffset), in: &bytes, at: 20)
        putUTF16(name, in: &bytes, at: 24)
        bytes.replaceSubrange(valueOffset..<(valueOffset + value.count), with: value)
        return bytes
    }

    private func nonresidentAttribute(
        type: UInt32,
        name: [UInt16],
        flags: UInt16 = 0,
        lowestVCN: UInt64,
        highestVCN: UInt64,
        allocated: UInt64,
        fileSize: UInt64,
        validData: UInt64,
        totalAllocated: UInt64? = nil,
        mappingPairs: [UInt8]
    ) -> [UInt8] {
        // As NTFS lays it out: only a first extent carries the total-allocated field.
        let extendedHeader = flags & 0x80ff != 0 && lowestVCN == 0
        let headerSize = extendedHeader ? 72 : 64
        let pairsOffset = aligned(headerSize + name.count * 2)
        let length = aligned(pairsOffset + mappingPairs.count)
        var bytes = [UInt8](repeating: 0, count: length)
        put32(type, in: &bytes, at: 0)
        put32(UInt32(length), in: &bytes, at: 4)
        bytes[8] = 1
        bytes[9] = UInt8(name.count)
        put16(name.isEmpty ? 0 : UInt16(headerSize), in: &bytes, at: 10)
        put16(flags, in: &bytes, at: 12)
        put64(lowestVCN, in: &bytes, at: 16)
        put64(highestVCN, in: &bytes, at: 24)
        put16(UInt16(pairsOffset), in: &bytes, at: 32)
        put64(allocated, in: &bytes, at: 40)
        put64(fileSize, in: &bytes, at: 48)
        put64(validData, in: &bytes, at: 56)
        if extendedHeader {
            put64(totalAllocated ?? allocated, in: &bytes, at: 64)
        }
        putUTF16(name, in: &bytes, at: headerSize)
        bytes.replaceSubrange(
            pairsOffset..<(pairsOffset + mappingPairs.count),
            with: mappingPairs
        )
        return bytes
    }

    private func fileNameValue(
        parent: UInt64,
        namespace: UInt8,
        name: [UInt16]
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 66 + name.count * 2)
        put64(parent, in: &bytes, at: 0)
        bytes[64] = UInt8(name.count)
        bytes[65] = namespace
        putUTF16(name, in: &bytes, at: 66)
        return bytes
    }

    private func aligned(_ value: Int) -> Int {
        (value + 7) & ~7
    }

    private func putUTF16(_ value: [UInt16], in bytes: inout [UInt8], at offset: Int) {
        for (index, unit) in value.enumerated() {
            put16(unit, in: &bytes, at: offset + index * 2)
        }
    }

    private func put16(_ value: UInt16, in bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    private func put32(_ value: UInt32, in bytes: inout [UInt8], at offset: Int) {
        for index in 0..<4 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(index * 8))
        }
    }

    private func put64(_ value: UInt64, in bytes: inout [UInt8], at offset: Int) {
        for index in 0..<8 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt64(index * 8))
        }
    }
}
