import DiskitScanner
import Testing
import WinSDK
@testable import DiskitWindowsAdapter

@Suite("Windows owned primitives")
struct WindowsPrimitivesTests {
    @Test func rawUTF16PreservesComparisonBytesAndRepairsDisplay() throws {
        let raw: [UInt8] = [0x41, 0, 0x00, 0xd8, 0x20, 0x00]
        let component = try WindowsRawComponent(utf16LE: raw)
        #expect(component.utf16LE == raw)
        #expect(component.displayName == "A\u{fffd} ")
        #expect(throws: WindowsAdapterInvariant.invalidNameComponent) {
            try WindowsRawComponent(utf16LE: [0x2e, 0])
        }
        #expect(throws: WindowsAdapterInvariant.invalidNameLength) {
            try WindowsRawComponent(utf16LE: [0x41])
        }
    }

    @Test func fullIdentityPackingIsLossless() {
        let identity = WindowsFileIdentity(
            volumeSerialNumber: 0xfedc_ba98_7654_3210,
            fileIDHigh: 0x8877_6655_4433_2211,
            fileIDLow: 0x0123_4567_89ab_cdef
        )
        #expect(identity.storageKey.scope.high == identity.volumeSerialNumber)
        #expect(identity.storageKey.scope.low == identity.fileIDHigh)
        #expect(identity.storageKey.object == identity.fileIDLow)
        #expect(identity.inspectionIdentity.high == identity.fileIDHigh)
        #expect(identity.inspectionIdentity.low == identity.fileIDLow)
    }

    @Test func ntfsIdentityDecodePreservesAll128Bits() throws {
        let identifier: [UInt8] = [
            0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01,
            0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
        ]
        let identity = try WindowsFileIdentity.ntfs(
            volumeSerialNumber: 0xfedc_ba98_7654_3210,
            identifier: identifier
        )
        #expect(identity.volumeSerialNumber == 0xfedc_ba98_7654_3210)
        #expect(identity.fileIDHigh == 0x8877_6655_4433_2211)
        #expect(identity.fileIDLow == 0x0123_4567_89ab_cdef)
        #expect(throws: WindowsAdapterInvariant.invalidFileIdentity) {
            try WindowsFileIdentity.ntfs(
                volumeSerialNumber: 1,
                identifier: Array(identifier.dropLast())
            )
        }
    }

    @Test func legacyIdentityDecodePreservesFATFamilyFileIndex() {
        let identity = WindowsFileIdentity.legacy(
            volumeSerialNumber: 0xfedc_ba98,
            fileIndexHigh: 0x8877_6655,
            fileIndexLow: 0x4433_2211
        )
        #expect(identity.volumeSerialNumber == 0xfedc_ba98)
        #expect(identity.fileIDHigh == 0)
        #expect(identity.fileIDLow == 0x8877_6655_4433_2211)
    }

    @Test func directoryParserReadsMultipleCheckedRecords() throws {
        var first = directoryRecord(next: 96, name: [0x61, 0], logical: 7, allocation: 8,
                                    attributes: 0x20, tag: 0, low: 1, high: 2)
        first += [UInt8](repeating: 0, count: 96 - first.count)
        let second = directoryRecord(next: 0, name: [0x62, 0], logical: 9, allocation: 16,
                                     attributes: 0x10, tag: 0xa000_000c, low: 3, high: 4)
        let records = try WindowsBufferParser.directoryRecords(first + second)
        #expect(records.map(\.name.displayName) == ["a", "b"])
        #expect(records[1].allocationSize == 16)
        #expect(records[1].fileIDHigh == 4)
        #expect(records[1].fileIDLow == 3)
    }

    @Test func legacyDirectoryParserReadsExFATIdentityAndAllocation() throws {
        let firstName: [UInt8] = [0x41, 0]
        let secondName: [UInt8] = [0x42, 0]
        let first = legacyDirectoryRecord(
            next: 112,
            name: firstName,
            logical: 17,
            allocation: 131_072,
            attributes: 0x20,
            id: 0x1122_3344_5566_7788,
            paddedSize: 112
        )
        let second = legacyDirectoryRecord(
            next: 0,
            name: secondName,
            logical: 3,
            allocation: 131_072,
            attributes: 0x20,
            id: 0x8877_6655_4433_2211,
            paddedSize: 106
        )
        let records = try WindowsBufferParser.legacyDirectoryRecords(first + second)
        #expect(records.count == 2)
        #expect(records[0].name.displayName == "A")
        #expect(records[0].allocationSize == 131_072)
        #expect(records[0].reparseTag == 0)
        #expect(records[0].fileIDHigh == 0)
        #expect(records[0].fileIDLow == 0x1122_3344_5566_7788)
        #expect(records[1].name.displayName == "B")
        #expect(records[1].fileIDLow == 0x8877_6655_4433_2211)
    }

    @Test func legacyDirectoryParserReadsAShareLinksReparseTag() throws {
        // A share lists a reparse point's tag in EaSize; without
        // the reparse attribute that field is not a tag.
        var link = legacyDirectoryRecord(next: 112, name: [0x4c, 0], logical: 0, allocation: 0,
                                         attributes: 0x410, id: 1, paddedSize: 112)
        put32(0xa000_000c, in: &link, at: 64)
        var plain = legacyDirectoryRecord(next: 0, name: [0x50, 0], logical: 1, allocation: 1,
                                          attributes: 0x20, id: 2, paddedSize: 106)
        put32(0x40, in: &plain, at: 64)
        let records = try WindowsBufferParser.legacyDirectoryRecords(link + plain)
        #expect(records.map(\.reparseTag) == [0xa000_000c, 0])
        #expect(WindowsEntryClassifier.reparseKind(attributes: records[0].attributes, tag: records[0].reparseTag)
            == .symbolicLink)
    }

    @Test func directoryParserRejectsMalformedBuffers() {
        #expect(throws: WindowsAdapterInvariant.truncatedRecord) {
            try WindowsBufferParser.directoryRecords([0])
        }
        var odd = directoryRecord(next: 0, name: [0x61, 0], logical: 0, allocation: 0,
                                  attributes: 0, tag: 0, low: 0, high: 0)
        put32(3, in: &odd, at: 60)
        #expect(throws: WindowsAdapterInvariant.invalidNameLength) {
            try WindowsBufferParser.directoryRecords(odd)
        }
        var backward = odd
        put32(8, in: &backward, at: 60)
        put32(8, in: &backward, at: 0)
        #expect(throws: WindowsAdapterInvariant.invalidNextOffset) {
            try WindowsBufferParser.directoryRecords(backward)
        }
    }

    @Test func anUnrepresentableNameSkipsOnlyItsOwnRecord() throws {
        // "a", then "b\c", "d/e" and an embedded NUL, then "f": only the
        // invalid names are left out, and each is counted.
        let names: [[UInt8]] = [
            [0x61, 0],
            [0x62, 0, 0x5c, 0, 0x63, 0],
            [0x64, 0, 0x2f, 0, 0x65, 0],
            [0x67, 0, 0, 0, 0x68, 0],
            [0x66, 0],
        ]
        var buffer: [UInt8] = []
        for (index, name) in names.enumerated() {
            let size = (88 + name.count + 7) / 8 * 8
            let last = index == names.count - 1
            var record = directoryRecord(next: last ? 0 : UInt32(size), name: name, logical: 1, allocation: 8,
                                         attributes: 0x20, tag: 0, low: UInt64(index + 1), high: 0)
            if !last { record += [UInt8](repeating: 0, count: size - record.count) }
            buffer += record
        }
        // Each buffer's records are appended to the caller's array.
        var records: [WindowsDirectoryRecord] = []
        let batch = try WindowsBufferParser.directoryRecordBatch(buffer, into: &records)
        #expect(records.map(\.name.displayName) == ["a", "f"])
        #expect(batch.rejectedNames == 3)
        #expect(batch.parsedBytes == buffer.count)

        let legacy = legacyDirectoryRecord(next: 0, name: [0x78, 0, 0x5c, 0], logical: 1, allocation: 8,
                                           attributes: 0x20, id: 9, paddedSize: 112)
        let legacyBatch = try WindowsBufferParser.legacyDirectoryRecordBatch(legacy, into: &records)
        #expect(records.map(\.name.displayName) == ["a", "f"])
        #expect(legacyBatch.rejectedNames == 1)
        _ = try WindowsBufferParser.directoryRecordBatch(buffer, into: &records)
        #expect(records.map(\.name.displayName) == ["a", "f", "a", "f"])
    }

    @Test func linksAreFollowedOnlyToLocalTargets() {
        func reparse(tag: UInt32, substitute: String, relative: Bool = false) -> [UInt8] {
            let name = Array(substitute.utf16).flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }
            let symlink = tag == 0xA000_000C
            let header = symlink ? 20 : 16
            var bytes = [UInt8](repeating: 0, count: header + name.count + 2)
            put32(tag, in: &bytes, at: 0)
            put32(UInt32(name.count), in: &bytes, at: 10)
            if symlink { put32(relative ? 1 : 0, in: &bytes, at: 16) }
            bytes.replaceSubrange(header ..< header + name.count, with: name)
            return bytes
        }
        let symlink: UInt32 = 0xA000_000C
        let mount: UInt32 = 0xA000_0003
        #expect(WindowsReparseTarget.permitsFollow(reparse(tag: symlink, substitute: #"\??\C:\Data"#)))
        #expect(WindowsReparseTarget.permitsFollow(reparse(tag: symlink, substitute: #"\??\d:"#)))
        #expect(WindowsReparseTarget.permitsFollow(reparse(tag: mount, substitute: #"\??\Volume{0b1d}\"#)))
        #expect(WindowsReparseTarget.permitsFollow(reparse(tag: symlink, substitute: #"..\sibling"#, relative: true)))
        #expect(WindowsReparseTarget.permitsFollow(reparse(tag: symlink, substitute: #"\rooted"#, relative: true)))
        // A server, a device or anything else is never opened.
        #expect(!WindowsReparseTarget.permitsFollow(reparse(tag: symlink, substitute: #"\??\UNC\host\share"#)))
        #expect(!WindowsReparseTarget.permitsFollow(reparse(tag: symlink, substitute: #"\\host\share"#, relative: true)))
        #expect(!WindowsReparseTarget.permitsFollow(reparse(tag: symlink, substitute: #"\??\GLOBALROOT\Device\Mup\host"#)))
        #expect(!WindowsReparseTarget.permitsFollow(reparse(tag: symlink, substitute: #"\Device\HarddiskVolume2\x"#)))
        #expect(!WindowsReparseTarget.permitsFollow(reparse(tag: 0x9000_001A, substitute: #"\??\C:\x"#)))
        #expect(!WindowsReparseTarget.permitsFollow([1, 2, 3]))
        var overlong = reparse(tag: symlink, substitute: #"\??\C:\x"#)
        put32(4_096, in: &overlong, at: 10)
        #expect(!WindowsReparseTarget.permitsFollow(overlong))

        // The target each hop of a follow resolves, so a drive
        // letter's volume is checked and a relative link starts from the
        // right folder.
        func units(_ names: String...) -> [[UInt16]] { names.map { Array($0.utf16) } }
        let c = UInt16(UInt8(ascii: "C"))
        #expect(WindowsReparseTarget.target(reparse(tag: mount, substitute: #"\??\C:\Data\.\x\..\y\"#))
            == .drive(letter: c, components: units("Data", "y")))
        #expect(WindowsReparseTarget.target(reparse(tag: symlink, substitute: #"\??\d:"#))
            == .drive(letter: UInt16(UInt8(ascii: "d")), components: []))
        #expect(WindowsReparseTarget.target(reparse(tag: mount, substitute: #"\??\Volume{0b1d}\a"#))
            == .volume(name: Array("Volume{0b1d}".utf16), components: units("a")))
        #expect(WindowsReparseTarget.target(reparse(tag: symlink, substitute: "b", relative: true))
            == .relative(rooted: false, up: 0, components: units("b")))
        #expect(WindowsReparseTarget.target(reparse(tag: symlink, substitute: #"..\..\sibling\x"#, relative: true))
            == .relative(rooted: false, up: 2, components: units("sibling", "x")))
        #expect(WindowsReparseTarget.target(reparse(tag: symlink, substitute: #"\rooted\..\x"#, relative: true))
            == .relative(rooted: true, up: 0, components: units("x")))
        #expect(WindowsReparseTarget.target(reparse(tag: symlink, substitute: #"\??\UNC\host\share"#)) == nil)
    }

    @Test func storedNamesThatCouldEscapeTheirParentAreRejected() {
        // Inspection revalidates every stored component, from either route,
        // through this initializer before anything is opened.
        for units: [UInt16] in [[0x2e], [0x2e, 0x2e], [0x61, 0x5c, 0x62], [0x61, 0x2f, 0x62], [0x61, 0, 0x62], []] {
            let bytes = units.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }
            #expect(throws: WindowsAdapterInvariant.invalidNameComponent) {
                try WindowsRawComponent(utf16LE: bytes)
            }
        }
        #expect((try? WindowsRawComponent(utf16LE: [0x2e, 0, 0x2e, 0, 0x2e, 0])) != nil)
    }

    @Test func onlyNamesThatRoundTripBecomeWin32PathComponents() throws {
        func component(_ units: [UInt16]) throws -> WindowsRawComponent {
            try WindowsRawComponent(utf16LE: units.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
        }
        #expect(try component(Array("report.txt".utf16)).win32PathComponent == "report.txt")
        #expect(try component(Array("שלום עולם".utf16)).win32PathComponent == "שלום עולם")
        #expect(try component(Array("COM10".utf16)).win32PathComponent == "COM10")
        #expect(try component(Array("console.log".utf16)).win32PathComponent == "console.log")
        // Lossy display, stripped by Win32, or a device.
        #expect(try component([0x61, 0xD800, 0x62]).win32PathComponent == nil)
        #expect(try component(Array("trailing.".utf16)).win32PathComponent == nil)
        #expect(try component(Array("trailing ".utf16)).win32PathComponent == nil)
        #expect(try component(Array("CON".utf16)).win32PathComponent == nil)
        #expect(try component(Array("nul.txt".utf16)).win32PathComponent == nil)
        #expect(try component(Array("com1 .log".utf16)).win32PathComponent == nil)
        #expect(try component(Array("LPT9".utf16)).win32PathComponent == nil)
        #expect(try component(Array("what?".utf16)).win32PathComponent == nil)
        #expect(try component(Array("tab\tname".utf16)).win32PathComponent == nil)
    }

    @Test func streamAllocationSumsEveryStreamAndChecksValues() throws {
        var first = streamRecord(next: 32, allocation: 4, name: [0x3a, 0])
        first += [UInt8](repeating: 0, count: 32 - first.count)
        let second = streamRecord(next: 0, allocation: 12, name: [0x3a, 0, 0x78, 0])
        #expect(try WindowsBufferParser.streamAllocation(first + second, fallback: 99) == 16)
        #expect(try WindowsBufferParser.streamAllocation([], fallback: 99) == 99)
        let negative = streamRecord(next: 0, allocation: -1, name: [])
        #expect(throws: WindowsAdapterInvariant.negativeSize) {
            try WindowsBufferParser.streamAllocation(negative, fallback: 0)
        }
        var overflow = streamRecord(next: 24, allocation: Int64.max, name: [])
        overflow += streamRecord(next: 24, allocation: Int64.max, name: [])
        overflow += streamRecord(next: 0, allocation: 2, name: [])
        #expect(throws: WindowsAdapterInvariant.arithmeticOverflow) {
            try WindowsBufferParser.streamAllocation(overflow, fallback: 0)
        }
    }

    @Test func streamAllocationRetainsNamedAndSparseStreamSemantics() throws {
        var unnamed = streamRecord(
            next: 40,
            allocation: 4_096,
            name: Array("::$DATA".utf16).flatMap {
                [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
            }
        )
        unnamed += [UInt8](repeating: 0, count: 40 - unnamed.count)
        var namedSparse = streamRecord(
            next: 56,
            allocation: 0,
            name: Array(":sparse:$DATA".utf16).flatMap {
                [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
            }
        )
        namedSparse += [UInt8](repeating: 0, count: 56 - namedSparse.count)
        let namedCompressed = streamRecord(
            next: 0,
            allocation: 8_192,
            name: Array(":compressed:$DATA".utf16).flatMap {
                [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
            }
        )
        #expect(
            try WindowsBufferParser.streamAllocation(
                unnamed + namedSparse + namedCompressed,
                fallback: 999_999
            ) == 12_288
        )
    }

    @Test func namedStreamsKeepEachNamedStreamAndItsSize() throws {
        func utf16(_ text: String) -> [UInt8] {
            Array(text.utf16).flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
        }
        var unnamed = streamRecord(next: 40, allocation: 4_096, name: utf16("::$DATA"), size: 10)
        unnamed += [UInt8](repeating: 0, count: 40 - unnamed.count)
        let named = streamRecord(next: 0, allocation: 0, name: utf16(":note:$DATA"), size: 5)
        #expect(try WindowsBufferParser.namedStreams(unnamed + named)
            == [WindowsNamedStream(name: Array(":note:$DATA".utf16), size: 5)])
        // A folder without named streams: nothing, or an untouched buffer.
        #expect(try WindowsBufferParser.namedStreams([]) == [])
        #expect(try WindowsBufferParser.namedStreams([UInt8](repeating: 0, count: 64)) == [])
        #expect(throws: WindowsAdapterInvariant.negativeSize) {
            try WindowsBufferParser.namedStreams(streamRecord(next: 0, allocation: 0, name: utf16(":x"), size: -1))
        }
        #expect(throws: WindowsAdapterInvariant.invalidNextOffset) {
            try WindowsBufferParser.namedStreams(streamRecord(next: 12, allocation: 0, name: [], size: 0) + [0, 0, 0, 0])
        }
    }

    @Test func reparseAndErrorClassificationRemainTyped() {
        let reparse: UInt32 = 0x400
        #expect(WindowsEntryClassifier.reparseKind(attributes: 0, tag: 0) == .ordinary)
        #expect(WindowsEntryClassifier.reparseKind(
            attributes: reparse, tag: 0xa000_000c
        ) == .symbolicLink)
        #expect(WindowsEntryClassifier.reparseKind(
            attributes: reparse, tag: 0xa000_0003
        ) == .junction)
        #expect(WindowsEntryClassifier.reparseKind(
            attributes: reparse, tag: 0xa000_0003, isTrueVolumeMount: true
        ) == .volumeMount)
        #expect(WindowsEntryClassifier.reparseKind(
            attributes: reparse | 0x0040_0000, tag: 0x9000_001a
        ) == .cloudOrHSM)
        // OneDrive lists placeholders to an unelevated scan without
        // the reparse attribute; recall or offline alone marks them.
        for marker: UInt32 in [0x0040_0000, 0x0004_0000, 0x0000_1000] {
            #expect(WindowsEntryClassifier.reparseKind(attributes: marker | 0x20, tag: 0) == .cloudOrHSM)
        }
        #expect(WindowsEntryClassifier.reparseKind(attributes: 0x0010_0000 | 0x20, tag: 0) == .ordinary)
        // HSM, HSM2, SIS, DEDUP and Azure File Sync data is held
        // elsewhere even without recall or offline; WOF data is local.
        for tag: UInt32 in [0xc000_0004, 0x8000_0006, 0x8000_0007, 0x8000_0013, 0x8000_001e] {
            #expect(WindowsEntryClassifier.reparseKind(attributes: reparse | 0x20, tag: tag) == .cloudOrHSM)
        }
        #expect(WindowsEntryClassifier.reparseKind(attributes: reparse | 0x20, tag: 0x8000_0017) == .metadataOnly)
        #expect(!WindowsEntryClassifier.permitsMetadataOpen(.cloudOrHSM))
        #expect(WindowsEntryClassifier.permitsMetadataOpen(.metadataOnly))
        // A placeholder file counts its listed local allocation and is
        // no issue; an unopened placeholder folder's contents stay unknown.
        let file = WindowsEntryClassifier.placeholder(isDirectory: false, listedAllocation: 4_096)
        #expect(file.allocation == 4_096)
        #expect(file.issues.isEmpty)
        let folder = WindowsEntryClassifier.placeholder(isDirectory: true, listedAllocation: 0)
        #expect(folder.allocation == nil)
        #expect(folder.issues == [.materializationRequired])
        #expect(WindowsEntryClassifier.reparseKind(
            attributes: reparse, tag: 0xa000_00ff
        ) == .unsupportedNameSurrogate)
        #expect(WindowsErrorMapper.entryIssue(code: 5) == .permissionDenied)
        #expect(WindowsErrorMapper.entryIssue(code: 303) == .vanishedOrReplaced)
        #expect(WindowsErrorMapper.entryIssue(code: 50) == .unsupportedMetadata)
        #expect(WindowsErrorMapper.entryIssue(code: 999) == .recoverableIO(code: 999))
    }

    @Test func highWindowsErrorCodesKeepTheirBitsThroughTheIssueMapping() {
        // A filter driver's customer NTSTATUS passes through
        // RtlNtStatusToDosError unchanged and does not fit a positive Int32.
        for raw: UInt32 in [0xE000_0001, 0x8000_0000, 0xFFFF_FFFF, 0xC000_0022] {
            let code = WindowsErrorMapper.code(raw)
            #expect(UInt32(bitPattern: code) == raw)
            #expect(WindowsErrorMapper.entryIssue(code: code) == .recoverableIO(code: code))
        }
        #expect(WindowsErrorMapper.entryIssue(code: WindowsErrorMapper.code(5)) == .permissionDenied)
    }

    @Test func localVolumeCapabilityIncludesRemovableNTFSExFATAndFAT32() {
        let removable: UInt32 = 2
        let fixed: UInt32 = 3
        let remote: UInt32 = 4
        #expect(WindowsVolumeCapability.fileSystemKind(
            name: "NTFS", driveType: fixed
        ) == .ntfs)
        #expect(WindowsVolumeCapability.fileSystemKind(
            name: "ntfs", driveType: removable
        ) == .ntfs)
        #expect(WindowsVolumeCapability.fileSystemKind(
            name: "exFAT", driveType: fixed
        ) == .exFAT)
        #expect(WindowsVolumeCapability.fileSystemKind(
            name: "EXFAT", driveType: removable
        ) == .exFAT)
        #expect(WindowsVolumeCapability.fileSystemKind(
            name: "NTFS", driveType: remote
        ) == nil)
        #expect(WindowsVolumeCapability.fileSystemKind(
            name: "FAT32", driveType: removable
        ) == .fat32)
        #expect(WindowsVolumeCapability.fileSystemKind(
            name: "fat32", driveType: fixed
        ) == .fat32)
        #expect(WindowsVolumeCapability.fileSystemKind(
            name: "FAT", driveType: removable
        ) == nil)
    }

    @Test func seekPenaltyDescriptorClassifiesOnlyProvedSolidState() {
        let solidState: [UInt8] = [
            12, 0, 0, 0,
            12, 0, 0, 0,
            0, 0, 0, 0,
        ]
        var rotational = solidState
        rotational[8] = 1
        #expect(
            WindowsVolumeCapability.mediaClass(
                seekPenaltyDescriptor: solidState,
                bytesReturned: solidState.count
            ) == .localSolidState
        )
        #expect(
            WindowsVolumeCapability.mediaClass(
                seekPenaltyDescriptor: rotational,
                bytesReturned: rotational.count
            ) == .localUnknown
        )
        #expect(
            WindowsVolumeCapability.mediaClass(
                seekPenaltyDescriptor: solidState,
                bytesReturned: 8
            ) == .localUnknown
        )
        var truncatedSize = solidState
        truncatedSize[4] = 13
        #expect(
            WindowsVolumeCapability.mediaClass(
                seekPenaltyDescriptor: truncatedSize,
                bytesReturned: truncatedSize.count
            ) == .localUnknown
        )
    }

    @Test func mediaLossErrorsBecomeVanishedIssues() {
        for code: Int32 in [21, 55, 433, 1_110, 1_112, 1_167, 1_617] {
            #expect(WindowsVolumeCapability.isRemovalOrMediaLoss(code: code))
            #expect(WindowsErrorMapper.entryIssue(code: code) == .vanishedOrReplaced)
        }
        #expect(!WindowsVolumeCapability.isRemovalOrMediaLoss(code: 5))
    }

    @Test func canonicalContainmentUsesVolumeAndComponentBoundaries() throws {
        let root = try WindowsCanonicalPath(utf16: Array("\\\\?\\Volume{ABC}\\Root\\Selected".utf16))
        let inside = try WindowsCanonicalPath(
            utf16: Array("\\\\?\\volume{abc}\\Root\\Selected\\child".utf16)
        )
        let siblingPrefix = try WindowsCanonicalPath(
            utf16: Array("\\\\?\\Volume{ABC}\\Root\\Selected-other".utf16)
        )
        let caseVariant = try WindowsCanonicalPath(
            utf16: Array("\\\\?\\Volume{ABC}\\root\\Selected\\child".utf16)
        )
        let otherVolume = try WindowsCanonicalPath(
            utf16: Array("\\\\?\\Volume{DEF}\\Root\\Selected\\child".utf16)
        )
        #expect(root.contains(inside))
        #expect(!root.contains(siblingPrefix))
        #expect(!root.contains(caseVariant))
        #expect(!root.contains(otherVolume))
        #expect(try WindowsCanonicalPath(
            utf16: Array("\\\\?\\Volume{ABC}\\".utf16)
        ).isVolumeRoot)
    }

    @Test func matchingIdentityKindAndDeletionStateAreAccepted() {
        let enumerated = WindowsFileIdentity(
            volumeSerialNumber: 1, fileIDHigh: 2, fileIDLow: 3
        )
        #expect(WindowsIdentityValidator.accepts(
            enumerated: enumerated,
            opened: enumerated,
            enumeratedDirectory: false,
            openedDirectory: false,
            deletePending: false
        ))
    }

    @Test func everyIdentityFieldIndependentlyRejectsReplacement() {
        let enumerated = WindowsFileIdentity(
            volumeSerialNumber: 1, fileIDHigh: 2, fileIDLow: 3
        )
        for opened in [
            WindowsFileIdentity(volumeSerialNumber: 9, fileIDHigh: 2, fileIDLow: 3),
            WindowsFileIdentity(volumeSerialNumber: 1, fileIDHigh: 9, fileIDLow: 3),
            WindowsFileIdentity(volumeSerialNumber: 1, fileIDHigh: 2, fileIDLow: 9),
        ] {
            #expect(!WindowsIdentityValidator.accepts(
                enumerated: enumerated,
                opened: opened,
                enumeratedDirectory: false,
                openedDirectory: false,
                deletePending: false
            ))
        }
    }

    @Test func fileKindMismatchIndependentlyRejectsReplacement() {
        let identity = WindowsFileIdentity(
            volumeSerialNumber: 1, fileIDHigh: 2, fileIDLow: 3
        )
        #expect(!WindowsIdentityValidator.accepts(
            enumerated: identity,
            opened: identity,
            enumeratedDirectory: false,
            openedDirectory: true,
            deletePending: false
        ))
        #expect(!WindowsIdentityValidator.accepts(
            enumerated: identity,
            opened: identity,
            enumeratedDirectory: true,
            openedDirectory: false,
            deletePending: false
        ))
    }

    @Test func deletePendingIndependentlyRejectsOpenedObject() {
        let identity = WindowsFileIdentity(
            volumeSerialNumber: 1, fileIDHigh: 2, fileIDLow: 3
        )
        #expect(!WindowsIdentityValidator.accepts(
            enumerated: identity,
            opened: identity,
            enumeratedDirectory: false,
            openedDirectory: false,
            deletePending: true
        ))
    }

    @Test func linkCountControlsFileStorageIdentityWithoutAffectingDirectories() {
        #expect(!WindowsStorageIdentityPolicy.requiresStableIdentity(
            enumeratedDirectory: false,
            linkCount: 1
        ))
        #expect(WindowsStorageIdentityPolicy.requiresStableIdentity(
            enumeratedDirectory: false,
            linkCount: 2
        ))
        #expect(WindowsStorageIdentityPolicy.requiresStableIdentity(
            enumeratedDirectory: true,
            linkCount: 1
        ))
    }

    @Test func pipelineOrderRestorationRejectsMissingAndDuplicateSlots() throws {
        // Lanes take rising indices from a shared position, so a lane
        // that met slow entries holds fewer, and lanes arrive in any order.
        #expect(try WindowsMetadataPipelineOrder.restore(
            batches: [
                [(index: 1, value: "b"), (index: 2, value: "c"), (index: 3, value: "d"), (index: 5, value: "f")],
                [],
                [(index: 0, value: "a"), (index: 4, value: "e")],
            ],
            expectedCount: 6
        ) == ["a", "b", "c", "d", "e", "f"])
        let restored = try WindowsMetadataPipelineOrder.restore(
            batches: [
                [(index: 1, value: "b"), (index: 4, value: "e")],
                [(index: 0, value: "a"), (index: 3, value: "d")],
                [(index: 2, value: "c")],
            ],
            expectedCount: 5
        )
        #expect(restored == ["a", "b", "c", "d", "e"])
        #expect(try WindowsMetadataPipelineOrder.restore(
            batches: [[(index: 0, value: "a")], []],
            expectedCount: 1
        ) == ["a"])
        #expect(throws: WindowsAdapterInvariant.invalidPipelineOrder) {
            try WindowsMetadataPipelineOrder.restore(
                batches: [
                    [(index: 2, value: "c"), (index: 0, value: "a")],
                    [(index: 1, value: "b"), (index: 3, value: "d")],
                ],
                expectedCount: 4
            )
        }
        #expect(throws: WindowsAdapterInvariant.invalidPipelineOrder) {
            try WindowsMetadataPipelineOrder.restore(
                batches: [[(index: 0, value: "a")]],
                expectedCount: 2
            )
        }
        #expect(throws: WindowsAdapterInvariant.invalidPipelineOrder) {
            try WindowsMetadataPipelineOrder.restore(
                batches: [
                    [(index: 0, value: "a")],
                    [(index: 0, value: "duplicate")],
                ],
                expectedCount: 1
            )
        }
    }

    @Test func watchOverflowFailureAndCancellationAreConservative() {
        let enumDirectory = DWORD(ERROR_NOTIFY_ENUM_DIR)
        #expect(WindowsWatchPolicy.disposition(
            succeeded: true, transferredBytes: 0, error: 0, cancelled: false) == .overflow)
        #expect(WindowsWatchPolicy.disposition(
            succeeded: false, transferredBytes: 0, error: enumDirectory, cancelled: false) == .overflow)
        #expect(WindowsWatchPolicy.disposition(
            succeeded: false, transferredBytes: 0, error: DWORD(ERROR_ACCESS_DENIED), cancelled: false) == .failed)
        #expect(WindowsWatchPolicy.disposition(
            succeeded: false, transferredBytes: 0, error: 0, cancelled: true) == .finish)
        #expect(WindowsWatchPolicy.disposition(
            succeeded: true, transferredBytes: 12, error: 0, cancelled: false) == .records)
    }

    @Test func notifyRecordsBecomeRootRelativeNotices() throws {
        let buffer = notifyRecords([
            (UInt32(FILE_ACTION_ADDED), #"dir\new.bin"#),
            (UInt32(FILE_ACTION_REMOVED), "old.bin"),
            (UInt32(FILE_ACTION_MODIFIED), "dir"),
            (UInt32(FILE_ACTION_RENAMED_OLD_NAME), "a.tmp"),
            (UInt32(FILE_ACTION_RENAMED_NEW_NAME), "a.txt"),
        ])
        let notices = try #require(WindowsChangeNotices.parse(buffer, displayRoot: #"C:\Root"#))
        #expect(notices == [
            .located(path(["dir", "new.bin"], #"C:\Root\dir\new.bin"#), .created),
            .located(path(["old.bin"], #"C:\Root\old.bin"#), .removed),
            .located(path(["dir"], #"C:\Root\dir"#), .changed),
            .located(path(["a.tmp"], #"C:\Root\a.tmp"#), .renamedFrom),
            .located(path(["a.txt"], #"C:\Root\a.txt"#), .renamedTo),
        ])
        #expect(WindowsChangeNotices.parse([1, 2, 3], displayRoot: #"C:\Root"#) == nil)
        // The name runs past the end of the buffer.
        var truncated = notifyRecords([(UInt32(FILE_ACTION_ADDED), "x")])
        truncated.removeLast(3)
        #expect(WindowsChangeNotices.parse(truncated, displayRoot: #"C:\Root"#) == nil)
    }

    @Test func parentRecordsNameTheRootByEitherNameInAnyCase() throws {
        let rootNames = WindowsRootEntryNames(
            names: [Array("Selected Folder".utf16), Array("SELECT~1".utf16)],
            caseSensitive: false
        )
        let buffer = notifyRecords([
            (UInt32(FILE_ACTION_MODIFIED), "Selected Folder-other"), // similarly named sibling
            (UInt32(FILE_ACTION_MODIFIED), "SELECT~2"), // a sibling's short name
            (UInt32(FILE_ACTION_MODIFIED), "selected folder"), // another case spelling
            (UInt32(FILE_ACTION_RENAMED_OLD_NAME), "SELECT~1"), // the root's short name
            (UInt32(FILE_ACTION_RENAMED_OLD_NAME), "Selected Folder"), // a case-only rename
            (UInt32(FILE_ACTION_RENAMED_NEW_NAME), "SELECTED FOLDER"),
        ])
        let notices = try #require(WindowsChangeNotices.parseParent(
            buffer, rootNames: rootNames, displayRoot: #"C:\Selected Folder"#))
        let root = path([], #"C:\Selected Folder"#)
        #expect(notices == [
            .located(root, .changed),
            .located(root, .renamedFrom),
            .located(root, .renamedFrom),
            .located(root, .renamedTo),
        ])
        #expect(WindowsChangeNotices.parseParent([1, 2, 3], rootNames: rootNames, displayRoot: "x") == nil)
    }

    @Test func parentRecordsInACaseSensitiveFolderKeepCase() throws {
        let rootNames = WindowsRootEntryNames(names: [Array("Selected".utf16)], caseSensitive: true)
        let buffer = notifyRecords([
            (UInt32(FILE_ACTION_RENAMED_OLD_NAME), "selected"), // a different entry here
            (UInt32(FILE_ACTION_RENAMED_OLD_NAME), "Selected"),
        ])
        let notices = try #require(WindowsChangeNotices.parseParent(
            buffer, rootNames: rootNames, displayRoot: #"C:\Selected"#))
        #expect(notices == [.located(path([], #"C:\Selected"#), .renamedFrom)])
    }

    @Test func rootDisplayAndExtendedPathsAreNormalized() {
        #expect(WindowsInvalidationMonitor.displayRoot("C:/Users/me/") == #"C:\Users\me"#)
        #expect(WindowsInvalidationMonitor.displayRoot(#"C:\"#) == "C:")
        #expect(WindowsRestatPolicy.ntPath(#"C:\a"#) == #"\??\C:\a"#)
        #expect(WindowsRestatPolicy.ntPath(#"\\server\share\a"#) == #"\??\UNC\server\share\a"#)
        #expect(WindowsRestatPolicy.ntPath(#"\\?\C:\a"#) == #"\??\C:\a"#)
    }

    @Test func restatOpenFailuresSeparateGoneFromUnmeasurable() {
        #expect(WindowsRestatPolicy.openFailure(0xC000_0034) == .notFound) // name not found
        #expect(WindowsRestatPolicy.openFailure(0xC000_003A) == .notFound) // path not found
        #expect(WindowsRestatPolicy.openFailure(0xC000_0056) == .notFound) // delete pending
        #expect(WindowsRestatPolicy.openFailure(0xC000_0103) == .notFound) // not a directory
        #expect(WindowsRestatPolicy.openFailure(0xC000_0022) == .failed) // access denied
        #expect(WindowsRestatPolicy.openFailure(0xC000_0043) == .failed) // sharing violation
        #expect(WindowsRestatPolicy.openFailure(0xC000_0033) == .failed) // invalid name
    }

    private func path(_ components: [String], _ display: String) -> SnapshotChangePath {
        SnapshotChangePath(components: components.map(utf16LE), displayPath: display)
    }

    private func utf16LE(_ text: String) -> [UInt8] {
        Array(text.utf16).flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }

    private func notifyRecords(_ records: [(UInt32, String)]) -> [UInt8] {
        var bytes: [UInt8] = []
        for (index, record) in records.enumerated() {
            let name = utf16LE(record.1)
            var entry = [UInt8](repeating: 0, count: 12 + name.count)
            entry.replaceSubrange(12..., with: name)
            while entry.count % 4 != 0 { entry.append(0) }
            put32(index == records.count - 1 ? 0 : UInt32(entry.count), in: &entry, at: 0)
            put32(record.0, in: &entry, at: 4)
            put32(UInt32(name.count), in: &entry, at: 8)
            bytes += entry
        }
        return bytes
    }

    private func directoryRecord(next: UInt32, name: [UInt8], logical: Int64, allocation: Int64,
                                 attributes: UInt32, tag: UInt32, low: UInt64, high: UInt64) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 88 + name.count)
        put32(next, in: &bytes, at: 0); put64(UInt64(bitPattern: logical), in: &bytes, at: 40)
        put64(UInt64(bitPattern: allocation), in: &bytes, at: 48)
        put32(attributes, in: &bytes, at: 56); put32(UInt32(name.count), in: &bytes, at: 60)
        put32(tag, in: &bytes, at: 68); put64(low, in: &bytes, at: 72); put64(high, in: &bytes, at: 80)
        bytes.replaceSubrange(88..., with: name)
        return bytes
    }

    private func legacyDirectoryRecord(
        next: UInt32,
        name: [UInt8],
        logical: Int64,
        allocation: Int64,
        attributes: UInt32,
        id: UInt64,
        paddedSize: Int
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: paddedSize)
        put32(next, in: &bytes, at: 0)
        put64(UInt64(bitPattern: logical), in: &bytes, at: 40)
        put64(UInt64(bitPattern: allocation), in: &bytes, at: 48)
        put32(attributes, in: &bytes, at: 56)
        put32(UInt32(name.count), in: &bytes, at: 60)
        put64(id, in: &bytes, at: 96)
        bytes.replaceSubrange(104 ..< 104 + name.count, with: name)
        return bytes
    }

    private func streamRecord(next: UInt32, allocation: Int64, name: [UInt8], size: Int64 = 0) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 24 + name.count)
        put32(next, in: &bytes, at: 0); put32(UInt32(name.count), in: &bytes, at: 4)
        put64(UInt64(bitPattern: size), in: &bytes, at: 8)
        put64(UInt64(bitPattern: allocation), in: &bytes, at: 16)
        bytes.replaceSubrange(24..., with: name)
        return bytes
    }

    private func put32(_ value: UInt32, in bytes: inout [UInt8], at offset: Int) {
        for index in 0 ..< 4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(index * 8)) }
    }

    private func put64(_ value: UInt64, in bytes: inout [UInt8], at offset: Int) {
        for index in 0 ..< 8 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt64(index * 8)) }
    }
}
