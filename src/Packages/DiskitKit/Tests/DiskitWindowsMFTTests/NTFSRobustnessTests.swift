import Testing
@testable import DiskitWindowsMFT

/// Retry policy, cancellation and deep namespaces in the MFT index.
@Suite("NTFS robustness")
struct NTFSRobustnessTests {
    @Test func transientInconsistenciesAreRetriedAndOthersFailAtOnce() throws {
        let duplicate = NTFSSemanticIndexError.duplicateNamespaceEdge(
            parent: reference(5, 5), name: Array(".metadata-v2-tmp".utf16),
            firstChild: reference(40, 1), firstNamespace: 1,
            duplicateChild: reference(41, 1), duplicateNamespace: 1)

        // A busy volume: the second read is consistent.
        var attempts = 0
        let value = try NTFSTransientInconsistency.retrying { attempt in
            attempts = attempt
            if attempt == 1 { throw duplicate }
            return 42
        }
        #expect(value == 42)
        #expect(attempts == 2)

        // Still inconsistent after three reads: the last error stands.
        attempts = 0
        #expect(throws: duplicate) {
            try NTFSTransientInconsistency.retrying { attempt -> Int in
                attempts = attempt
                throw duplicate
            }
        }
        #expect(attempts == NTFSTransientInconsistency.maximumAttempts)

