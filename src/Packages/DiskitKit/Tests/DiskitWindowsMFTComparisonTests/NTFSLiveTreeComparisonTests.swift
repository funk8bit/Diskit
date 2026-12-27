import DiskitScanner
@testable import DiskitWindowsMFTComparison
import Testing

@Suite("NTFS normalized live-tree signature")
struct NTFSLiveTreeComparisonTests {
    @Test func sha256MatchesPublishedVector() {
        #expect(NTFSLiveTreeComparison.sha256ForTesting(
            Array("abc".utf8)
        ) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    // The empty message and the 56- and 112-byte published vectors, whose
    // padding spills into a second block.
    @Test func sha256MatchesPublishedMultiBlockVectors() {
        #expect(NTFSLiveTreeComparison.sha256ForTesting([]) ==
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(NTFSLiveTreeComparison.sha256ForTesting(Array(
            "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8
        )) == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(NTFSLiveTreeComparison.sha256ForTesting(Array(
            ("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmn" +
                "hijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu").utf8
        )) == "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1")
    }

    // The signature's byte encoding (names, bytes, flags, completeness and
    // issue counts) is fixed: this digest predates the 2026-12-10 change to
    // how the hash is fed.
    @Test func signatureDigestKeepsItsEncoding() async throws {
        let issue = try await NTFSLiveTreeComparison.normalizedSignature(
            for: fixtureRootWithIssue()
        )
        #expect(issue.digest ==
            "cfab0a1132fb768cc926bc7dc7d5dd800cd78a6ee340eb880d308456adc053b3")
    }

    @Test func equivalentTreesIgnoreDiscoveryOrder() async throws {
        let first = try await NTFSLiveTreeComparison.normalizedSignature(
            for: fixtureRoot(reversed: false, changedBytes: false)
        )
        let second = try await NTFSLiveTreeComparison.normalizedSignature(
            for: fixtureRoot(reversed: true, changedBytes: false)
        )
        #expect(first.contentMatchesKey == second.contentMatchesKey)
        #expect(first.nodeCount == 3)
        #expect(first.allocatedBytes == 12_288)
    }

