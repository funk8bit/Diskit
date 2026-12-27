import Testing
@testable import DiskitWindowsMFT

@Suite("NTFS semantic index")
struct NTFSSemanticIndexTests {
    @Test func reconstructsNamesStreamsHardLinksAndDirectoryAllocation() throws {
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 3, name: ".")],
            attributes: [
                standardInformation(attributes: 0x10),
                nonresident(
                    type: NTFSAttribute.indexAllocationType,
                    instance: 2,
                    allocated: 8_192,
                    fileSize: 5_000,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 2, startingLCN: 10)]
                ),
            ]
        )
        let file = record(
            number: 42,
            sequence: 7,
            directory: false,
            links: 2,
            names: [
                fileName(parent: reference(5, 2), namespace: 1, name: "alpha.bin"),
                fileName(parent: reference(5, 2), namespace: 2, name: "ALPHA~1.BIN"),
                fileName(parent: reference(9, 3), namespace: 3, name: "linked.bin"),
            ],
            attributes: [
                standardInformation(attributes: 0x20),
                nonresident(
                    type: NTFSAttribute.dataType,
                    instance: 4,
                    allocated: 12_288,
                    fileSize: 10_000,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 3, startingLCN: 20)]
                ),
                nonresident(
                    type: NTFSAttribute.dataType,
                    instance: 5,
                    name: "ads",
                    allocated: 4_096,
                    fileSize: 100,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 30)]
                ),
            ]
        )
        let otherDirectory = record(
            number: 9,
            sequence: 3,
            directory: true,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 1, name: "other")],
            attributes: [standardInformation(attributes: 0x10)]
        )

        let index = try NTFSSemanticIndexer.build(records: [
            (5, root), (42, file), (9, otherDirectory),
        ])
        #expect(index.nodes.count == 3)
        #expect(index.edges.count == 3)
        #expect(index.node(for: reference(5, 2))?.allocatedBytes == 8_192)
        #expect(index.node(for: reference(42, 7))?.allocatedBytes == 16_384)
        #expect(index.node(for: reference(42, 7))?.logicalBytes == 10_100)
        // The unnamed stream alone, without "ads" or the folder's index.
        #expect(index.node(for: reference(42, 7))?.unnamedDataAllocatedBytes == 12_288)
        #expect(index.node(for: reference(5, 2))?.unnamedDataAllocatedBytes == 0)
        #expect(index.node(for: reference(5, 2))?.indexAllocatedBytes == 8_192)
        #expect(index.node(for: reference(42, 7))?.indexAllocatedBytes == 0)
        let fileEdges = index.edges.filter { $0.child == reference(42, 7) }
        #expect(fileEdges.count == 2)
        #expect(fileEdges.filter(\.ownsAllocation).count == 1)
        #expect(!fileEdges.contains { String(decoding: $0.name, as: UTF16.self) == "ALPHA~1.BIN" })
        let subtree = try index.subtree(root: reference(9, 3))
        #expect(subtree.nodes.map(\.identity) == [reference(9, 3), reference(42, 7)])
        #expect(subtree.edges.count == 1)
        #expect(subtree.edges[0].ownsAllocation)
        #expect(try index.resolve(
            from: reference(5, 2),
            components: [Array("other".utf16), Array("linked.bin".utf16)]
        ) == reference(42, 7))
        var comparisonBuilder = NTFSSemanticIndexBuilder()
        comparisonBuilder.consume(recordNumber: 5, record: root)
        comparisonBuilder.consume(recordNumber: 42, record: file)
        comparisonBuilder.consume(recordNumber: 9, record: otherDirectory)
        let preservedCopy = try comparisonBuilder.finishWithTimings(
            avoidsCommonAttributeCopy: false
        )
        let avoidedCopy = try comparisonBuilder.finishWithTimings(
            avoidsCommonAttributeCopy: true
        )
        #expect(avoidedCopy.index == preservedCopy.index)
        #expect(!preservedCopy.timings.avoidsCommonAttributeCopy)
        #expect(avoidedCopy.timings.avoidsCommonAttributeCopy)
        let path = try NTFSSemanticAbsolutePath("c:\\Users\\user\\Documents")
        #expect(path.driveRoot == "C:\\")
        #expect(path.components ==
            ["Users", "user", "Documents"].map { Array($0.utf16) })
    }

    /// A normalized path keeps a component's unpaired surrogate, so it
    /// resolves the folder whose MFT name has it; through a `String` the unit
    /// becomes U+FFFD and the walk refuses the folder.
    @Test func unpairedSurrogateComponentResolvesFromUTF16Path() throws {
        let rawName: [UInt16] = [0x0061, 0xD800, 0x0062]
        let root = record(
            number: 5, sequence: 2, directory: true, links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 3, name: ".")],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let folder = record(
            number: 9, sequence: 3, directory: true, links: 1,
            names: [NTFSFileName(parent: reference(5, 2), namespace: 1, name: rawName)],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let index = try NTFSSemanticIndexer.build(records: [(5, root), (9, folder)])
        let units = Array("C:\\".utf16) + rawName
        let path = try NTFSSemanticAbsolutePath(utf16: units)
        #expect(path.components == [rawName])
        #expect(try index.resolve(from: reference(5, 2), components: path.components)
            == reference(9, 3))

        let repaired = try NTFSSemanticAbsolutePath(String(decoding: units, as: UTF16.self))
        #expect(repaired.components == [[0x0061, 0xFFFD, 0x0062]])
        #expect(throws: NTFSSemanticIndexError.missingPathComponent(
            parent: reference(5, 2), name: [0x0061, 0xFFFD, 0x0062]
        )) {
            try index.resolve(from: reference(5, 2), components: repaired.components)
        }
    }

    @Test func reconcilesListedExtensionAndCompressedAllocation() throws {
        let baseReference = reference(20, 4)
        let extensionReference = reference(21, 9)
        let baseData = nonresident(
            type: NTFSAttribute.dataType,
            instance: 7,
            flags: 0x0001,
            allocated: 40_960,
            fileSize: 80_000,
            totalAllocated: 24_576,
            runs: [NTFSDataRun(startingVCN: 0, clusterCount: 5, startingLCN: 100)]
        )
        let continuation = nonresident(
            type: NTFSAttribute.dataType,
            instance: 8,
            flags: 0x0001,
            lowestVCN: 5,
            allocated: 0,
            fileSize: 0,
            totalAllocated: 0,
            runs: [NTFSDataRun(startingVCN: 5, clusterCount: 5, startingLCN: 200)]
        )
        let reconciliationOnly = residentAttribute(
            type: 0x90,
            instance: 9,
            value: [UInt8](repeating: 0xCC, count: 300)
        )
        let base = record(
            number: 20,
            sequence: 4,
            directory: false,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 1, name: "packed")],
            attributes: [
                standardInformation(attributes: 0x20),
                baseData,
                residentAttribute(
                    type: NTFSAttribute.attributeListType,
                    instance: 10,
                    value: []
                ),
            ],
            list: [
                listEntry(type: NTFSAttribute.dataType, lowestVCN: 0, reference: baseReference, instance: 7),
                listEntry(type: NTFSAttribute.dataType, lowestVCN: 5, reference: extensionReference, instance: 8),
                listEntry(type: 0x90, lowestVCN: 0, reference: extensionReference, instance: 9),
            ]
        )
        let extensionRecord = record(
            number: 21,
            sequence: 9,
            directory: false,
            links: 0,
            base: baseReference,
            names: [],
            attributes: [continuation, reconciliationOnly]
        )
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let index = try NTFSSemanticIndexer.build(records: [
            (5, root), (20, base), (21, extensionRecord),
        ])
        var compactBuilder = NTFSSemanticIndexBuilder()
        compactBuilder.consume(recordNumber: 5, record: root)
        compactBuilder.consume(recordNumber: 20, record: base)
        compactBuilder.consume(recordNumber: 21, record: extensionRecord)
        #expect(try compactBuilder.finish() == index)
        let node = try #require(index.node(for: baseReference))
        #expect(node.allocatedBytes == 24_576)
        #expect(node.logicalBytes == 80_000)
        #expect(node.extensionRecords == [extensionReference])
    }

    @Test func sparseVolumeExtentCountsOnlyPhysicalClusterRuns() throws {
        let rootReference = reference(5, 2)
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let badClusters = record(
            number: 8,
            sequence: 3,
            directory: false,
            links: 1,
            names: [fileName(
                parent: rootReference,
                namespace: 1,
                name: "$BadClus"
            )],
            attributes: [
                standardInformation(attributes: 0x20),
                nonresident(
                    type: NTFSAttribute.dataType,
                    instance: 2,
                    name: "$Bad",
                    flags: 0x8000,
                    allocated: 1_099_495_321_600,
                    fileSize: 1_099_495_321_600,
                    runs: [
                        NTFSDataRun(
                            startingVCN: 0,
                            clusterCount: 268_431_475,
                            startingLCN: nil
                        ),
                        NTFSDataRun(
                            startingVCN: 268_431_475,
                            clusterCount: 2,
                            startingLCN: 900
                        ),
                    ]
                ),
            ]
        )
        let index = try NTFSSemanticIndexer.build(
            records: [(5, root), (8, badClusters)],
            bytesPerCluster: 4_096
        )
        #expect(index.node(for: reference(8, 3))?.allocatedBytes == 8_192)
        #expect(index.node(for: reference(8, 3))?.unnamedDataAllocatedBytes == 0)

        var builder = NTFSSemanticIndexBuilder()
        builder.consume(recordNumber: 5, record: root)
        builder.consume(recordNumber: 8, record: badClusters)
        #expect(try builder.finish(bytesPerCluster: 4_096) == index)
    }

    @Test func singleStreamShortOfItsDeclaredAllocationIsRejected() throws {
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [],
            attributes: [standardInformation(attributes: 0x10)]
        )
        func file(_ runs: [NTFSDataRun]) -> NTFSFileRecord {
            record(
                number: 40,
                sequence: 3,
                directory: false,
                links: 1,
                names: [fileName(parent: reference(5, 2), namespace: 1, name: "tail")],
                attributes: [
                    standardInformation(attributes: 0x20),
                    nonresident(
                        type: NTFSAttribute.dataType,
                        instance: 2,
                        allocated: 8_192,
                        fileSize: 8_192,
                        runs: runs
                    ),
                ]
            )
        }
        // One cluster of a declared two, with no extent for the tail.
        let missingTail = file([
            NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 20),
        ])
        #expect(throws: NTFSSemanticIndexError.invalidStream(reference(40, 3))) {
            try NTFSSemanticIndexer.build(
                records: [(5, root), (40, missingTail)],
                bytesPerCluster: 4_096
            )
        }
        // A sparse tail covers the declared size; only the physical cluster counts.
        let sparseTail = file([
            NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 20),
            NTFSDataRun(startingVCN: 1, clusterCount: 1, startingLCN: nil),
        ])
        let index = try NTFSSemanticIndexer.build(
            records: [(5, root), (40, sparseTail)],
            bytesPerCluster: 4_096
        )
        #expect(index.node(for: reference(40, 3))?.allocatedBytes == 4_096)
        #expect(index.node(for: reference(40, 3))?.logicalBytes == 8_192)
    }

    @Test func groupedStreamShortOfItsDeclaredAllocationIsRejected() throws {
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [],
            attributes: [standardInformation(attributes: 0x10)]
        )
        // Base extent declares three clusters; the listed continuation
        // starts at VCN 1 and carries the given runs.
        let baseReference = reference(20, 4)
        let extensionReference = reference(21, 9)
        let base = record(
            number: 20,
            sequence: 4,
            directory: false,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 1, name: "split")],
            attributes: [
                standardInformation(attributes: 0x20),
                nonresident(
                    type: NTFSAttribute.dataType,
                    instance: 7,
                    allocated: 12_288,
                    fileSize: 12_000,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 100)]
                ),
                residentAttribute(
                    type: NTFSAttribute.attributeListType,
                    instance: 10,
                    value: []
                ),
            ],
            list: [
                listEntry(type: NTFSAttribute.dataType, lowestVCN: 0, reference: baseReference, instance: 7),
                listEntry(type: NTFSAttribute.dataType, lowestVCN: 1, reference: extensionReference, instance: 8),
            ]
        )
        func continuation(_ run: NTFSDataRun) -> NTFSFileRecord {
            record(
                number: 21,
                sequence: 9,
                directory: false,
                links: 0,
                base: baseReference,
                names: [],
                attributes: [nonresident(
                    type: NTFSAttribute.dataType,
                    instance: 8,
                    lowestVCN: 1,
                    allocated: 0,
                    fileSize: 0,
                    runs: [run]
                )]
            )
        }
        // Adjacent extents ending at VCN 1: two clusters of a declared three.
        let missingTail = continuation(
            NTFSDataRun(startingVCN: 1, clusterCount: 1, startingLCN: 200)
        )
        #expect(throws: NTFSSemanticIndexError.invalidStream(baseReference)) {
            try NTFSSemanticIndexer.build(
                records: [(5, root), (20, base), (21, missingTail)],
                bytesPerCluster: 4_096
            )
        }
        // A sparse continuation through VCN 2 covers the declared size.
        let sparseTail = continuation(
            NTFSDataRun(startingVCN: 1, clusterCount: 2, startingLCN: nil)
        )
        let index = try NTFSSemanticIndexer.build(
            records: [(5, root), (20, base), (21, sparseTail)],
            bytesPerCluster: 4_096
        )
        #expect(index.node(for: baseReference)?.allocatedBytes == 4_096)
        #expect(index.node(for: baseReference)?.logicalBytes == 12_000)

        // A complete alternate stream does not hide a short unnamed one.
        let withStream = record(
            number: 50,
            sequence: 1,
            directory: false,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 1, name: "ads")],
            attributes: [
                standardInformation(attributes: 0x20),
                nonresident(
                    type: NTFSAttribute.dataType,
                    instance: 2,
                    allocated: 8_192,
                    fileSize: 8_192,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 300)]
                ),
                nonresident(
                    type: NTFSAttribute.dataType,
                    instance: 3,
                    name: "ads",
                    allocated: 4_096,
                    fileSize: 100,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 310)]
                ),
            ]
        )
        #expect(throws: NTFSSemanticIndexError.invalidStream(reference(50, 1))) {
            try NTFSSemanticIndexer.build(
                records: [(5, root), (50, withStream)],
                bytesPerCluster: 4_096
            )
        }
    }

    @Test func classifiesReparseAndCloudState() throws {
        let symbolic = record(
            number: 30,
            sequence: 1,
            directory: false,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 1, name: "link")],
            attributes: [
                standardInformation(attributes: 0x400),
                residentAttribute(
                    type: NTFSAttribute.reparsePointType,
                    instance: 2,
                    value: littleEndian(0xA000_000C)
                ),
            ]
        )
        let cloud = record(
            number: 31,
            sequence: 1,
            directory: false,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 1, name: "cloud")],
            attributes: [standardInformation(attributes: 0x0040_0400)]
        )
        let recalledOrdinary = record(
            number: 32,
            sequence: 1,
            directory: false,
            links: 7,
            names: [
                fileName(
                    parent: reference(5, 2),
                    namespace: 1,
                    name: "recalled"
                ),
            ],
            attributes: [standardInformation(attributes: 0x0040_0000)]
        )
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [],
            attributes: [standardInformation(attributes: 0x10)]
        )
        // Deduplicated data is held elsewhere without recall or
        // offline; WOF-compressed data is local.
        func tagged(_ number: UInt32, _ name: String, _ tag: UInt32) -> NTFSFileRecord {
            record(
                number: number,
                sequence: 1,
                directory: false,
                links: 1,
                names: [fileName(parent: reference(5, 2), namespace: 1, name: name)],
                attributes: [
                    standardInformation(attributes: 0x420),
                    residentAttribute(
                        type: NTFSAttribute.reparsePointType,
                        instance: 2,
                        value: littleEndian(tag)
                    ),
                ]
            )
        }
        let index = try NTFSSemanticIndexer.build(records: [
            (5, root), (30, symbolic), (31, cloud), (32, recalledOrdinary),
            (33, tagged(33, "deduplicated", 0x8000_0013)), (34, tagged(34, "compact", 0x8000_0017)),
        ])
        #expect(index.node(for: reference(30, 1))?.reparseState ==
            .symbolicLink(tag: 0xA000_000C))
        #expect(index.node(for: reference(31, 1))?.reparseState == .cloudOrHSM(tag: nil))
        #expect(index.node(for: reference(32, 1))?.reparseState == .ordinary)
        #expect(index.node(for: reference(32, 1))?.hardLinkCount == 1)
        #expect(index.node(for: reference(33, 1))?.reparseState == .cloudOrHSM(tag: 0x8000_0013))
        #expect(index.node(for: reference(34, 1))?.reparseState == .metadataOnly(tag: 0x8000_0017))
    }

    @Test func distinguishesJunctionsFromVolumeMounts() throws {
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let junction = reparseRecord(
            number: 32,
            parent: reference(5, 2),
            name: "junction",
            substitute: "\\??\\C:\\target"
        )
        let mount = reparseRecord(
            number: 33,
            parent: reference(5, 2),
            name: "mount",
            substitute: "\\??\\Volume{12345678-1234-1234-1234-123456789abc}\\"
        )
        let index = try NTFSSemanticIndexer.build(records: [
            (5, root), (32, junction), (33, mount),
        ])
        #expect(index.node(for: reference(32, 1))?.reparseState ==
            .junction(tag: 0xA000_0003))
        #expect(index.node(for: reference(33, 1))?.reparseState ==
            .volumeMount(tag: 0xA000_0003))
    }

    @Test func boundedNonresidentAttributeListValueIsMaterialized() throws {
        let bytes = Array(0..<64).map(UInt8.init)
        let attribute = NTFSAttribute(
            typeCode: NTFSAttribute.attributeListType,
            flags: 0,
            instance: 1,
            name: [],
            form: .nonresident(NTFSNonresidentAttribute(
                lowestVCN: 0,
                highestVCN: 1,
                allocatedLength: 1_024,
                fileSize: UInt64(bytes.count),
                validDataLength: UInt64(bytes.count),
                totalAllocated: nil,
                runs: [
                    NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 10),
                    NTFSDataRun(startingVCN: 1, clusterCount: 1, startingLCN: 20),
                ]
            ))
        )
        var requests: [NTFSMFTReadRequest] = []
        let value = try NTFSNonresidentAttributeValueReader.read(
            attribute: attribute,
            bytesPerCluster: 512,
            maximumReadSize: 512,
            readPhysical: { request in
                requests.append(request)
                if request.physicalOffset == 10 * 512 {
                    return bytes + [UInt8](repeating: 0, count: 512 - bytes.count)
                }
                return [UInt8](repeating: 0, count: request.byteCount)
            }
        )
        #expect(value == bytes)
        #expect(requests == [NTFSMFTReadRequest(physicalOffset: 5_120, byteCount: 512)])

        #expect(throws: NTFSNonresidentAttributeValueError.valueTooLarge(64)) {
            try NTFSNonresidentAttributeValueReader.read(
                attribute: attribute,
                bytesPerCluster: 512,
                maximumValueSize: 63,
                readPhysical: { _ in [] }
            )
        }
    }

    @Test func hydratedValuesAreBoundedByTheirTypesNTFSMaximum() throws {
        func attribute(_ typeCode: UInt32, size: UInt64) -> NTFSAttribute {
            NTFSAttribute(
                typeCode: typeCode,
                flags: 0,
                instance: 1,
                name: [],
                form: .nonresident(NTFSNonresidentAttribute(
                    lowestVCN: 0,
                    highestVCN: (size + 4_095) / 4_096 - 1,
                    allocatedLength: (size + 4_095) / 4_096 * 4_096,
                    fileSize: size,
                    validDataLength: size,
                    totalAllocated: nil,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: (size + 4_095) / 4_096, startingLCN: 10)]
                ))
            )
        }
        var readBytes = 0
        func hydrate(_ typeCode: UInt32, size: UInt64) throws -> [UInt8] {
            try NTFSNonresidentAttributeValueReader.readHydratedValue(
                attribute: attribute(typeCode, size: size),
                bytesPerCluster: 4_096,
                maximumReadSize: 65_536,
                readPhysical: { request in
                    readBytes += request.byteCount
                    return [UInt8](repeating: 0x5a, count: request.byteCount)
                }
            )
        }
        let reparse = NTFSAttribute.reparsePointType, list = NTFSAttribute.attributeListType
        #expect(NTFSNonresidentAttributeValueReader.maximumHydratedValueSize(typeCode: reparse) == 16_384)
        #expect(NTFSNonresidentAttributeValueReader.maximumHydratedValueSize(typeCode: list) == 262_144)
        #expect(try hydrate(reparse, size: 16_384).count == 16_384)
        #expect(try hydrate(list, size: 262_144).count == 262_144)
        readBytes = 0
        // Over the limit fails before any physical read.
        #expect(throws: NTFSNonresidentAttributeValueError.valueTooLarge(16_385)) {
            try hydrate(reparse, size: 16_385)
        }
        #expect(throws: NTFSNonresidentAttributeValueError.valueTooLarge(262_145)) {
            try hydrate(list, size: 262_145)
        }
        #expect(throws: NTFSNonresidentAttributeValueError.valueTooLarge(16 * 1_024 * 1_024)) {
            try hydrate(reparse, size: 16 * 1_024 * 1_024)
        }
        #expect(readBytes == 0)
    }

    /// Whatever the caller's limit, a value must fit an array and
    /// its runs, checked before anything is reserved or read.
    @Test func valueSizesBeyondIntOrTheirRunsFailBeforeAnyRead() throws {
        func oneCluster(size: UInt64) -> NTFSAttribute {
            NTFSAttribute(
                typeCode: NTFSAttribute.attributeListType,
                flags: 0,
                instance: 1,
                name: [],
                form: .nonresident(NTFSNonresidentAttribute(
                    lowestVCN: 0,
                    highestVCN: 0,
                    allocatedLength: size,
                    fileSize: size,
                    validDataLength: size,
                    totalAllocated: nil,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 10)]
                ))
            )
        }
        var reads = 0
        func read(size: UInt64) throws -> [UInt8] {
            try NTFSNonresidentAttributeValueReader.read(
                attribute: oneCluster(size: size),
                bytesPerCluster: 4_096,
                maximumValueSize: UInt64.max,
                readPhysical: { request in
                    reads += 1
                    return [UInt8](repeating: 0x5a, count: request.byteCount)
                }
            )
        }
        let beyondInt = UInt64(Int.max) + 1
        #expect(throws: NTFSNonresidentAttributeValueError.valueTooLarge(beyondInt)) {
            try read(size: beyondInt)
        }
        #expect(throws: NTFSNonresidentAttributeValueError.invalidLength) {
            try read(size: 1 << 62)
        }
        #expect(throws: NTFSNonresidentAttributeValueError.invalidLength) {
            try read(size: 4_097)
        }
        #expect(reads == 0)
        // A size its one cluster holds is still read.
        #expect(try read(size: 4_096).count == 4_096)
        #expect(reads == 1)
    }

    @Test func failsClosedForUnlistedExtensionAndNamespaceCycle() throws {
        let baseReference = reference(40, 2)
        let base = record(
            number: 40,
            sequence: 2,
            directory: true,
            links: 1,
            names: [fileName(parent: reference(41, 3), namespace: 1, name: "a")],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let extensionRecord = record(
            number: 42,
            sequence: 4,
            directory: false,
            links: 0,
            base: baseReference,
            names: [],
            attributes: []
        )
        #expect(throws: NTFSSemanticIndexError.unlistedExtension(reference(42, 4))) {
            try NTFSSemanticIndexer.build(records: [(40, base), (42, extensionRecord)])
        }

        let peer = record(
            number: 41,
            sequence: 3,
            directory: true,
            links: 1,
            names: [fileName(parent: baseReference, namespace: 1, name: "b")],
            attributes: [standardInformation(attributes: 0x10)]
        )
        #expect(throws: NTFSSemanticIndexError.namespaceCycle(baseReference)) {
            try NTFSSemanticIndexer.build(records: [(40, base), (41, peer)])
        }
    }

    @Test func namespaceParentMustBeADirectory() throws {
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 3, name: ".")],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let regular = record(
            number: 40,
            sequence: 1,
            directory: false,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 1, name: "a")],
            attributes: [standardInformation(attributes: 0x20)]
        )
        // Root, regular file a, and b named under a: rejected before any
        // scanner import, which would never enumerate a.
        let underRegular = record(
            number: 41,
            sequence: 1,
            directory: false,
            links: 1,
            names: [fileName(parent: reference(40, 1), namespace: 1, name: "b")],
            attributes: [standardInformation(attributes: 0x20)]
        )
        #expect(throws: NTFSSemanticIndexError.invalidNamespaceReference(
            child: reference(41, 1),
            parent: reference(40, 1)
        )) {
            try NTFSSemanticIndexer.build(
                records: [(5, root), (40, regular), (41, underRegular)]
            )
        }

        // The root's self-anchor and a hard link under two directories stay valid.
        let directory = record(
            number: 42,
            sequence: 1,
            directory: true,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 1, name: "d")],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let linked = record(
            number: 41,
            sequence: 1,
            directory: false,
            links: 2,
            names: [
                fileName(parent: reference(42, 1), namespace: 1, name: "b"),
                fileName(parent: reference(5, 2), namespace: 1, name: "b"),
            ],
            attributes: [standardInformation(attributes: 0x20)]
        )
        let index = try NTFSSemanticIndexer.build(
            records: [(5, root), (40, regular), (41, linked), (42, directory)]
        )
        #expect(index.edges.count == 4)
        #expect(index.edges.filter { $0.child == reference(41, 1) }.count == 2)
    }

    @Test func groupedAndInterleavedIndexesMatchTheReferenceProjection() throws {
        let directory = [standardInformation(attributes: 0x10)]
        let file = [standardInformation(attributes: 0x20)]
        let records: [(UInt64, NTFSFileRecord)] = [
            (5, record(number: 5, sequence: 1, directory: true, links: 1,
                names: [fileName(parent: reference(5, 1), namespace: 3, name: ".")],
                attributes: directory)),
            (9, record(number: 9, sequence: 1, directory: true, links: 1,
                names: [fileName(parent: reference(5, 1), namespace: 1, name: "a")],
                attributes: directory)),
            (10, record(number: 10, sequence: 1, directory: true, links: 1,
                names: [fileName(parent: reference(5, 1), namespace: 1, name: "b")],
                attributes: directory)),
            (11, record(number: 11, sequence: 1, directory: true, links: 1,
                names: [fileName(parent: reference(10, 1), namespace: 1, name: "c")],
                attributes: directory)),
            // Linked under a and b; whichever edge comes first owns it.
            (42, record(number: 42, sequence: 1, directory: false, links: 2,
                names: [
                    fileName(parent: reference(9, 1), namespace: 1, name: "x"),
                    fileName(parent: reference(10, 1), namespace: 1, name: "y"),
                ],
                attributes: file)),
            (43, record(number: 43, sequence: 1, directory: false, links: 1,
                names: [fileName(parent: reference(11, 1), namespace: 1, name: "z")],
                attributes: file)),
            (44, record(number: 44, sequence: 1, directory: false, links: 1,
                names: [fileName(parent: reference(9, 1), namespace: 1, name: "w")],
                attributes: file)),
        ]
        let grouped = try NTFSSemanticIndexer.build(records: records)
        // Parents interleaved, each parent's own edges kept in order.
        var interleavedEdges: [NTFSSemanticEdge] = []
        var queues = Dictionary(grouping: grouped.edges, by: \.parent)
            .sorted { $0.key.rawValue > $1.key.rawValue }
            .map(\.value)
        while queues.contains(where: { !$0.isEmpty }) {
            for queue in queues.indices where !queues[queue].isEmpty {
                interleavedEdges.append(queues[queue].removeFirst())
            }
        }
        #expect(interleavedEdges != grouped.edges)
        let interleaved = NTFSSemanticIndex(
            nodes: grouped.nodes,
            edges: interleavedEdges
        )
        for index in [grouped, interleaved] {
            for node in index.nodes {
                let expected = index.edges.filter { $0.parent == node.identity }
                #expect(Array(index.children(of: node.identity)) == expected)
                let entries = index.childEntries(of: node.identity)
                #expect(entries.map(\.edge) == expected)
                #expect(entries.map { $0.node?.identity } ==
                    expected.map { Optional($0.child) })
                let subtree = try index.subtree(root: node.identity)
                let reference = referenceSubtree(index, root: node.identity)
                #expect(subtree.nodes == reference.nodes)
                #expect(subtree.edges == reference.edges)
            }
        }
        func owner(_ index: NTFSSemanticIndex) throws -> NTFSFileReference? {
            try index.subtree(root: reference(5, 1)).edges
                .first { $0.child == reference(42, 1) && $0.ownsAllocation }?.parent
        }
        #expect(try owner(grouped) == reference(9, 1))
        #expect(try owner(interleaved) == reference(10, 1))
        #expect(grouped.hasNodesForAllEdgeEndpoints)
        #expect(interleaved.hasNodesForAllEdgeEndpoints)
        let missingChild = NTFSSemanticIndex(
            nodes: grouped.nodes.filter { $0.identity != reference(43, 1) },
            edges: grouped.edges
        )
        #expect(!missingChild.hasNodesForAllEdgeEndpoints)
        let missingParent = NTFSSemanticIndex(
            nodes: grouped.nodes.filter { $0.identity != reference(11, 1) },
            edges: grouped.edges.filter { $0.child != reference(11, 1) }
        )
        #expect(!missingParent.hasNodesForAllEdgeEndpoints)
        // Unreachable projection falls back and still matches the reference.
        for index in [missingChild, missingParent] {
            for node in index.nodes {
                let subtree = try index.subtree(root: node.identity)
                let reference = referenceSubtree(index, root: node.identity)
                #expect(subtree.nodes == reference.nodes)
                #expect(subtree.edges == reference.edges)
            }
        }

        // Sparse record numbers take the dictionary lookups.
        let sparse = try NTFSSemanticIndexer.build(records: [
            records[0],
            (5_000_000, record(number: 5_000_000, sequence: 3, directory: false, links: 1,
                names: [fileName(parent: reference(5, 1), namespace: 1, name: "far")],
                attributes: file)),
        ])
        #expect(sparse.node(for: reference(5_000_000, 3)) != nil)
        #expect(sparse.node(for: reference(5_000_000, 4)) == nil)
        #expect(sparse.children(of: reference(5, 1)).map(\.child) == [reference(5_000_000, 3)])
        // One record number under two sequence numbers: both stay addressable.
        let reused = NTFSSemanticIndex(
            nodes: [grouped.nodes[0], grouped.node(for: reference(42, 1))!,
                NTFSSemanticNode(identity: reference(42, 2), isDirectory: false,
                    hardLinkCount: 1, allocatedBytes: 1, unnamedDataAllocatedBytes: 1, indexAllocatedBytes: 0,
                    logicalBytes: 1, fileAttributes: 0x20, reparseState: .ordinary, extensionRecords: [])],
            edges: []
        )
        #expect(reused.node(for: reference(42, 1))?.identity == reference(42, 1))
        #expect(reused.node(for: reference(42, 2))?.identity == reference(42, 2))
        #expect(grouped.node(for: reference(42, 2)) == nil)
        #expect(grouped.node(for: reference(1_000, 1)) == nil)

        // A deep namespace validates without recursion.
        var deep: [(UInt64, NTFSFileRecord)] = [records[0]]
        for number in UInt32(100)..<UInt32(20_100) {
            let parent = number == 100 ? reference(5, 1) : reference(UInt64(number - 1), 1)
            deep.append((UInt64(number), record(number: number, sequence: 1,
                directory: true, links: 1,
                names: [fileName(parent: parent, namespace: 1, name: "d")],
                attributes: directory)))
        }
        #expect(try NTFSSemanticIndexer.build(records: deep).nodes.count == 20_001)
    }

    @Test func bucketedEdgeOrderMatchesTheFullSort() throws {
        let directory = [standardInformation(attributes: 0x10)]
        let file = [standardInformation(attributes: 0x20)]
        var records: [(UInt64, NTFSFileRecord)] = [
            (5, record(number: 5, sequence: 1, directory: true, links: 1,
                names: [fileName(parent: reference(5, 1), namespace: 3, name: ".")],
                attributes: directory)),
        ]
        // Higher record numbers get lower sequence numbers, so raw-value
        // order differs from record order.
        let directories = (UInt32(20)..<UInt32(30)).map { number in
            (number, UInt16(40 - number))
        }
        for (number, sequence) in directories {
            records.append((UInt64(number), record(number: number, sequence: sequence,
                directory: true, links: 1,
                names: [fileName(parent: reference(5, 1), namespace: 1, name: "d\(39 - number)")],
                attributes: directory)))
        }
        for number in UInt32(100)..<UInt32(260) {
            let first = directories[Int(number * 7 % 10)]
            let second = directories[Int(number * 3 % 10)]
            var names = [fileName(parent: reference(UInt64(first.0), first.1),
                namespace: number % 2 == 0 ? 1 : 3, name: "n\((300 - number) % 17)-\(number)")]
            if number % 5 == 0 {
                names.append(fileName(parent: reference(UInt64(second.0), second.1),
                    namespace: 1, name: "link\(number % 4)-\(number)"))
            }
            records.append((UInt64(number), record(number: number, sequence: 1,
                directory: false, links: UInt16(names.count), names: names,
                attributes: file)))
        }
        let index = try NTFSSemanticIndexer.build(records: records)
        let expected = index.edges.sorted { lhs, rhs in
            if lhs.parent.rawValue != rhs.parent.rawValue {
                return lhs.parent.rawValue < rhs.parent.rawValue
            }
            if lhs.name != rhs.name { return lhs.name.lexicographicallyPrecedes(rhs.name) }
            if lhs.child.rawValue != rhs.child.rawValue {
                return lhs.child.rawValue < rhs.child.rawValue
            }
            return lhs.namespace < rhs.namespace
        }
        #expect(index.edges.count == 10 + 160 + 32)
        #expect(index.edges.map(\.parent) == expected.map(\.parent))
        #expect(index.edges.map(\.name) == expected.map(\.name))
        #expect(index.edges.map(\.child) == expected.map(\.child))
    }

    /// The projection as it was before the grouped index: reachable
    /// identities, then nodes and edges filtered in their own order.
    private func referenceSubtree(
        _ index: NTFSSemanticIndex,
        root: NTFSFileReference
    ) -> NTFSSemanticSubtree {
        var reachable: Set<NTFSFileReference> = [root]
        var pending = [root]
        while let parent = pending.popLast() {
            for edge in index.edges where edge.parent == parent {
                if reachable.insert(edge.child).inserted { pending.append(edge.child) }
            }
        }
        var owned: Set<NTFSFileReference> = []
        return NTFSSemanticSubtree(
            root: root,
            nodes: index.nodes.filter { reachable.contains($0.identity) },
            edges: index.edges
                .filter { reachable.contains($0.parent) && reachable.contains($0.child) }
                .map {
                    NTFSSemanticEdge(parent: $0.parent, child: $0.child, name: $0.name,
                        namespace: $0.namespace,
                        ownsAllocation: owned.insert($0.child).inserted)
                }
        )
    }

    @Test func compactBuilderMatchesDirectIndexAndDefersValidation() throws {
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [],
            attributes: [standardInformation(attributes: 0x10)]
        )
        let file = record(
            number: 70,
            sequence: 6,
            directory: false,
            links: 1,
            names: [fileName(
                parent: reference(5, 2),
                namespace: 1,
                name: "compact.bin"
            )],
            attributes: [
                standardInformation(attributes: 0x20),
                residentAttribute(
                    type: NTFSAttribute.dataType,
                    instance: 2,
                    value: [UInt8](repeating: 0xA5, count: 401)
                ),
            ]
        )
        var builder = NTFSSemanticIndexBuilder()
        builder.consume(recordNumber: 5, record: root)
        builder.consume(recordNumber: 70, record: file)
        #expect(builder.recordCount == 2)
        let compactIndex = try builder.finish()
        let directIndex = try NTFSSemanticIndexer.build(
            records: [(5, root), (70, file)]
        )
        #expect(compactIndex == directIndex)
        #expect(compactIndex.node(for: reference(70, 6))?.allocatedBytes == 408)
        #expect(compactIndex.node(for: reference(70, 6))?.logicalBytes == 401)

        var duplicate = NTFSSemanticIndexBuilder()
        duplicate.consume(recordNumber: 5, record: root)
        duplicate.consume(recordNumber: 5, record: root)
        #expect(duplicate.recordCount == 2)
        #expect(throws: NTFSSemanticIndexError.duplicateRecord(5)) {
            try duplicate.finish()
        }

        var mismatch = NTFSSemanticIndexBuilder()
        mismatch.consume(recordNumber: 6, record: root)
        #expect(throws: NTFSSemanticIndexError.recordNumberMismatch(
            expected: 6,
            actual: 5
        )) {
            try mismatch.finish()
        }

        // An NTFS 3.0-layout header has no record number; its slot stands.
        let legacyFile = NTFSFileRecord(
            header: NTFSFileRecordHeader(
                sequenceNumber: file.header.sequenceNumber,
                hardLinkCount: file.header.hardLinkCount,
                firstAttributeOffset: file.header.firstAttributeOffset,
                flags: file.header.flags,
                usedSize: file.header.usedSize,
                allocatedSize: file.header.allocatedSize,
                baseFileRecord: file.header.baseFileRecord,
                recordNumber: nil
            ),
            attributes: file.attributes,
            fileNames: file.fileNames,
            attributeListEntries: file.attributeListEntries
        )
        var legacy = NTFSSemanticIndexBuilder()
        legacy.consume(recordNumber: 5, record: root)
        legacy.consume(recordNumber: 70, record: legacyFile)
        #expect(try legacy.finish() == directIndex)
        #expect(try NTFSSemanticIndexer.build(
            records: [(5, root), (70, legacyFile)]
        ) == directIndex)
    }

    /// A folder's index allocation leaves out its named data streams, as its
    /// handle's standard query does.
    @Test func aFolderIndexAllocationLeavesOutItsNamedStreams() throws {
        let root = record(
            number: 5,
            sequence: 2,
            directory: true,
            links: 1,
            names: [fileName(parent: reference(5, 2), namespace: 3, name: ".")],
            attributes: [
                standardInformation(attributes: 0x10),
                nonresident(
                    type: NTFSAttribute.indexAllocationType,
                    instance: 2,
                    name: "$I30",
                    allocated: 8_192,
                    fileSize: 5_000,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 2, startingLCN: 10)]
                ),
                nonresident(
                    type: NTFSAttribute.dataType,
                    instance: 3,
                    name: "ads",
                    allocated: 4_096,
                    fileSize: 100,
                    runs: [NTFSDataRun(startingVCN: 0, clusterCount: 1, startingLCN: 30)]
                ),
            ]
        )
        let index = try NTFSSemanticIndexer.build(records: [(5, root)])
        #expect(index.node(for: reference(5, 2))?.allocatedBytes == 12_288)
        #expect(index.node(for: reference(5, 2))?.indexAllocatedBytes == 8_192)
        #expect(index.node(for: reference(5, 2))?.unnamedDataAllocatedBytes == 0)
    }

    private func reference(_ number: UInt64, _ sequence: UInt16) -> NTFSFileReference {
        NTFSFileReference(rawValue: number | UInt64(sequence) << 48)
    }

    private func record(
        number: UInt32,
        sequence: UInt16,
        directory: Bool,
        links: UInt16,
        base: NTFSFileReference = NTFSFileReference(rawValue: 0),
        names: [NTFSFileName],
        attributes: [NTFSAttribute],
        list: [NTFSAttributeListEntry] = []
    ) -> NTFSFileRecord {
        NTFSFileRecord(
            header: NTFSFileRecordHeader(
                sequenceNumber: sequence,
                hardLinkCount: links,
                firstAttributeOffset: 48,
                flags: NTFSFileRecordHeader.inUseFlag |
                    (directory ? NTFSFileRecordHeader.directoryFlag : 0),
                usedSize: 1_024,
                allocatedSize: 1_024,
                baseFileRecord: base,
                recordNumber: number
            ),
            attributes: attributes,
            fileNames: names,
            attributeListEntries: list
        )
    }

    private func fileName(
        parent: NTFSFileReference,
        namespace: UInt8,
        name: String
    ) -> NTFSFileName {
        NTFSFileName(parent: parent, namespace: namespace, name: Array(name.utf16))
    }

    private func standardInformation(attributes: UInt32) -> NTFSAttribute {
        var value = [UInt8](repeating: 0, count: 48)
        put32(attributes, in: &value, at: 32)
        return residentAttribute(type: 0x10, instance: 1, value: value)
    }

    private func reparseRecord(
        number: UInt32,
        parent: NTFSFileReference,
        name: String,
        substitute: String
    ) -> NTFSFileRecord {
        let units = Array(substitute.utf16)
        var value = [UInt8](repeating: 0, count: 16 + units.count * 2)
        put32(0xA000_0003, in: &value, at: 0)
        put16(UInt16(units.count * 2), in: &value, at: 10)
        for (index, unit) in units.enumerated() {
            put16(unit, in: &value, at: 16 + index * 2)
        }
        return record(
            number: number,
            sequence: 1,
            directory: true,
            links: 1,
            names: [fileName(parent: parent, namespace: 1, name: name)],
            attributes: [
                standardInformation(attributes: 0x410),
                residentAttribute(
                    type: NTFSAttribute.reparsePointType,
                    instance: 2,
                    value: value
                ),
            ]
        )
    }

    private func residentAttribute(
        type: UInt32,
        instance: UInt16,
        value: [UInt8]
    ) -> NTFSAttribute {
        NTFSAttribute(
            typeCode: type,
            flags: 0,
            instance: instance,
            name: [],
            form: .resident(value: value)
        )
    }

    private func nonresident(
        type: UInt32,
        instance: UInt16,
        name: String = "",
        flags: UInt16 = 0,
        lowestVCN: UInt64 = 0,
        allocated: UInt64,
        fileSize: UInt64,
        totalAllocated: UInt64? = nil,
        runs: [NTFSDataRun]
    ) -> NTFSAttribute {
        let highest = runs.last.map { $0.startingVCN + $0.clusterCount - 1 } ?? UInt64.max
        return NTFSAttribute(
            typeCode: type,
            flags: flags,
            instance: instance,
            name: Array(name.utf16),
            form: .nonresident(NTFSNonresidentAttribute(
                lowestVCN: lowestVCN,
                highestVCN: highest,
                allocatedLength: allocated,
                fileSize: fileSize,
                validDataLength: fileSize,
                totalAllocated: totalAllocated,
                runs: runs
            ))
        )
    }

    private func listEntry(
        type: UInt32,
        lowestVCN: UInt64,
        reference: NTFSFileReference,
        instance: UInt16
    ) -> NTFSAttributeListEntry {
        NTFSAttributeListEntry(
            typeCode: type,
            lowestVCN: lowestVCN,
            segmentReference: reference,
            instance: instance,
            name: []
        )
    }

    private func littleEndian(_ value: UInt32) -> [UInt8] {
        [
            UInt8(truncatingIfNeeded: value),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 24),
        ]
    }

    private func put32(_ value: UInt32, in bytes: inout [UInt8], at offset: Int) {
        for index in 0..<4 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(index * 8))
        }
    }

    private func put16(_ value: UInt16, in bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }
}