        // Structural corruption is not retried.
        attempts = 0
        #expect(throws: NTFSSemanticIndexError.arithmeticOverflow(reference(9, 1))) {
            try NTFSTransientInconsistency.retrying { attempt -> Int in
                attempts = attempt
                throw NTFSSemanticIndexError.arithmeticOverflow(reference(9, 1))
            }
        }
        #expect(attempts == 1)

        // Nor is a cancelled scan.
        attempts = 0
        #expect(throws: duplicate) {
            try NTFSTransientInconsistency.retrying(isCancelled: { true }) { attempt -> Int in
                attempts = attempt
                throw duplicate
            }
        }
        #expect(attempts == 1)

        #expect(NTFSTransientInconsistency.isTransient(
            NTFSNativeMFTReadError.recordParse(recordNumber: 3, error: .invalidUpdateSequence)))
        #expect(!NTFSTransientInconsistency.isTransient(
            NTFSNativeMFTReadError.recordParse(recordNumber: 3, error: .invalidSignature)))
        #expect(NTFSTransientInconsistency.isTransient(
            NTFSSemanticIndexError.missingNamespaceParent(child: reference(7, 1), parent: reference(8, 1))))
        #expect(!NTFSTransientInconsistency.isTransient(NTFSSemanticIndexError.duplicateRecord(4)))
    }

    /// A live read can catch a file replaced by rename, leaving its
    /// old and new records both named in one directory. Only a query whose
    /// tree holds that directory fails.
    @Test func aDuplicateNameFailsOnlyAQueryWhoseTreeHoldsIt() throws {
        let index = try NTFSSemanticIndexer.build(records: tornRename())
        let root = reference(5, 5)
        let torn = reference(16, 1)
        let other = reference(17, 1)

        // Elsewhere on the volume: resolved and projected as usual.
        #expect(try index.resolve(from: root, components: [Array("other".utf16)]) == other)
        let projected = try index.projectedIndex(root: other)
        #expect(projected.nodes.map(\.identity) == [other, reference(20, 1)])
        #expect(projected.edges.map(\.child) == [reference(20, 1)])

        // Inside the queried tree: fails, naming the directory, the name and
        // both records.
        let duplicate = NTFSSemanticIndexError.duplicateNamespaceEdge(
            parent: torn, name: Array(".metadata-v2".utf16),
            firstChild: reference(18, 1), firstNamespace: 1,
            duplicateChild: reference(19, 1), duplicateNamespace: 1)
        #expect(throws: duplicate) { try index.projectedIndex(root: torn) }
        #expect(throws: duplicate) { try index.subtree(root: root) }
        #expect(throws: NTFSSemanticIndexError.ambiguousPathComponent(
            parent: torn, name: Array(".metadata-v2".utf16))) {
            try index.resolve(from: root, components: [Array("torn".utf16), Array(".metadata-v2".utf16)])
        }
    }

    @Test func aDeepNamespaceBuildsAndProjectsIteratively() throws {
        let depth = 70_000
        let index = try NTFSSemanticIndexer.build(records: chain(depth: depth))
        #expect(index.nodes.count == depth + 1)
        // The folder at depth / 2 and everything below it.
        let middle = reference(UInt64(16 + depth / 2), 1)
        let projected = try index.projectedIndex(root: middle)
        #expect(projected.nodes.count == depth - depth / 2)
        #expect(projected.edges.count == depth - depth / 2 - 1)
    }

    @Test func cancellationStopsTheBuildValidationAndProjection() throws {
        let records = chain(depth: 70_000)
        #expect(throws: CancellationError.self) {
            try NTFSSemanticIndexer.buildWithTimings(
                compactRecords: records.map { CompactRecord(recordNumber: $0.recordNumber, record: $0.record) },
                bytesPerCluster: nil,
                avoidsCommonAttributeCopy: true,
                isCancelled: { true })
        }
        let index = try NTFSSemanticIndexer.build(records: records)
        #expect(throws: CancellationError.self) { try index.validateAcyclic(isCancelled: { true }) }
        #expect(throws: CancellationError.self) {
            try index.projectedIndex(root: reference(16, 1), isCancelled: { true })
        }

        // Cancelled partway: later checkpoints stop the build too.
        var calls = 0
        #expect(throws: CancellationError.self) {
            try NTFSSemanticIndexer.buildWithTimings(
                compactRecords: records.map { CompactRecord(recordNumber: $0.recordNumber, record: $0.record) },
                bytesPerCluster: nil,
                avoidsCommonAttributeCopy: true,
                isCancelled: { calls += 1; return calls > 4 })
        }
        #expect(calls > 1)
    }

    /// The root (record 5) and `depth` nested directories, 16, 17, … each
    /// inside the previous one.
    private func chain(depth: Int) -> [(recordNumber: UInt64, record: NTFSFileRecord)] {
        var records = [(UInt64(5), directory(number: 5, sequence: 5, parent: reference(5, 5), name: "."))]
        var parent = reference(5, 5)
        for offset in 0..<depth {
            let number = UInt64(16 + offset)
            records.append((number, directory(number: UInt32(number), sequence: 1, parent: parent, name: "d\(offset)")))
            parent = reference(number, 1)
        }
        return records
    }

    /// The root (record 5) holding `torn` (16) and `other` (17); `torn` holds
    /// records 18 and 19, both named `.metadata-v2`, and `other` holds `kept`
    /// (20).
    private func tornRename() -> [(recordNumber: UInt64, record: NTFSFileRecord)] {
        let root = reference(5, 5)
        return [
            (5, directory(number: 5, sequence: 5, parent: root, name: ".")),
            (16, directory(number: 16, sequence: 1, parent: root, name: "torn")),
            (17, directory(number: 17, sequence: 1, parent: root, name: "other")),
            (18, directory(number: 18, sequence: 1, parent: reference(16, 1), name: ".metadata-v2")),
            (19, directory(number: 19, sequence: 1, parent: reference(16, 1), name: ".metadata-v2")),
            (20, directory(number: 20, sequence: 1, parent: reference(17, 1), name: "kept")),
        ]
    }

    private func reference(_ number: UInt64, _ sequence: UInt16) -> NTFSFileReference {
        NTFSFileReference(rawValue: number | UInt64(sequence) << 48)
    }

    private func directory(number: UInt32, sequence: UInt16, parent: NTFSFileReference, name: String) -> NTFSFileRecord {
        var information = [UInt8](repeating: 0, count: 48)
        information[32] = 0x10
        return NTFSFileRecord(
            header: NTFSFileRecordHeader(
                sequenceNumber: sequence,
                hardLinkCount: 1,
                firstAttributeOffset: 48,
                flags: NTFSFileRecordHeader.inUseFlag | NTFSFileRecordHeader.directoryFlag,
                usedSize: 1_024,
                allocatedSize: 1_024,
                baseFileRecord: NTFSFileReference(rawValue: 0),
                recordNumber: number
            ),
            attributes: [NTFSAttribute(
                typeCode: 0x10,
                flags: 0,
                instance: 1,
                name: [],
                form: .resident(value: information)
            )],
            fileNames: [NTFSFileName(parent: parent, namespace: 1, name: Array(name.utf16))],
            attributeListEntries: []
        )
    }
}