    @Test func signatureCoversBytesAndTerminalIssues() async throws {
        let baseline = try await NTFSLiveTreeComparison.normalizedSignature(
            for: fixtureRoot(reversed: false, changedBytes: false)
        )
        let changed = try await NTFSLiveTreeComparison.normalizedSignature(
            for: fixtureRoot(reversed: false, changedBytes: true)
        )
        let issue = try await NTFSLiveTreeComparison.normalizedSignature(
            for: fixtureRootWithIssue()
        )
        #expect(baseline.digest != changed.digest)
        #expect(baseline.digest != issue.digest)
        #expect(issue.terminalIssueCount == 1)
        #expect(issue.terminalIssueCounts == [
            ScanIssueCount(category: .permissionDenied, count: 1),
        ])
    }

    // A scan that ends `.failed` or `.cancelled` must end the signature with
    // that reason; `boundedSignature` turns an ignored terminal into a
    // `missingTerminalResult` after its bound instead of a hung test.

    @Test func throwingRootEndsTheSignatureWithTheScanError() async {
        let root = ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "gone",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: TraversalDirectory { _, _ in
                    throw TraversalEnumerationFailure(issue: .vanishedOrReplaced)
                },
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }
        await #expect(throws: NTFSLiveTreeComparisonError.scanFailed(
            scan: .standalone,
            error: .rootLost
        )) {
            try await boundedSignature(root)
        }
    }

    @Test func importFailureEndsTheSignatureWithTheScanError() async {
        struct ImportFailure: Error {}
        await #expect(throws: NTFSLiveTreeComparisonError.scanFailed(
            scan: .standalone,
            error: .adapterInvariant
        )) {
            try await boundedSignature(importRoot { throw ImportFailure() })
        }
    }

    @Test func cancelledScanEndsTheSignatureWithTheReason() async {
        await #expect(throws: NTFSLiveTreeComparisonError.scanCancelled(
            scan: .standalone,
            reason: .requested
        )) {
            try await boundedSignature(importRoot { throw CancellationError() })
        }
    }

    // Siblings 0xD800 and 0xDC00 both display as U+FFFD; their rows and the
    // digest follow the raw names.

    @Test func repairedNameSiblingsKeepSeparateRows() async throws {
        let tree = try await NTFSLiveTreeComparison.normalizedTree(
            for: repairedNameRoot(reversed: false, secondName: highSurrogate),
            scan: .standalone
        )
        #expect(tree.rows.count == 3)
        let low = tree.rows[pathKey(lowSurrogate)]
        let high = tree.rows[pathKey(highSurrogate)]
        #expect(low?.description.contains("reported=4096") == true)
        #expect(high?.description.contains("reported=8192") == true)
        #expect(low?.displayPath == "./\u{FFFD}")
        #expect(high?.displayPath == "./\u{FFFD}")
        #expect(tree.rows[[]]?.displayPath == ".")
    }

    @Test func reversedDiscoveryOfRepairedNamesKeepsTheDigest() async throws {
        let forward = try await NTFSLiveTreeComparison.normalizedTree(
            for: repairedNameRoot(reversed: false, secondName: highSurrogate),
            scan: .standalone
        )
        let reversed = try await NTFSLiveTreeComparison.normalizedTree(
            for: repairedNameRoot(reversed: true, secondName: highSurrogate),
            scan: .standalone
        )
        #expect(forward.signature.digest == reversed.signature.digest)
        #expect(reversed.rows[pathKey(lowSurrogate)]?.description
            .contains("reported=4096") == true)
        #expect(reversed.rows[pathKey(highSurrogate)]?.description
            .contains("reported=8192") == true)
    }

    @Test func changedRawNameChangesTheDigest() async throws {
        let baseline = try await NTFSLiveTreeComparison.normalizedSignature(
            for: repairedNameRoot(reversed: false, secondName: highSurrogate)
        )
        // 0xDBFF also displays as U+FFFD: only the raw name changed.
        let changed = try await NTFSLiveTreeComparison.normalizedSignature(
            for: repairedNameRoot(reversed: false, secondName: [0xFF, 0xDB])
        )
        #expect(baseline.nodeCount == changed.nodeCount)
        #expect(baseline.allocatedBytes == changed.allocatedBytes)
        #expect(baseline.digest != changed.digest)
    }

    @Test func siblingsSharingARawNameAreRefused() async {
        let root = rootToken(entries: [
            TraversalEntry(record: DiscoveredEntry(
                displayName: "first",
                comparisonName: [7],
                kind: .regularFile,
                reportedBytes: 4_096
            )),
            TraversalEntry(record: DiscoveredEntry(
                displayName: "second",
                comparisonName: [7],
                kind: .regularFile,
                reportedBytes: 8_192
            )),
        ])
        do {
            _ = try await NTFSLiveTreeComparison.normalizedSignature(for: root)
            Issue.record("siblings sharing a raw name were not refused")
        } catch let NTFSLiveTreeComparisonError.duplicatePath(path) {
            #expect(path == "./first" || path == "./second")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    private let lowSurrogate: [UInt8] = [0x00, 0xDC]
    private let highSurrogate: [UInt8] = [0x00, 0xD8]

    /// The promised key: per component below the root, the byte count as a
    /// little-endian UInt64, then the raw bytes.
    private func pathKey(_ components: [UInt8]...) -> [UInt8] {
        components.flatMap { name in
            (0..<8).map { UInt8(truncatingIfNeeded: UInt64(name.count) >> ($0 * 8)) }
                + name
        }
    }

    private func repairedNameRoot(
        reversed: Bool,
        secondName: [UInt8]
    ) -> ScanRootToken {
        let entries = [
            TraversalEntry(record: DiscoveredEntry(
                displayName: "\u{FFFD}",
                comparisonName: lowSurrogate,
                kind: .regularFile,
                reportedBytes: 4_096
            )),
            TraversalEntry(record: DiscoveredEntry(
                displayName: "\u{FFFD}",
                comparisonName: secondName,
                kind: .regularFile,
                reportedBytes: 8_192
            )),
        ]
        return rootToken(entries: reversed ? Array(entries.reversed()) : entries)
    }

    /// A root whose scanner-owned tree import runs `load`.
    private func importRoot(
        _ load: @escaping @Sendable () async throws -> ScannerTreeImport?
    ) -> ScanRootToken {
        ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "import",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: TraversalDirectory { _, _ in
                    TraversalEnumeration(entries: [])
                },
                metric: .allocatedBytes,
                mediaClass: .localUnknown,
                treeImportSource: ScannerTreeImportSource { _, _ in
                    try await load()
                }
            )
        }
    }

    /// Cancels the signature after `timeout`, so a scan whose terminal the
    /// comparison ignores ends the test instead of hanging it.
    private func boundedSignature(
        _ root: ScanRootToken,
        timeout: Duration = .seconds(30)
    ) async throws -> NTFSNormalizedTreeSignature {
        let work = Task {
            try await NTFSLiveTreeComparison.normalizedSignature(for: root)
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            work.cancel()
        }
        defer { timer.cancel() }
        return try await work.value
    }

    private func fixtureRoot(
        reversed: Bool,
        changedBytes: Bool
    ) -> ScanRootToken {
        let entries = [
            TraversalEntry(record: DiscoveredEntry(
                displayName: "alpha.bin",
                comparisonName: [1],
                kind: .regularFile,
                reportedBytes: changedBytes ? 8_192 : 4_096
            )),
            TraversalEntry(record: DiscoveredEntry(
                displayName: "beta.bin",
                comparisonName: [2],
                kind: .regularFile,
                reportedBytes: 8_192
            )),
        ]
        let ordered = reversed ? Array(entries.reversed()) : entries
        return rootToken(entries: ordered)
    }

    private func fixtureRootWithIssue() -> ScanRootToken {
        rootToken(
            entries: [
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "alpha.bin",
                        kind: .regularFile,
                        reportedBytes: 4_096,
                        flags: [.inaccessible]
                    ),
                    issues: [.permissionDenied]
                ),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "beta.bin",
                    kind: .regularFile,
                    reportedBytes: 8_192
                )),
            ]
        )
    }

    private func rootToken<S: Sequence>(
        entries: S
    ) -> ScanRootToken where S.Element == TraversalEntry {
        let retainedEntries = Array(entries)
        return ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "fixture",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: TraversalDirectory { _, _ in
                    TraversalEnumeration(entries: retainedEntries)
                },
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }
    }
}
