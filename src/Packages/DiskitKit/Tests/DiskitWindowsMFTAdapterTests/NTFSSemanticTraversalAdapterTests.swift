import DiskitScanner
@testable import DiskitWindowsMFT
@testable import DiskitWindowsMFTAdapter
import Testing

@Suite("NTFS semantic traversal adapter")
struct NTFSSemanticTraversalAdapterTests {
    @Test func contiguousDisplayNameDecodingMatchesGenericUTF16Repair() {
        let cases: [([UInt16], [UInt32])] = [
            ([], []),
            ([0x0041, 0x0062], [0x0041, 0x0062]),
            ([0x0061, 0x0000, 0x0062], [0x0061, 0x0000, 0x0062]),
            ([0x0065, 0x0301], [0x0065, 0x0301]),
            ([0xD83D, 0xDE00], [0x1F600]),
            ([0xD800], [0xFFFD]),
            ([0xDC00], [0xFFFD]),
            ([0xD800, 0x0061], [0xFFFD, 0x0061]),
            ([0xD800, 0xD83D, 0xDE00], [0xFFFD, 0x1F600]),
            ([0xDC00, 0xD83D, 0xDE00], [0xFFFD, 0x1F600]),
        ]

        for (units, expectedScalars) in cases {
            let control = decodeNTFSDisplayName(
                units,
                usesContiguousBuffer: false
            )
            let candidate = decodeNTFSDisplayName(
                units,
                usesContiguousBuffer: true
            )
            #expect(candidate == control)
            #expect(candidate.unicodeScalars.map { $0.value } == expectedScalars)
        }
    }

