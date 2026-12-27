import Testing
@testable import DiskitWindowsMFT

@Suite("NTFS native inventory buffers")
struct NTFSInventoryTests {
    @Test func driveRootIsStrictAndNormalized() throws {
        let location = try NTFSVolumeLocation(driveRoot: "c:")
        #expect(location.driveRoot == "C:\\")
        #expect(location.devicePath == "\\\\.\\C:")
        #expect(throws: NTFSInventoryError.invalidDriveRoot) {
            try NTFSVolumeLocation(driveRoot: "C:\\folder")
        }
        #expect(throws: NTFSInventoryError.invalidDriveRoot) {
            try NTFSVolumeLocation(driveRoot: "\\\\server\\share")
        }
    }

    @Test func volumeGeometryIncludesVersionAndMFTPlacement() throws {
        let bytes = volumeData()
        let geometry = try NTFSInventoryParser.parseVolumeData(
            bytes,
            bytesReturned: bytes.count
        )
        #expect(geometry.volumeSerialNumber == 0xfedc_ba98_7654_3210)
        #expect(geometry.numberOfSectors == 100_000)
        #expect(geometry.totalClusters == 12_500)
        #expect(geometry.freeClusters == 1_000)
        #expect(geometry.bytesPerSector == 512)
        #expect(geometry.bytesPerCluster == 4_096)
        #expect(geometry.bytesPerFileRecord == 1_024)
        #expect(geometry.mftValidDataLength == 10_240)
        #expect(geometry.mftStartLCN == 64)
        #expect(geometry.mftMirrorStartLCN == 128)
        #expect(geometry.majorVersion == 3)
        #expect(geometry.minorVersion == 1)
        #expect(geometry.isSupportedVersion)
    }

    @Test func invalidGeometryIsRejected() {
        var negative = volumeData()
        put64(UInt64.max, in: &negative, at: 16)
        #expect(throws: NTFSInventoryError.invalidGeometry) {
            try NTFSInventoryParser.parseVolumeData(
                negative,
                bytesReturned: negative.count
            )
        }

        var badCluster = volumeData()
        put32(1_000, in: &badCluster, at: 44)
        #expect(throws: NTFSInventoryError.invalidGeometry) {
            try NTFSInventoryParser.parseVolumeData(
                badCluster,
                bytesReturned: badCluster.count
            )
        }
    }

    @Test func usnEnumerationParsesCheckedVariableRecords() throws {
        let first = usnRecord(
            reference: 0x0007_0000_0000_002a,
            parent: 0x0003_0000_0000_0005,
            usn: 17,
            reason: 0x20,
            attributes: 0x20,
            name: Array("alpha".utf16)
        )
        let second = usnRecord(
            reference: 0x0008_0000_0000_002b,
            parent: 0x0003_0000_0000_0005,
            usn: 18,
            reason: 0x8000_0000,
            attributes: 0x10,
            name: Array("β".utf16)
        )
        var bytes = [UInt8](repeating: 0, count: 8)
        put64(99, in: &bytes, at: 0)
        bytes += first
        bytes += second

        let page = try NTFSInventoryParser.parseUSNEnumeration(
            bytes,
            bytesReturned: bytes.count
        )
        #expect(page.nextFileReferenceNumber == 99)
        #expect(page.records.count == 2)
        #expect(page.records[0].fileReference.recordNumber == 42)
        #expect(page.records[0].fileReference.sequenceNumber == 7)
        #expect(page.records[0].name == Array("alpha".utf16))
        #expect(page.records[1].name == Array("β".utf16))
        #expect(page.records[1].reason == 0x8000_0000)
    }

    @Test func usnEnumerationRejectsUnsupportedAndMalformedRecords() {
        var unsupported = [UInt8](repeating: 0, count: 8)
        put64(1, in: &unsupported, at: 0)
        var record = usnRecord(
            reference: 1,
            parent: 0,
            usn: 1,
            reason: 0,
            attributes: 0,
            name: []
        )
        put16(3, in: &record, at: 4)
        unsupported += record
        #expect(throws: NTFSInventoryError.unsupportedUSNVersion(major: 3, minor: 0)) {
            try NTFSInventoryParser.parseUSNEnumeration(
                unsupported,
                bytesReturned: unsupported.count
            )
        }

        var malformed = unsupported
        put16(2, in: &malformed, at: 8 + 4)
        put32(61, in: &malformed, at: 8)
        #expect(throws: NTFSInventoryError.invalidUSNBuffer) {
            try NTFSInventoryParser.parseUSNEnumeration(
                malformed,
                bytesReturned: malformed.count
            )
        }
    }

    @Test func sampledFileRecordResponseIsValidatedAndParsed() throws {
        let record = emptyFileRecord(recordNumber: 42)
        var output = [UInt8](repeating: 0, count: 12)
        put64(42, in: &output, at: 0)
        put32(UInt32(record.count), in: &output, at: 8)
        output += record
        let sample = try NTFSInventoryParser.parseFileRecordOutput(
            output,
            bytesReturned: output.count,
            requestedRecordNumber: 42,
            expectedRecordSize: 1_024
        )
        #expect(sample.returnedRecordNumber == 42)
        #expect(sample.record.header.recordNumber == 42)

        #expect(throws: NTFSInventoryError.recordMismatch(requested: 41, returned: 42)) {
            try NTFSInventoryParser.parseFileRecordOutput(
                output,
                bytesReturned: output.count,
                requestedRecordNumber: 41,
                expectedRecordSize: 1_024
            )
        }
    }

    private func volumeData() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 104)
        put64(0xfedc_ba98_7654_3210, in: &bytes, at: 0)
        put64(100_000, in: &bytes, at: 8)
        put64(12_500, in: &bytes, at: 16)
        put64(1_000, in: &bytes, at: 24)
        put32(512, in: &bytes, at: 40)
        put32(4_096, in: &bytes, at: 44)
        put32(1_024, in: &bytes, at: 48)
        put32(0, in: &bytes, at: 52)
        put64(10_240, in: &bytes, at: 56)
        put64(64, in: &bytes, at: 64)
        put64(128, in: &bytes, at: 72)
        put32(8, in: &bytes, at: 96)
        put16(3, in: &bytes, at: 100)
        put16(1, in: &bytes, at: 102)
        return bytes
    }

    private func usnRecord(
        reference: UInt64,
        parent: UInt64,
        usn: Int64,
        reason: UInt32,
        attributes: UInt32,
        name: [UInt16]
    ) -> [UInt8] {
        let length = aligned(60 + name.count * 2)
        var bytes = [UInt8](repeating: 0, count: length)
        put32(UInt32(length), in: &bytes, at: 0)
        put16(2, in: &bytes, at: 4)
        put64(reference, in: &bytes, at: 8)
        put64(parent, in: &bytes, at: 16)
        put64(UInt64(bitPattern: usn), in: &bytes, at: 24)
        put32(reason, in: &bytes, at: 40)
        put32(attributes, in: &bytes, at: 52)
        put16(UInt16(name.count * 2), in: &bytes, at: 56)
        put16(60, in: &bytes, at: 58)
        putUTF16(name, in: &bytes, at: 60)
        return bytes
    }

    private func emptyFileRecord(recordNumber: UInt32) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 1_024)
        bytes[0...3] = [0x46, 0x49, 0x4c, 0x45]
        put16(48, in: &bytes, at: 4)
        put16(3, in: &bytes, at: 6)
        put16(1, in: &bytes, at: 16)
        put16(1, in: &bytes, at: 18)
        put16(56, in: &bytes, at: 20)
        put16(1, in: &bytes, at: 22)
        put32(60, in: &bytes, at: 24)
        put32(1_024, in: &bytes, at: 28)
        put32(recordNumber, in: &bytes, at: 44)
        put32(0xffff_ffff, in: &bytes, at: 56)
        put16(0xcccc, in: &bytes, at: 48)
        put16(0xaaaa, in: &bytes, at: 50)
        put16(0xbbbb, in: &bytes, at: 52)
        put16(0xcccc, in: &bytes, at: 510)
        put16(0xcccc, in: &bytes, at: 1022)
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