    @Test func richImportMatchesTraversalOracleAndOrdinaryFixture() async throws {
        let root = reference(5, 2)
        let directory = reference(10, 3)
        let hardLinkedFile = reference(20, 4)
        let sparseFile = reference(21, 4)
        let symbolicLink = reference(30, 5)
        let volumeMount = reference(31, 5)
        let cloudFile = reference(32, 5)
        let volumeSerial: UInt64 = 99
        let index = NTFSSemanticIndex(
            nodes: [
                node(root, directory: true, links: 1, bytes: 4_096),
                node(directory, directory: true, links: 1, bytes: 4_096),
                // Includes the unnamed stream plus compressed named-stream
                // allocation; only the unnamed stream's 16,384 counts.
                node(
                    hardLinkedFile,
                    directory: false,
                    links: 2,
                    bytes: 24_576,
                    unnamed: 16_384,
                    extensions: [reference(22, 4)]
                ),
                // Represents physical allocation after sparse runs are excluded.
                node(sparseFile, directory: false, links: 1, bytes: 8_192),
                node(
                    symbolicLink,
                    directory: false,
                    links: 1,
                    bytes: 0,
                    reparse: .symbolicLink(tag: 0xA000_000C)
                ),
                node(
                    volumeMount,
                    directory: true,
                    links: 1,
                    bytes: 4_096,
                    reparse: .volumeMount(tag: 0xA000_0003)
                ),
                // A partly downloaded placeholder: its local clusters count.
                node(
                    cloudFile,
                    directory: false,
                    links: 1,
                    bytes: 4_096,
                    reparse: .cloudOrHSM(tag: 0x9000_001A)
                ),
            ],
            edges: [
                edge(root, directory, "nested", owns: true),
                edge(root, hardLinkedFile, "also.bin", owns: true),
                edge(root, sparseFile, "sparse.bin", owns: true),
                edge(root, symbolicLink, "link", owns: true),
                edge(root, volumeMount, "mounted", owns: true),
                edge(root, cloudFile, "cloud.bin", owns: true),
                edge(directory, hardLinkedFile, "payload.bin", owns: false),
            ]
        )
        let mftAdapter = try NTFSSemanticTraversalAdapter(
            index: index,
            root: root,
            volumeSerialNumber: volumeSerial
        )
        let edgeAttribution = NTFSEdgeMaterializationAttribution()
        let attributedAdapter = try NTFSSemanticTraversalAdapter(
            index: index,
            root: root,
            volumeSerialNumber: volumeSerial,
            edgeAttribution: edgeAttribution,
            usesContiguousDisplayNameDecoding: false
        )
        let contiguousAdapter = try NTFSSemanticTraversalAdapter(
            index: index,
            root: root,
            volumeSerialNumber: volumeSerial,
            edgeAttribution: nil,
            usesContiguousDisplayNameDecoding: true
        )
        let imported = try await scanAndNormalize(
            mftAdapter.importScanRootToken(displayName: "fixture")
        )
        let traversalOracle = try await scanAndNormalize(
            mftAdapter.traversalScanRootToken(displayName: "fixture")
        )
        let attributed = try await scanAndNormalize(
            attributedAdapter.scanRootToken(displayName: "fixture")
        )
        let contiguous = try await scanAndNormalize(
            contiguousAdapter.scanRootToken(displayName: "fixture")
        )
        let ordinary = try await scanAndNormalize(
            ordinaryRichFixture(
                volumeSerial: volumeSerial,
                root: root,
                directory: directory,
                hardLinkedFile: hardLinkedFile
            )
        )

        #expect(imported.state == .completed)
        #expect(imported == traversalOracle)
        #expect(imported == attributed)
        #expect(imported == contiguous)
        #expect(imported == ordinary)
        #expect(edgeAttribution.snapshot().edgeCount == 7)
        #expect(edgeAttribution.snapshot().clockReadCount == 42)
        #expect(imported.nodes.first {
            $0.path == "fixture"
        }?.aggregateBytes == 40_960)
        #expect(imported.nodes.first {
            $0.path == "fixture/cloud.bin"
        }?.reportedBytes == 4_096)
        #expect(imported.issueCount == 1, "Only the mount boundary is an issue.")
        #expect(imported.nodes.first {
            $0.path == "fixture/mounted"
        }?.flags.contains(
            .mountBoundary
        ) == true)
        #expect(imported.nodes.first {
            $0.path == "fixture/payload.bin"
        } == nil)
        #expect(imported.nodes.first {
            $0.path == "fixture/nested/payload.bin"
        }?.flags.contains(.storageReference) == true)
    }

    @Test func placeholderFoldersAreTraversedAndPlaceholdersAreNotIssues() async throws {
        let root = reference(5, 2)
        let cloudFolder = reference(40, 1)
        let downloaded = reference(41, 1)
        let evicted = reference(42, 1)
        let cloud = NTFSReparseState.cloudOrHSM(tag: 0x9000_001A)
        let adapter = try NTFSSemanticTraversalAdapter(
            index: NTFSSemanticIndex(
                nodes: [
                    node(root, directory: true, links: 1, bytes: 0),
                    node(cloudFolder, directory: true, links: 1, bytes: 0, reparse: cloud),
                    node(downloaded, directory: false, links: 1, bytes: 8_192, reparse: cloud),
                    node(evicted, directory: false, links: 1, bytes: 0, reparse: cloud),
                ],
                edges: [
                    edge(root, cloudFolder, "OneDrive", owns: true),
                    edge(cloudFolder, downloaded, "kept.bin", owns: true),
                    edge(cloudFolder, evicted, "online.bin", owns: true),
                ]
            ),
            root: root,
            volumeSerialNumber: 7
        )
        let imported = try await scanAndNormalize(adapter.importScanRootToken(displayName: "fixture"))
        let traversed = try await scanAndNormalize(adapter.traversalScanRootToken(displayName: "fixture"))

        #expect(imported == traversed)
        #expect(imported.state == .completed)
        #expect(imported.issueCount == 0)
        let folder = imported.nodes.first { $0.path == "fixture/OneDrive" }
        #expect(folder?.flags.contains(.dataless) == true)
        #expect(folder?.aggregateBytes == 8_192)
        #expect(folder?.completeness == imported.nodes.first { $0.path == "fixture" }?.completeness)
        #expect(imported.nodes.first { $0.path == "fixture/OneDrive/kept.bin" }?.reportedBytes == 8_192)
        #expect(imported.nodes.first { $0.path == "fixture/OneDrive/online.bin" }?.reportedBytes == 0)
    }

    @Test func importMatchesTraversalWhenLaterHardLinkPathBecomesOwner() async throws {
        let root = reference(5, 2)
        let directory = reference(10, 3)
        let file = reference(20, 4)
        let adapter = try NTFSSemanticTraversalAdapter(
            index: NTFSSemanticIndex(
                nodes: [
                    node(root, directory: true, links: 1, bytes: 0),
                    node(directory, directory: true, links: 1, bytes: 0),
                    node(file, directory: false, links: 2, bytes: 16_384),
                ],
                edges: [
                    edge(root, directory, "00-folder", owns: true),
                    edge(root, file, "zeta.bin", owns: true),
                    edge(directory, file, "alpha.bin", owns: false),
                ]
            ),
            root: root,
            volumeSerialNumber: 7
        )

        let imported = try await scanAndNormalize(
            adapter.importScanRootToken(displayName: "fixture")
        )
        let traversal = try await scanAndNormalize(
            adapter.traversalScanRootToken(displayName: "fixture")
        )

        #expect(imported == traversal)
        #expect(imported.nodes.first {
            $0.path == "fixture/00-folder/alpha.bin"
        }?.contributedBytes == 16_384)
        #expect(imported.nodes.first {
            $0.path == "fixture/zeta.bin"
        }?.storageOwnerPath == "fixture/00-folder/alpha.bin")
        #expect(imported.nodes.reduce(UInt64(0)) {
            $0 + $1.contributedBytes
        } == 16_384)
    }

    @Test func portableScanPreservesAllocationHardLinksAndKinds() async throws {
        let root = reference(5, 2)
        let directory = reference(10, 3)
        let file = reference(20, 4)
        let link = reference(30, 5)
        let index = NTFSSemanticIndex(
            nodes: [
                node(root, directory: true, links: 1, bytes: 4_096),
                node(directory, directory: true, links: 1, bytes: 4_096),
                node(file, directory: false, links: 2, bytes: 8_192),
                node(
                    link,
                    directory: true,
                    links: 1,
                    bytes: 0,
                    reparse: .junction(tag: 0xA000_0003)
                ),
            ],
            edges: [
                edge(root, directory, "nested", owns: true),
                edge(root, file, "also.bin", owns: true),
                edge(root, link, "junction", owns: true),
                edge(directory, file, "payload.bin", owns: false),
            ]
        )
        let adapter = try NTFSSemanticTraversalAdapter(
            index: index,
            root: root,
            volumeSerialNumber: 99
        )
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: adapter.scanRootToken(displayName: "fixture"),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        let issueCount = try await awaitFinished(handle).progress.issueCount
        let summary = try await service.summary(handle.id)
        #expect(summary.nodeCount == 5)
        // The root's 4,096, the folder's index 4,096 and the
        // file's 8,192.
        #expect(summary.root.aggregateBytes == 16_384)
        #expect(issueCount == 0)
    }

    @Test func recallMarkedNonReparseDirectoryRemainsTraversable() async throws {
        let root = reference(5, 2)
        let recalledDirectory = reference(40, 3)
        let recalledFile = reference(41, 3)
        let adapter = try NTFSSemanticTraversalAdapter(
            index: NTFSSemanticIndex(
                nodes: [
                    node(root, directory: true, links: 1, bytes: 0),
                    NTFSSemanticNode(
                        identity: recalledDirectory,
                        isDirectory: true,
                        hardLinkCount: 1,
                        allocatedBytes: 4_096,
                        unnamedDataAllocatedBytes: 0,
                        indexAllocatedBytes: 4_096,
                        logicalBytes: 4_096,
                        fileAttributes: 0x0040_0010,
                        reparseState: .ordinary,
                        extensionRecords: []
                    ),
                    NTFSSemanticNode(
                        identity: recalledFile,
                        isDirectory: false,
                        hardLinkCount: 1,
                        allocatedBytes: 8_192,
                        unnamedDataAllocatedBytes: 8_192,
                        indexAllocatedBytes: 0,
                        logicalBytes: 8_192,
                        fileAttributes: 0x0040_0020,
                        reparseState: .ordinary,
                        extensionRecords: []
                    ),
                ],
                edges: [
                    edge(root, recalledDirectory, "recalled", owns: true),
                    edge(recalledDirectory, recalledFile, "payload", owns: true),
                ]
            ),
            root: root,
            volumeSerialNumber: 1
        )
        let result = try await scanAndNormalize(
            adapter.scanRootToken(displayName: "fixture")
        )
        #expect(result.issueCount == 0)
        #expect(result.nodes.count == 3)
        // Its index is counted, as on the ordinary scan.
        #expect(result.nodes.first {
            $0.path == "fixture/recalled"
        }?.reportedBytes == 4_096)
        #expect(result.nodes.first {
            $0.path == "fixture/recalled/payload"
        }?.reportedBytes == 8_192)
    }

    /// The MFT route counts what the ordinary scan does: no named
    /// stream on an entry without a reparse point, so a file's unnamed data
    /// and a folder's index alone; a reparse point, opened there,
    /// keeps every stream.
    @Test func namedStreamsAreNotCountedButFolderIndexesAre() async throws {
        let root = reference(5, 2)
        let folder = reference(10, 1)
        let streamed = reference(20, 1)
        let reparse = reference(21, 1)
        let index = NTFSSemanticIndex(
            nodes: [
                node(root, directory: true, links: 1, bytes: 8_192),
                // A 4,096-byte index and an 8,192-byte named stream.
                node(folder, directory: true, links: 1, bytes: 12_288, index: 4_096),
                node(streamed, directory: false, links: 1, bytes: 16_384, unnamed: 12_288),
                node(
                    reparse, directory: false, links: 1, bytes: 16_384, unnamed: 12_288,
                    reparse: .metadataOnly(tag: 0x8000_0017)
                ),
            ],
            edges: [
                edge(root, folder, "indexed", owns: true),
                edge(folder, streamed, "streamed.bin", owns: true),
                edge(root, reparse, "reparse.bin", owns: true),
            ]
        )
        let adapter = try NTFSSemanticTraversalAdapter(index: index, root: root, volumeSerialNumber: 3)
        let imported = try await scanAndNormalize(adapter.importScanRootToken(displayName: "fixture"))
        let traversed = try await scanAndNormalize(adapter.traversalScanRootToken(displayName: "fixture"))

        #expect(imported == traversed)
        func reported(_ path: String) -> UInt64?? {
            imported.nodes.first { $0.path == path }.map(\.reportedBytes)
        }
        #expect(reported("fixture") == 8_192)
        #expect(reported("fixture/indexed") == 4_096)
        #expect(reported("fixture/indexed/streamed.bin") == 12_288)
        #expect(reported("fixture/reparse.bin") == 16_384)
        #expect(imported.nodes.first { $0.path == "fixture" }?.aggregateBytes == 40_960)
    }

    /// The root counts as a listed folder does, its index alone, where a
    /// reparse point keeps every stream.
    @Test func theRootCountsItsIndexAlone() async throws {
        let root = reference(5, 2)
        let cases: [(node: NTFSSemanticNode, bytes: UInt64)] = [
            // No named stream; a 12,288-byte one beside the same index; and
            // one on a folder whose index its file record holds.
            (node(root, directory: true, links: 1, bytes: 8_192), 8_192),
            (node(root, directory: true, links: 1, bytes: 20_480, index: 8_192), 8_192),
            (node(root, directory: true, links: 1, bytes: 12_288, index: 0), 0),
            (node(
                root, directory: true, links: 1, bytes: 20_480, index: 8_192,
                reparse: .junction(tag: 0xA000_0003)
            ), 20_480),
        ]
        for (node, bytes) in cases {
            let adapter = try NTFSSemanticTraversalAdapter(
                index: NTFSSemanticIndex(nodes: [node], edges: []), root: root, volumeSerialNumber: 3
            )
            let imported = try await scanAndNormalize(adapter.importScanRootToken(displayName: "fixture"))
            let traversed = try await scanAndNormalize(adapter.traversalScanRootToken(displayName: "fixture"))
            #expect(imported == traversed)
            #expect(imported.nodes.map(\.reportedBytes) == [bytes])
        }
    }

    /// A listed reparse-point folder counts its index plus its named streams,
    /// its index alone without one, as the ordinary scan does.
    @Test func aReparsePointFolderCountsItsIndexAndNamedStreams() async throws {
        let root = reference(5, 2)
        let streamed = reference(10, 1)
        let plain = reference(11, 1)
        let junction = NTFSReparseState.junction(tag: 0xA000_0003)
        let index = NTFSSemanticIndex(
            nodes: [
                node(root, directory: true, links: 1, bytes: 4_096),
                // An 8,192-byte index and a 12,288-byte named stream.
                node(streamed, directory: true, links: 1, bytes: 20_480, index: 8_192, reparse: junction),
                node(plain, directory: true, links: 1, bytes: 8_192, index: 8_192, reparse: junction),
            ],
            edges: [
                edge(root, streamed, "streamed", owns: true),
                edge(root, plain, "plain", owns: true),
            ]
        )
        let adapter = try NTFSSemanticTraversalAdapter(index: index, root: root, volumeSerialNumber: 3)
        let imported = try await scanAndNormalize(adapter.importScanRootToken(displayName: "fixture"))
        let traversed = try await scanAndNormalize(adapter.traversalScanRootToken(displayName: "fixture"))
        #expect(imported == traversed)
        func reported(_ path: String) -> UInt64?? {
            imported.nodes.first { $0.path == path }.map(\.reportedBytes)
        }
        #expect(reported("fixture/streamed") == 20_480)
        #expect(reported("fixture/plain") == 8_192)
    }

    @Test func injectedRootWatchInvalidatesRetainedSnapshot() async throws {
        let root = reference(5, 2)
        let adapter = try NTFSSemanticTraversalAdapter(
            index: NTFSSemanticIndex(
                nodes: [node(root, directory: true, links: 1, bytes: 0)],
                edges: []
            ),
            root: root,
            volumeSerialNumber: 1,
            invalidation: {
                let (events, continuation) = AsyncStream.makeStream(of: Void.self)
                continuation.yield()
                continuation.finish()
                return SnapshotInvalidationSource(events: events, retaining: 0)
            }
        )
        let imported = try await scanAndNormalize(
            adapter.importScanRootToken(displayName: "changed"),
            waitsForInvalidation: true
        )
        let traversal = try await scanAndNormalize(
            adapter.traversalScanRootToken(displayName: "changed"),
            waitsForInvalidation: true
        )
        #expect(imported == traversal)
        #expect(imported.state == .stale)
    }

    @Test func withoutARootWatchTheCompletedSnapshotIsRetained() async throws {
        let root = reference(5, 2)
        let adapter = try NTFSSemanticTraversalAdapter(
            index: NTFSSemanticIndex(
                nodes: [node(root, directory: true, links: 1, bytes: 0)],
                edges: []
            ),
            root: root,
            volumeSerialNumber: 1
        )
        let result = try await scanAndNormalize(
            adapter.scanRootToken(displayName: "stable")
        )
        #expect(result.state == .completed)
    }

    @Test func unsupportedFollowPolicyFailsTypedEnumeration() async throws {
        let root = reference(5, 2)
        let adapter = try NTFSSemanticTraversalAdapter(
            index: NTFSSemanticIndex(
                nodes: [node(root, directory: true, links: 1, bytes: 0)],
                edges: []
            ),
            root: root,
            volumeSerialNumber: 1
        )
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: adapter.scanRootToken(displayName: "unsupported"),
            linkPolicy: .followWithinRoot,
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        let issueCount = try await awaitFinished(handle).progress.issueCount
        #expect(issueCount == 1)
    }

    @Test func edgeWithoutNodeRejectsTheIndex() throws {
        let root = reference(5, 2)
        let missing = reference(77, 1)
        let rootNode = node(root, directory: true, links: 1, bytes: 0)
        for edges in [
            [edge(root, missing, "gone", owns: true)],
            [edge(missing, root, "loop", owns: true)],
        ] {
            #expect(throws: NTFSSemanticTraversalAdapterError.invalidIndex) {
                try NTFSSemanticTraversalAdapter(
                    index: NTFSSemanticIndex(nodes: [rootNode], edges: edges),
                    root: root,
                    volumeSerialNumber: 1
                )
            }
        }
    }

    /// A whole-volume scan takes the unprojected index, so a
    /// same-name pair from a torn live read fails a scan whose tree holds it
    /// and no other.
    @Test func aDuplicateNameFailsOnlyAScanWhoseTreeHoldsIt() throws {
        let root = reference(5, 5)
        let torn = reference(16, 1)
        let other = reference(17, 1)
        func directory(_ number: UInt64, _ parent: NTFSFileReference, _ name: String)
            -> (recordNumber: UInt64, record: NTFSFileRecord)
        {
            var information = [UInt8](repeating: 0, count: 48)
            information[32] = 0x10
            return (number, NTFSFileRecord(
                header: NTFSFileRecordHeader(
                    sequenceNumber: number == 5 ? 5 : 1,
                    hardLinkCount: 1,
                    firstAttributeOffset: 48,
                    flags: NTFSFileRecordHeader.inUseFlag | NTFSFileRecordHeader.directoryFlag,
                    usedSize: 1_024,
                    allocatedSize: 1_024,
                    baseFileRecord: NTFSFileReference(rawValue: 0),
                    recordNumber: UInt32(number)
                ),
                attributes: [NTFSAttribute(
                    typeCode: 0x10, flags: 0, instance: 1, name: [],
                    form: .resident(value: information)
                )],
                fileNames: [NTFSFileName(parent: parent, namespace: 1, name: Array(name.utf16))],
                attributeListEntries: []
            ))
        }
        let index = try NTFSSemanticIndexer.build(records: [
            directory(5, root, "."),
            directory(16, root, "torn"),
            directory(17, root, "other"),
            directory(18, torn, ".metadata-v2"),
            directory(19, torn, ".metadata-v2"),
            directory(20, other, "kept"),
        ])

        _ = try NTFSSemanticTraversalAdapter(index: index, root: other, volumeSerialNumber: 1)
        let duplicate = NTFSSemanticIndexError.duplicateNamespaceEdge(
            parent: torn, name: Array(".metadata-v2".utf16),
            firstChild: reference(18, 1), firstNamespace: 1,
            duplicateChild: reference(19, 1), duplicateNamespace: 1)
        for scanned in [root, torn] {
            #expect(throws: duplicate) {
                try NTFSSemanticTraversalAdapter(index: index, root: scanned, volumeSerialNumber: 1)
            }
        }
    }

    private func reference(_ number: UInt64, _ sequence: UInt16) -> NTFSFileReference {
        NTFSFileReference(rawValue: number | UInt64(sequence) << 48)
    }

    private func node(
        _ identity: NTFSFileReference,
        directory: Bool,
        links: UInt16,
        bytes: UInt64,
        unnamed: UInt64? = nil,
        index: UInt64? = nil,
        reparse: NTFSReparseState = .ordinary,
        extensions: [NTFSFileReference] = []
    ) -> NTFSSemanticNode {
        NTFSSemanticNode(
            identity: identity,
            isDirectory: directory,
            hardLinkCount: links,
            allocatedBytes: bytes,
            // A folder has no unnamed data stream; a file's bytes are all
            // unnamed data unless given.
            unnamedDataAllocatedBytes: unnamed ?? (directory ? 0 : bytes),
            // A folder's bytes are all index unless given; a file has none.
            indexAllocatedBytes: index ?? (directory ? bytes : 0),
            logicalBytes: bytes,
            fileAttributes: directory ? 0x10 : 0x20,
            reparseState: reparse,
            extensionRecords: extensions
        )
    }

    private func edge(
        _ parent: NTFSFileReference,
        _ child: NTFSFileReference,
        _ name: String,
        owns: Bool
    ) -> NTFSSemanticEdge {
        NTFSSemanticEdge(
            parent: parent,
            child: child,
            name: Array(name.utf16),
            namespace: 1,
            ownsAllocation: owns
        )
    }

    private func ordinaryRichFixture(
        volumeSerial: UInt64,
        root: NTFSFileReference,
        directory: NTFSFileReference,
        hardLinkedFile: NTFSFileReference
    ) -> ScanRootToken {
        let scope = VolumeScopeID(high: volumeSerial, low: 0)
        // Listed with none, the folder measures its 4,096-byte index when
        // it is listed, as the ordinary NTFS scan does.
        let nested = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(record: Self.ordinaryRecord(
                    "payload.bin",
                    kind: .regularFile,
                    bytes: 16_384,
                    identity: Self.ordinaryIdentity(
                        scope: scope,
                        reference: hardLinkedFile
                    )
                )),
            ], measuredBytes: 4_096)
        }
        let top = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(
                    record: Self.ordinaryRecord(
                        "nested",
                        kind: .directory,
                        bytes: 0,
                        identity: Self.ordinaryIdentity(
                            scope: scope,
                            reference: directory
                        )
                    ),
                    directory: nested,
                    traversalIdentity: Self.ordinaryIdentity(
                        scope: scope,
                        reference: directory
                    )
                ),
                TraversalEntry(record: Self.ordinaryRecord(
                    "also.bin",
                    kind: .regularFile,
                    bytes: 16_384,
                    identity: Self.ordinaryIdentity(
                        scope: scope,
                        reference: hardLinkedFile
                    )
                )),
                TraversalEntry(record: Self.ordinaryRecord(
                    "sparse.bin",
                    kind: .regularFile,
                    bytes: 8_192
                )),
                TraversalEntry(record: Self.ordinaryRecord(
                    "link",
                    kind: .symbolicLink,
                    bytes: 0
                )),
                TraversalEntry(
                    record: Self.ordinaryRecord(
                        "mounted",
                        kind: .directory,
                        bytes: 4_096,
                        identity: Self.ordinaryIdentity(
                            scope: scope,
                            reference: NTFSFileReference(
                                rawValue: 31 | UInt64(5) << 48
                            )
                        ),
                        flags: [.mountBoundary]
                    ),
                    issues: [.mountBoundary]
                ),
                TraversalEntry(
                    record: Self.ordinaryRecord(
                        "cloud.bin",
                        kind: .regularFile,
                        bytes: 4_096,
                        flags: [.dataless]
                    )
                ),
            ])
        }
        return ScanRootToken {
            ResolvedScanRoot(
                record: Self.ordinaryRecord(
                    "fixture",
                    kind: .directory,
                    bytes: 4_096,
                    identity: Self.ordinaryIdentity(
                        scope: scope,
                        reference: root
                    )
                ),
                directory: top,
                metric: .allocatedBytes,
                mediaClass: .localUnknown,
                traversalIdentity: Self.ordinaryIdentity(
                    scope: scope,
                    reference: root
                )
            )
        }
    }

    private static func ordinaryIdentity(
        scope: VolumeScopeID,
        reference: NTFSFileReference
    ) -> StorageIdentity {
        .hardLink(StorageObjectKey(
            scope: scope,
            object: reference.rawValue
        ))
    }

    private static func ordinaryRecord(
        _ name: String,
        kind: NodeKind,
        bytes: UInt64?,
        identity: StorageIdentity? = nil,
        flags: NodeFlags = []
    ) -> DiscoveredEntry {
        DiscoveredEntry(
            displayName: name,
            comparisonName: utf16LittleEndian(name),
            kind: kind,
            reportedBytes: bytes,
            storageIdentity: identity,
            flags: flags
        )
    }

    /// Waits for the scan's terminal event and, when `untilInvalidation`, for
    /// the invalidation after it; returns a `.finished` terminal and throws on
    /// any other terminal, a stream end, or `timeout` across both waits.
    private func awaitFinished(
        _ handle: ScanHandle,
        untilInvalidation: Bool = false,
        timeout: Duration = .seconds(30)
    ) async throws -> ScanFinished {
        let consumer = Task { () -> (terminal: ScanEvent?, invalidated: Bool) in
            var terminal: ScanEvent?
            for await event in handle.events {
                switch event {
                case .finished, .cancelled, .failed:
                    terminal = event
                    // Only a completed scan is monitored for invalidation.
                    guard untilInvalidation, case .finished = event else {
                        return (terminal, false)
                    }
                case .snapshotInvalidated where terminal != nil:
                    return (terminal, true)
                case .started, .changed, .snapshotInvalidated:
                    continue
                }
            }
            return (terminal, false)
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            consumer.cancel()
        }
        let (terminal, invalidated) = await consumer.value
        timer.cancel()
        guard case let .finished(finished)? = terminal else {
            throw TerminalWaitError.notFinished(terminal, timedOut: consumer.isCancelled)
        }
        guard !untilInvalidation || invalidated else {
            throw TerminalWaitError.noInvalidation(timedOut: consumer.isCancelled)
        }
        return finished
    }

    private func scanAndNormalize(
        _ root: ScanRootToken,
        waitsForInvalidation: Bool = false
    ) async throws -> NormalizedScan {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: root,
            progress: ProgressPolicy(emitsChangeNotices: false),
            maximumConcurrentDirectories: 1
        ))
        let finished = try await awaitFinished(
            handle,
            untilInvalidation: waitsForInvalidation
        )
        let issueCount = finished.progress.issueCount
        let issueCounts = finished.progress.issueCounts
        let warnings = finished.warnings
        let summary = try await service.summary(handle.id)
        let page = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 64
        ))
        let byID = Dictionary(uniqueKeysWithValues: page.items.map {
            ($0.record.id, $0)
        })
        func path(for item: HierarchyItem) -> String {
            guard let parent = item.record.parent,
                  let parentItem = byID[parent]
            else {
                return item.displayName
            }
            return path(for: parentItem) + "/" + item.displayName
        }
        let paths = Dictionary(uniqueKeysWithValues: page.items.map {
            ($0.record.id, path(for: $0))
        })
        let nodes = page.items.map { item in
            NormalizedNode(
                path: paths[item.record.id] ?? item.displayName,
                kind: item.record.kind,
                reportedBytes: item.record.reportedBytes,
                contributedBytes: item.record.contributedBytes,
                aggregateBytes: item.record.aggregateBytes,
                completeness: item.record.completeness,
                lifecycle: item.record.lifecycle,
                flags: item.record.flags,
                storageOwnerPath: item.record.storageOwner.flatMap { paths[$0] }
            )
        }.sorted { $0.path < $1.path }
        let list = try await service.listPage(ListQuery(
            scan: handle.id,
            representedNodes: page.items.map(\.record.id),
            sort: [ListSortDescriptor(.name, ascending: true)],
            pageSize: 1_000
        ))
        let listSignature = list.items.map {
            "\(paths[$0.record.id] ?? $0.displayName):\($0.record.aggregateBytes)"
        }
        let presentation = try await service.presentation(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 64,
            listPageSize: 1_000
        )
        let rankedSignature = presentation.listEntries.map { entry in
            switch entry {
            case let .item(item):
                return "item:\(paths[item.record.id] ?? item.displayName):"
                    + "\(item.record.aggregateBytes)"
            case let .smallObjectAggregate(item):
                return "aggregate:\(paths[item.parent] ?? "?"):"
                    + "\(item.memberCount):\(item.bytes)"
            }
        }
        let rootDetails = try await service.details(
            scan: handle.id,
            node: NodeID(rawValue: 0)
        )
        let inspectionUnavailable: Bool
        do {
            _ = try await service.inspectionTarget(
                scan: handle.id,
                node: NodeID(rawValue: 0)
            )
            inspectionUnavailable = false
        } catch QueryError.inspectionTargetUnavailable {
            inspectionUnavailable = true
        } catch {
            throw error
        }
        return NormalizedScan(
            state: summary.state,
            issueCount: issueCount,
            issueCounts: issueCounts,
            warnings: warnings,
            nodes: nodes,
            listSignature: listSignature,
            rankedSignature: rankedSignature,
            rootDetailsName: rootDetails.displayName,
            inspectionUnavailable: inspectionUnavailable
        )
    }

    private static func utf16LittleEndian(_ value: String) -> [UInt8] {
        value.utf16.flatMap {
            [
                UInt8(truncatingIfNeeded: $0),
                UInt8(truncatingIfNeeded: $0 >> 8),
            ]
        }
    }
}

private enum TerminalWaitError: Error {
    /// The terminal that arrived instead of `.finished`, or nil when none
    /// arrived before the stream ended or the wait timed out.
    case notFinished(ScanEvent?, timedOut: Bool)
    case noInvalidation(timedOut: Bool)
}

private struct NormalizedScan: Equatable {
    let state: CoreScanState
    let issueCount: UInt64
    let issueCounts: [ScanIssueCount]
    let warnings: [EntryIssue]
    let nodes: [NormalizedNode]
    let listSignature: [String]
    let rankedSignature: [String]
    let rootDetailsName: String
    let inspectionUnavailable: Bool
}

private struct NormalizedNode: Equatable {
    let path: String
    let kind: NodeKind
    let reportedBytes: UInt64?
    let contributedBytes: UInt64
    let aggregateBytes: UInt64
    let completeness: AggregateCompleteness
    let lifecycle: NodeLifecycle
    let flags: NodeFlags
    let storageOwnerPath: String?
}
