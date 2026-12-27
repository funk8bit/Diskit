import DiskitScanner
import Foundation
import XCTest

final class ScanServiceTests: XCTestCase {
    func testFileTypeCanonicalizationIsConservativeAndDeterministic() {
        let aliases: [String: String] = [
            "photo.JPG": "jpg",
            "photo.jpeg": "jpg",
            "photo.JpE": "jpg",
            "scan.tif": "tiff",
            "scan.TIFF": "tiff",
            "page.htm": "html",
            "page.HTML": "html",
            "config.yml": "yaml",
            "config.YAML": "yaml",
            "clip.mpg": "mpeg",
            "clip.MPEG": "mpeg",
            "clip.mpe": "mpeg",
            "notes.md": "markdown",
            "notes.MARKDOWN": "markdown",
        ]
        for (basename, expected) in aliases {
            XCTAssertEqual(
                FileTypeCanonicalizer.canonicalType(forBasename: basename),
                expected,
                basename
            )
        }
        XCTAssertEqual(
            FileTypeCanonicalizer.canonicalType(forBasename: "archive.TAR.GZ"),
            "gz"
        )
        XCTAssertEqual(
            FileTypeCanonicalizer.canonicalType(forBasename: ".profile"),
            "no type"
        )
        XCTAssertEqual(
            FileTypeCanonicalizer.canonicalType(forBasename: ".photo.jpg"),
            "no type"
        )
        XCTAssertEqual(
            FileTypeCanonicalizer.canonicalType(forBasename: "trailing."),
            "no type"
        )
        XCTAssertEqual(
            FileTypeCanonicalizer.canonicalType(forBasename: "README"),
            "no type"
        )
        XCTAssertEqual(
            FileTypeCanonicalizer.canonicalType(forBasename: ""),
            "no type"
        )
        XCTAssertEqual(
            FileTypeCanonicalizer.canonicalType(forBasename: "report.docx"),
            "docx"
        )
        XCTAssertEqual(
            FileTypeCanonicalizer.canonicalType(forBasename: "report.doc"),
            "doc"
        )
    }

    /// A listed folder's measured bytes replace those its entry was reported
    /// with, moving its own and its ancestors' totals by the difference, up
    /// or down, also for a folder with no children; a folder listed without
    /// a measurement keeps its value.
    func testListedFolderMeasuredBytesMoveItsAncestorsByTheDifference() async throws {
        @Sendable func folder(_ name: String, reported: UInt64, _ directory: TraversalDirectory) -> TraversalEntry {
            TraversalEntry(
                record: DiscoveredEntry(displayName: name, kind: .directory, reportedBytes: reported),
                directory: directory
            )
        }
        let inner = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(record: DiscoveredEntry(displayName: "file", kind: .regularFile, reportedBytes: 10)),
            ], measuredBytes: 4_096)
        }
        let outer = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [folder("inner", reported: 100, inner)], measuredBytes: 1_000)
        }
        let empty = TraversalDirectory { _, _ in TraversalEnumeration(entries: [], measuredBytes: 300) }
        let kept = TraversalDirectory { _, _ in TraversalEnumeration(entries: []) }
        let root = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                folder("outer", reported: 5_000, outer),
                folder("empty", reported: 0, empty),
                folder("kept", reported: 7, kept),
            ])
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 1),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }))
        _ = await collect(handle.events)
        let projection = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 3
        ))
        func record(_ name: String) throws -> NodeRecord {
            try XCTUnwrap(projection.items.first { $0.displayName == name }?.record, name)
        }
        XCTAssertEqual(try record("inner").reportedBytes, 4_096)
        XCTAssertEqual(try record("inner").aggregateBytes, 4_106)
        XCTAssertEqual(try record("outer").reportedBytes, 1_000)
        XCTAssertEqual(try record("outer").aggregateBytes, 5_106)
        XCTAssertEqual(try record("empty").aggregateBytes, 300)
        XCTAssertEqual(try record("kept").aggregateBytes, 7)
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.root.aggregateBytes, 1 + 5_106 + 300 + 7)
    }

    func testFileTypeHistogramConservesOwnedBytesAndUsesCompleteGraphRootScope() async throws {
        let hardLinkIdentity = StorageIdentity.hardLink(StorageObjectKey(
            scope: VolumeScopeID(low: 91),
            object: 7
        ))
        let nested = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "inside.JPEG",
                    kind: .regularFile,
                    reportedBytes: 60
                )),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "directory.with.type",
                    kind: .directory,
                    reportedBytes: 999
                )),
            ])
        }
        let root = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "page.HTML",
                    kind: .regularFile,
                    reportedBytes: 100
                )),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: ".hidden",
                    kind: .regularFile,
                    reportedBytes: 20
                )),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "trailing.",
                    kind: .regularFile,
                    reportedBytes: 30
                )),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "README",
                    kind: .regularFile,
                    reportedBytes: 40
                )),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "archive.TAR.GZ",
                    kind: .regularFile,
                    reportedBytes: 50
                )),
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "nested",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: nested
                ),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "z-owner.jpeg",
                    kind: .regularFile,
                    reportedBytes: 70,
                    storageIdentity: hardLinkIdentity
                )),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "a-owner.TXT",
                    kind: .regularFile,
                    reportedBytes: 70,
                    storageIdentity: hardLinkIdentity
                )),
            ])
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }))
        _ = await collect(handle.events)

        let initialDiagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(initialDiagnostics.completedCount, 0)
        XCTAssertEqual(initialDiagnostics.inFlightCount, 0)
        XCTAssertEqual(initialDiagnostics.aggregationCount, 0)
        let projection = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        ))
        let nestedNode = try XCTUnwrap(
            projection.items.first { $0.displayName == "nested" }?.record.id
        )
        let result = try await service.fileTypeHistogram(FileTypeQuery(
            scan: handle.id,
            root: NodeID(rawValue: 0),
            representedNodes: [NodeID(rawValue: 0), nestedNode]
        ))

        XCTAssertEqual(result.totalAllocatedBytes, 370)
        XCTAssertEqual(result.rows, [
            FileTypeRow(type: "html", allocatedBytes: 100),
            FileTypeRow(type: "no type", allocatedBytes: 90),
            FileTypeRow(type: "txt", allocatedBytes: 70),
            FileTypeRow(type: "jpg", allocatedBytes: 60),
            FileTypeRow(type: "gz", allocatedBytes: 50),
        ])
        XCTAssertEqual(
            result.rows.reduce(0) { $0 + $1.allocatedBytes },
            result.totalAllocatedBytes
        )
        XCTAssertEqual(
            result.rows.reduce(0.0) {
                $0 + $1.percentage(of: result.totalAllocatedBytes)
            },
            100,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            result.regionMappings.first { $0.node == nestedNode }?.types,
            ["jpg"]
        )
        XCTAssertEqual(
            result.regionMappings.first { $0.node == NodeID(rawValue: 0) }?.types,
            ["gz", "html", "jpg", "no type", "txt"]
        )

        let nestedResult = try await service.fileTypeHistogram(FileTypeQuery(
            scan: handle.id,
            root: nestedNode,
            representedNodes: [nestedNode]
        ))
        XCTAssertEqual(nestedResult.totalAllocatedBytes, 60)
        XCTAssertEqual(
            nestedResult.rows,
            [FileTypeRow(type: "jpg", allocatedBytes: 60)]
        )
        let repeated = try await service.fileTypeHistogram(FileTypeQuery(
            scan: handle.id,
            root: nestedNode,
            representedNodes: [nestedNode]
        ))
        XCTAssertEqual(repeated.rows, nestedResult.rows)
        let completedDiagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(completedDiagnostics.aggregationCount, 2)
    }

    func testHierarchyQueriesReturnRawNameBytesOfSiblingsThatDisplayAlike() async throws {
        // UTF-16LE for the unpaired surrogates U+D800 and U+DC00, which both
        // repair to U+FFFD for display.
        let rawNames: [[UInt8]] = [[0x00, 0xD8], [0x00, 0xDC]]
        let directory = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: rawNames.enumerated().map { index, raw in
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "\u{FFFD}",
                    comparisonName: raw,
                    kind: .regularFile,
                    reportedBytes: UInt64(index + 1)
                ))
            })
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(directory)))
        _ = await collect(handle.events)
        let root = NodeID(rawValue: 0)

        let projection = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: root,
            visibleDepth: 1
        ))
        let presentation = try await service.presentation(
            scan: handle.id,
            focusedNode: root,
            visibleDepth: 1,
            hierarchySmallObjectFractionThreshold: 0
        )
        for (surface, items) in [
            ("projection", projection.items),
            ("presentation", presentation.hierarchy.items),
        ] {
            let siblings = items.filter { $0.depth == 1 }
                .sorted { $0.record.contributedBytes < $1.record.contributedBytes }
            XCTAssertEqual(siblings.map(\.displayName), ["\u{FFFD}", "\u{FFFD}"], surface)
            XCTAssertEqual(siblings.map(\.comparisonName), rawNames, surface)
        }
        XCTAssertEqual(projection.breadcrumbs.map(\.comparisonName), [Array("root".utf8)])
    }

    func testFileTypeCacheIsBoundedAndCurrentResultSurvivesInsertion() async throws {
        let tree = FakeDirectory(entries: (0..<9).map { index in
            .directory("folder-\(index)", FakeDirectory(entries: [
                .file("item-\(index).bin", UInt64(index + 1)),
            ]))
        })
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(handle.events)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        ))
        let folders = hierarchy.items
            .filter { $0.record.kind == .directory && $0.record.id.rawValue != 0 }
            .sorted { $0.displayName < $1.displayName }
        XCTAssertEqual(folders.count, 9)

        for folder in folders {
            _ = try await service.fileTypeHistogram(FileTypeQuery(
                scan: handle.id,
                root: folder.record.id,
                representedNodes: [folder.record.id]
            ))
        }
        var diagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(diagnostics.completedCount, 8)
        XCTAssertEqual(diagnostics.aggregationCount, 9)

        let current = try XCTUnwrap(folders.last)
        _ = try await service.fileTypeHistogram(FileTypeQuery(
            scan: handle.id,
            root: current.record.id,
            representedNodes: [current.record.id]
        ))
        diagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(diagnostics.completedCount, 8)
        XCTAssertEqual(diagnostics.aggregationCount, 9)

        let evicted = try XCTUnwrap(folders.first)
        _ = try await service.fileTypeHistogram(FileTypeQuery(
            scan: handle.id,
            root: evicted.record.id,
            representedNodes: [evicted.record.id]
        ))
        diagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(diagnostics.completedCount, 8)
        XCTAssertEqual(diagnostics.aggregationCount, 10)
    }

    func testIdenticalFileTypeMissesShareOneWorker() async throws {
        // Both requests miss the cache and the in-flight workers, then are
        // held together after reading the tree.
        let arrivals = ConcurrencyProbe(peak: 2)
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: { point in
            guard point == .fileTypeTreeRead else { return }
            await arrivals.enter()
            await proceed.wait()
        })
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("one.txt", 1), .file("two.bin", 2)])
        )))
        _ = await collect(handle.events)
        let query = FileTypeQuery(
            scan: handle.id, root: NodeID(rawValue: 0), representedNodes: [NodeID(rawValue: 0)]
        )
        let requests = (0..<2).map { _ in Task { try await service.fileTypeHistogram(query) } }
        let (bothHeld, _) = await race(scanEventTimeout) { await arrivals.barrier.wait() }
        XCTAssertTrue(bothHeld, "expected both requests past the tree read within \(scanEventTimeout)")
        await proceed.release()

        // The one worker completes and answers both requests.
        let expected = [FileTypeRow(type: "bin", allocatedBytes: 2), FileTypeRow(type: "txt", allocatedBytes: 1)]
        for request in requests {
            let histogram = try await request.value
            XCTAssertEqual(histogram.rows, expected)
            XCTAssertEqual(histogram.regionSummaries.map(\.node), [NodeID(rawValue: 0)])
        }
        let diagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(diagnostics.aggregationCount, 1, "an identical miss starts no second worker")
        XCTAssertEqual(diagnostics.inFlightCount, 0)
        XCTAssertEqual(diagnostics.completedCount, 1)
    }

    func testChangedFileTypeRepresentationCancelsItsPredecessorAndBothRequestsAreAnswered() async throws {
        // Each worker is held on arrival until `proceed` opens or the worker
        // is cancelled.
        let started = AsyncGate()
        let cancelled = AsyncGate()
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: { point in
            guard point == .fileTypeWorkerStarted else { return }
            await started.release()
            if await !proceed.wait() { await cancelled.release() }
        })
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("one.txt", 1), .file("two.bin", 2)])
        )))
        _ = await collect(handle.events)
        let root = NodeID(rawValue: 0)
        let first = Task {
            try await service.fileTypeHistogram(FileTypeQuery(scan: handle.id, root: root, representedNodes: [root]))
        }
        let (firstStarted, _) = await race(scanEventTimeout) { await started.wait() }
        XCTAssertTrue(firstStarted, "expected the first worker started within \(scanEventTimeout)")

        // The same scan and root with other represented nodes replaces the
        // held worker, which must be cancelled rather than left running.
        let second = Task { try await service.fileTypeHistogram(FileTypeQuery(scan: handle.id, root: root)) }
        let (firstCancelled, _) = await race(scanEventTimeout) { await cancelled.wait() }
        XCTAssertTrue(firstCancelled, "expected the replaced worker cancelled within \(scanEventTimeout)")
        var diagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(diagnostics.inFlightCount, 1)
        XCTAssertEqual(diagnostics.aggregationCount, 2, "the first request waits for the worker that replaced its own")
        await proceed.release()

        // Both requests are answered for their own represented nodes: the
        // second by its worker, the first by asking again.
        let expected = [FileTypeRow(type: "bin", allocatedBytes: 2), FileTypeRow(type: "txt", allocatedBytes: 1)]
        let firstHistogram = try await first.value
        XCTAssertEqual(firstHistogram.rows, expected)
        XCTAssertEqual(firstHistogram.regionSummaries.map(\.node), [root])
        let secondHistogram = try await second.value
        XCTAssertEqual(secondHistogram.rows, expected)
        XCTAssertEqual(secondHistogram.regionSummaries.map(\.node), [])
        diagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(diagnostics.aggregationCount, 3, "the first request starts one more worker")
        XCTAssertEqual(diagnostics.inFlightCount, 0)
        XCTAssertEqual(diagnostics.completedCount, 1)
    }

    func testFileTypeQueryCancellationReplacementAndStaleSnapshotAvailability() async throws {
        let probe = InvalidationProbe()
        let service = ScanService()
        let first = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("one.txt", 1)]),
            invalidation: probe.source
        )))
        _ = await collect(first.events)

        let cancellationGate = AsyncGate()
        let cancelled = Task {
            await cancellationGate.wait()
            return try await service.fileTypeHistogram(FileTypeQuery(
                scan: first.id,
                root: NodeID(rawValue: 0)
            ))
        }
        cancelled.cancel()
        await cancellationGate.release()
        do {
            _ = try await cancelled.value
            XCTFail("a cancelled request must not start aggregation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        var lifecycleDiagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(lifecycleDiagnostics.aggregationCount, 0)

        _ = try await service.fileTypeHistogram(FileTypeQuery(
            scan: first.id,
            root: NodeID(rawValue: 0)
        ))
        lifecycleDiagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(lifecycleDiagnostics.completedCount, 1)
        await service.snapshotDidBecomeVisible(first.id)
        probe.signal()
        for _ in 0..<100 {
            if try await service.summary(first.id).state == .stale { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let staleSummary = try await service.summary(first.id)
        XCTAssertEqual(staleSummary.state, .stale)
        lifecycleDiagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(lifecycleDiagnostics.completedCount, 1)
        let retainedStaleHistogram = try await service.fileTypeHistogram(
            FileTypeQuery(scan: first.id, root: NodeID(rawValue: 0))
        )
        XCTAssertEqual(retainedStaleHistogram.revision, staleSummary.revision)
        XCTAssertEqual(retainedStaleHistogram.summary?.rows, [FileTypeTotal(type: "txt", bytes: 1, count: 1)])
        XCTAssertEqual(retainedStaleHistogram.summary?.hierarchyBytes, staleSummary.root.aggregateBytes)
        XCTAssertEqual(
            retainedStaleHistogram.rows,
            [FileTypeRow(type: "txt", allocatedBytes: 1)]
        )
        lifecycleDiagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(lifecycleDiagnostics.aggregationCount, 1)

        let lateProbe = InvalidationProbe()
        let lateService = ScanService()
        let late = try await lateService.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("late.bin", 2)]),
            invalidation: lateProbe.source
        )))
        _ = await collect(late.events)
        await lateService.snapshotDidBecomeVisible(late.id)
        lateProbe.signal()
        for _ in 0..<100 {
            if try await lateService.summary(late.id).state == .stale { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let lateHistogram = try await lateService.fileTypeHistogram(
            FileTypeQuery(scan: late.id, root: NodeID(rawValue: 0))
        )
        XCTAssertEqual(
            lateHistogram.rows,
            [FileTypeRow(type: "bin", allocatedBytes: 2)]
        )
        let lateDiagnostics = await lateService.fileTypeQueryDiagnostics()
        XCTAssertEqual(lateDiagnostics.completedCount, 1)
        XCTAssertEqual(lateDiagnostics.aggregationCount, 1)

        let replacement = try await service.startScan(
            ScanRequest(root: token(for: FakeDirectory(entries: [
                .file("two.bin", 2),
            ]))),
            replacing: first.id
        )
        _ = await collect(replacement.events)
        lifecycleDiagnostics = await service.fileTypeQueryDiagnostics()
        XCTAssertEqual(lifecycleDiagnostics.completedCount, 0)
        do {
            _ = try await service.fileTypeHistogram(FileTypeQuery(
                scan: first.id,
                root: NodeID(rawValue: 0)
            ))
            XCTFail("a replaced result must be unknown")
        } catch {
            XCTAssertEqual(error as? QueryError, .unknownScan)
        }
    }

    func testPresentedInvalidationSourceRetainsAdapterLifetimeUntilEvent() async throws {
        var probe: InvalidationProbe? = InvalidationProbe()
        weak let retainedProbe = probe
        var source: SnapshotInvalidationSource? = probe?.source
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("stable.bin", 1)]),
            invalidation: source
        )))
        _ = await collect(handle.events)
        await service.snapshotDidBecomeVisible(handle.id)

        probe = nil
        source = nil
        await Task.yield()
        guard let retainedProbe else {
            return XCTFail(
                "the invalidation task released its adapter-owned lifetime"
            )
        }

        retainedProbe.signal()
        for _ in 0..<1_000 {
            if try await service.summary(handle.id).state == .stale { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let staleSummary = try await service.summary(handle.id)
        XCTAssertEqual(staleSummary.state, .stale)
    }

    func testPortableVisualizationProjectionPreservesHierarchyAndTypedAggregates() async throws {
        let nested = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "tiny-a",
                    kind: .regularFile,
                    reportedBytes: 10
                )),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "tiny-b",
                    kind: .regularFile,
                    reportedBytes: nil,
                    flags: [.metadataUnavailable]
                )),
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "deep",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: TraversalDirectory { _, _ in
                        TraversalEnumeration(entries: [TraversalEntry(record: DiscoveredEntry(
                            displayName: "hidden",
                            kind: .regularFile,
                            reportedBytes: 1_000
                        ))])
                    }
                ),
            ])
        }
        let root = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "folder",
                        kind: .directory,
                        reportedBytes: 10_000
                    ),
                    directory: nested
                ),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "exceptional",
                    kind: .regularFile,
                    reportedBytes: 5_000,
                    flags: [.inaccessible, .metadataUnavailable]
                )),
                TraversalEntry(record: DiscoveredEntry(
                    displayName: "ordinary",
                    kind: .regularFile,
                    reportedBytes: 10_000
                )),
            ])
        }
        let service = ScanService()
        let request = ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        })
        let handle = try await service.startScan(request)
        _ = await collect(handle.events)

        let hierarchy = try await service.presentation(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 2
        ).hierarchy
        let projection = VisualizationProjector.make(from: hierarchy)
        let repeated = VisualizationProjector.make(from: hierarchy)

        XCTAssertEqual(projection.scan, hierarchy.scan)
        XCTAssertEqual(projection.revision, hierarchy.revision)
        XCTAssertEqual(projection.focusedNode, hierarchy.focusedNode)
        XCTAssertEqual(projection.items.map(projectionSignature),
                       repeated.items.map(projectionSignature))
        XCTAssertEqual(projection.items.first?.branchIndex, -1)

        let folder = try XCTUnwrap(projection.items.first { $0.displayName == "folder" })
        let deep = try XCTUnwrap(projection.items.first { $0.displayName == "deep" })
        XCTAssertEqual(deep.branchIndex, folder.branchIndex)
        XCTAssertEqual(deep.ancestry, [projection.focusedNode, folder.id, deep.id])
        XCTAssertTrue(deep.hasHiddenDescendants)
        XCTAssertEqual(deep.hiddenDescendantDepth, 1)

        let exceptional = try XCTUnwrap(
            projection.items.first { $0.displayName == "exceptional" }
        )
        XCTAssertTrue(exceptional.flags.contains(.inaccessible))
        XCTAssertTrue(exceptional.flags.contains(.metadataUnavailable))
        XCTAssertNotEqual(exceptional.branchIndex, folder.branchIndex)

        let aggregate = try XCTUnwrap(projection.items.first {
            if case .smallObjectAggregate = $0.source { return true }
            return false
        })
        XCTAssertEqual(aggregate.parent, folder.id)
        XCTAssertEqual(aggregate.aggregateMemberCount, 2)
        XCTAssertEqual(aggregate.weight, 10)
        XCTAssertEqual(aggregate.ancestry, [projection.focusedNode, folder.id, aggregate.id])
        XCTAssertEqual(aggregate.branchIndex, folder.branchIndex)
        XCTAssertTrue(aggregate.isIncomplete)
        XCTAssertNil(aggregate.record)

        let rootItem = try XCTUnwrap(projection.items.first)
        let representedTopLevelBytes = projection.items
            .filter { $0.parent == rootItem.id }
            .reduce(UInt64(0)) { $0 + $1.weight }
        XCTAssertEqual(representedTopLevelBytes, rootItem.weight)

        let focusedHierarchy = try await service.presentation(
            scan: handle.id,
            focusedNode: folder.id,
            visibleDepth: 1
        ).hierarchy
        let focusedProjection = VisualizationProjector.make(from: focusedHierarchy)
        XCTAssertEqual(focusedProjection.items.first?.ancestry, [folder.id])
        XCTAssertEqual(
            focusedProjection.breadcrumbs.map(\.record.id),
            [projection.focusedNode, folder.id]
        )
        XCTAssertTrue(focusedProjection.items.dropFirst().allSatisfy {
            $0.ancestry.first == folder.id
        })
        let folderChildren = projection.items.filter { $0.parent == folder.id }
        XCTAssertEqual(folderChildren.last?.id, aggregate.id, "A small-object aggregate stays last.")
    }

    func testVisualizationSiblingsRunLargestFirstWithBranchesInThatOrder() async throws {
        // Discovered smallest first, with a size tie, so neither discovery order nor
        // its reverse is largest first.
        let files: [(name: String, bytes: UInt64)] = [("a", 100), ("b", 300), ("c", 300), ("d", 200), ("e", 50)]
        let root = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: files.map {
                TraversalEntry(record: DiscoveredEntry(displayName: $0.name, kind: .regularFile, reportedBytes: $0.bytes))
            })
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }))
        _ = await collect(handle.events)
        let hierarchy = try await service.presentation(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1
        ).hierarchy
        let projection = VisualizationProjector.make(from: hierarchy)
        let children = projection.items.filter { $0.parent == projection.focusedNode }

        let b = try XCTUnwrap(children.first { $0.displayName == "b" })
        let c = try XCTUnwrap(children.first { $0.displayName == "c" })
        let tieOrder = b.id < c.id ? ["b", "c"] : ["c", "b"]
        XCTAssertEqual(children.compactMap(\.displayName), tieOrder + ["d", "a", "e"])
        XCTAssertEqual(children.map(\.branchIndex), Array(0..<5))
    }

    func testHierarchyReportsExactAdditionalDepthAtVisibleBoundary() async throws {
        let tree = FakeDirectory(entries: [
            .directory("one", FakeDirectory(entries: [
                .directory("two", FakeDirectory(entries: [
                    .file("three", 1),
                ])),
            ])),
        ])
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(handle.events)

        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        ))

        let boundary = try XCTUnwrap(hierarchy.items.first { $0.displayName == "one" })
        XCTAssertTrue(boundary.hasHiddenDescendants)
        XCTAssertEqual(boundary.hiddenDescendantDepth, 2)
    }

    func testPresentationUsesQualitativeHiddenDepthWithoutExpandingHiddenTree() async throws {
        let tree = FakeDirectory(entries: [
            .directory("one", FakeDirectory(entries: [
                .directory("two", FakeDirectory(entries: [
                    .directory("three", FakeDirectory(entries: [
                        .file("four", 1),
                    ])),
                ])),
            ])),
        ])
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(handle.events)

        let page = try await service.presentation(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        )

        XCTAssertEqual(page.hierarchy.items.map(\.displayName), ["root", "one"])
        let boundary = try XCTUnwrap(page.hierarchy.items.last)
        XCTAssertTrue(boundary.hasHiddenDescendants)
        XCTAssertEqual(boundary.hiddenDescendantDepth, 1)
        XCTAssertEqual(page.summary.nodeCount, 5)
    }

    func testPresentationSeparatesHierarchyDepthListDepthAndAggregationThreshold() async throws {
        let tree = FakeDirectory(entries: [
            .directory("one", FakeDirectory(entries: [
                .directory("two", FakeDirectory(entries: [
                    .file("large.mov", 900),
                    .file("small.txt", 100),
                ])),
            ])),
        ])
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(handle.events)

        let page = try await service.presentation(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 8,
            listVisibleDepth: 1,
            hierarchySmallObjectFractionThreshold: 0,
            listPageSize: 10
        )

        XCTAssertEqual(
            Set(page.hierarchy.items.map(\.displayName)),
            Set(["root", "one", "two", "large.mov", "small.txt"])
        )
        XCTAssertTrue(page.hierarchy.smallObjectAggregates.isEmpty)
        XCTAssertEqual(page.totalListCount, 1)
        XCTAssertEqual(page.listItems.map(\.displayName), ["one"])
    }

    func testZeroListDepthPresentationHasNoListEntries() async throws {
        let tree = FakeDirectory(entries: [
            .file("large.mov", 10_000),
            .file("a.txt", 1),
            .file("b.txt", 1),
        ])
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(handle.events)

        // One level deep, the two small files are listed as an aggregate.
        let oneLevel = try await service.presentation(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1, listVisibleDepth: 1
        )
        XCTAssertEqual(oneLevel.listEntries.count, 2)
        XCTAssertTrue(oneLevel.listEntries.contains {
            if case let .smallObjectAggregate(item) = $0 { item.memberCount == 2 } else { false }
        })

        let page = try await service.presentation(
            scan: handle.id, focusedNode: NodeID(rawValue: 0), visibleDepth: 1, listVisibleDepth: 0
        )
        XCTAssertEqual(page.listEntries.count, 0)
        XCTAssertEqual(page.listItems.count, 0)
        XCTAssertEqual(page.totalListCount, 0)
    }

    func testScanFinishesAndRetainedQueriesUseStableListSnapshot() async throws {
        let tree = FakeDirectory(entries: [
            .file("top.bin", 7),
            .directory("folder", FakeDirectory(entries: [
                .file("nested.bin", 11),
            ])),
        ])
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        let events = await collect(handle.events)

        guard case .started = events.first else { return XCTFail("started must be first") }
        guard case let .finished(terminal) = events.last else {
            return XCTFail("finished must be terminal")
        }
        XCTAssertEqual(terminal.progress.discoveredNodes, 4)
        XCTAssertEqual(terminal.progress.pendingContainers, 0)
        XCTAssertTrue(terminal.progress.issueCounts.isEmpty)

        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.nodeCount, 4)
        XCTAssertEqual(summary.root.aggregateBytes, 18)
        XCTAssertEqual(summary.root.completeness, .complete)

        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 8
        ))
        XCTAssertEqual(hierarchy.items.count, 4)
        XCTAssertEqual(hierarchy.items.map(\.displayName), [
            "root", "top.bin", "folder", "nested.bin",
        ])
        let repeatedHierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 8
        ))
        XCTAssertEqual(repeatedHierarchy.items.map(\.record.id), hierarchy.items.map(\.record.id))
        let presentation = try await service.presentation(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 8,
            listPageSize: 2
        )
        XCTAssertEqual(presentation.summary.revision, presentation.hierarchy.revision)
        XCTAssertEqual(presentation.summary.nodeCount, 4)
        XCTAssertEqual(presentation.totalListCount, 3)
        XCTAssertEqual(presentation.listItems.count, 2)
        let represented = hierarchy.items.map(\.record.id)
        let firstPage = try await service.listPage(ListQuery(
            scan: handle.id,
            representedNodes: represented,
            pageSize: 2
        ))
        let secondPage = try await service.listPage(ListQuery(
            scan: handle.id,
            representedNodes: [],
            pageSize: 2,
            pageIndex: 1,
            snapshot: firstPage.snapshot
        ))
        XCTAssertEqual(firstPage.totalCount, 4)
        XCTAssertEqual(firstPage.items.count, 2)
        XCTAssertEqual(secondPage.items.count, 2)
        XCTAssertEqual(firstPage.revision, secondPage.revision)

        do {
            _ = try await service.startScan(ScanRequest(root: token(for: tree)))
            XCTFail("retained results require an explicit matching replacement")
        } catch {
            XCTAssertEqual(error as? ScanStartError, .replacementRequired)
        }
        let replacement = try await service.startScan(
            ScanRequest(root: token(for: FakeDirectory(entries: []))),
            replacing: handle.id
        )
        _ = await collect(replacement.events)
    }

    func testListPagesOfAReplacedScanAreNeitherCachedNorServed() async throws {
        let entered = AsyncGate()
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: holding(.listPageBuilt, entered: entered, proceed: proceed))
        let tree = FakeDirectory(entries: [.file("one", 2), .file("two", 1)])
        let first = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(first.events)

        // A page whose build is still suspended when its scan is replaced and
        // the replacement has finished.
        let building = Task {
            try await service.listPage(ListQuery(scan: first.id, representedNodes: [], pageSize: 1))
        }
        let (reached, _) = await race(scanEventTimeout) { await entered.wait() }
        XCTAssertTrue(reached, "expected the list page built within \(scanEventTimeout)")
        let second = try await service.startScan(ScanRequest(root: token(for: tree)), replacing: first.id)
        _ = await collect(second.events)
        await proceed.release()
        do {
            _ = try await building.value
            XCTFail("a page built for a replaced scan was returned")
        } catch {
            XCTAssertEqual(error as? QueryError, .unknownScan)
        }
        let afterBuild = await service.handleMemoryPressure(.warning)
        XCTAssertEqual(afterBuild.listSnapshots, 0)

        // A page cached before its scan is replaced, read while the
        // replacement is still active.
        let cached = try await service.listPage(ListQuery(scan: second.id, representedNodes: [], pageSize: 1))
        let release = AsyncGate()
        let third = try await service.startScan(ScanRequest(root: token(TraversalDirectory { _, _ in
            await release.wait()
            return TraversalEnumeration(entries: [])
        })), replacing: second.id)
        do {
            _ = try await service.listPage(ListQuery(
                scan: second.id, representedNodes: [], pageSize: 1, pageIndex: 1, snapshot: cached.snapshot
            ))
            XCTFail("a cached page of a replaced scan was served")
        } catch {
            XCTAssertEqual(error as? QueryError, .unknownScan)
        }
        let afterReplacement = await service.handleMemoryPressure(.warning)
        XCTAssertEqual(afterReplacement.listSnapshots, 0)
        await release.release()
        _ = await collect(third.events)
    }

    func testGatheredCoverageFollowsDirectoriesWithoutExactNodesAndRejectsUnknownScans() async throws {
        let tree = FakeDirectory(entries: [
            .file("outside", 1),
            .directory("folder", FakeDirectory(entries: [.file("inside", 2)])),
        ])
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(handle.events)
        let root = NodeID(rawValue: 0)
        let top = try await service.treeChildren(TreeChildrenQuery(scan: handle.id, root: root, parent: root))
        let folder = try XCTUnwrap(top.items.first { $0.displayName == "folder" }).record.id
        let outside = try XCTUnwrap(top.items.first { $0.displayName == "outside" }).record.id
        let inside = try await service.treeChildren(TreeChildrenQuery(
            scan: handle.id, root: root, parent: folder
        )).items[0].record.id

        let covered = try await service.gatheredCoverage(
            scan: handle.id, nodes: [outside, inside], gathered: ([], [folder]), operated: ([], []))
        XCTAssertEqual(covered.gathered, [inside])
        XCTAssertEqual(covered.operated, [])
        do {
            _ = try await service.gatheredCoverage(
                scan: ScanID(rawValue: UInt64.max), nodes: [inside], gathered: ([], []), operated: ([], []))
            XCTFail("Unknown scan accepted")
        } catch { XCTAssertEqual(error as? QueryError, .unknownScan) }
    }

    /// One query answers the gathered and the operated collections in one
    /// walk; each list must be what that collection's own query gives: the
    /// nodes, in the set's iteration order, in its exact set or with a node of
    /// its folders on their stored parent chain.
    func testCombinedGatheredCoverageMatchesEachCollectionAlone() async throws {
        let tree = FakeDirectory(entries: [
            .file("outside", 1),
            .directory("grouped", FakeDirectory(entries: [.file("small1", 1), .file("small2", 1)])),
            .directory("folder", FakeDirectory(entries: [
                .file("inside", 2),
                .directory("nested", FakeDirectory(entries: [.file("deep", 3)])),
            ])),
        ])
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(handle.events)
        let root = NodeID(rawValue: 0)
        var id: [String: NodeID] = [:]
        var ancestry: [NodeID: [NodeID]] = [root: [root]]
        var parents = [root]
        while let parent = parents.popLast() {
            for item in try await service.treeChildren(TreeChildrenQuery(scan: handle.id, root: root, parent: parent)).items {
                id[item.displayName] = item.record.id
                ancestry[item.record.id] = try await service.details(scan: handle.id, node: item.record.id).ancestry
                if item.record.kind == .directory { parents.append(item.record.id) }
            }
        }
        guard id.count == 8 else { return XCTFail("scanned \(id.keys.sorted())") }
        let unknown = NodeID(rawValue: 9_999)
        func n(_ name: String) -> NodeID { id[name]! }
        // The shown nodes, with `grouped` standing for the synthetic parent a
        // chart's grouped small files add, and an ID the store does not hold.
        let nodes: Set = [n("deep"), root, n("outside"), n("grouped"), n("folder"), unknown,
                          n("small1"), n("inside"), n("nested"), n("small2")]
        typealias Sets = (exact: Set<NodeID>, directories: Set<NodeID>)
        let sets: [(String, Sets)] = [
            ("empty", ([], [])),
            ("a gathered folder and a file", ([n("folder"), n("outside")], [n("folder")])),
            ("a folder inside the other's", ([n("nested")], [n("nested")])),
            ("a synthetic parent's folder alone", ([], [n("grouped")])),
            ("files only", ([n("small1"), n("deep"), unknown], [])),
        ]
        // In the set's iteration order, as the query gives each list.
        func alone(_ value: Sets) -> [NodeID] {
            Array(nodes).filter { node in
                value.exact.contains(node) || (ancestry[node] ?? []).contains { value.directories.contains($0) }
            }
        }
        XCTAssertEqual(Set(alone(sets[1].1)), [n("deep"), n("outside"), n("folder"), n("inside"), n("nested")])
        XCTAssertEqual(Set(alone(sets[3].1)), [n("grouped"), n("small1"), n("small2")])
        for (gatheredName, gathered) in sets {
            for (operatedName, operated) in sets {
                let both = try await service.gatheredCoverage(
                    scan: handle.id, nodes: nodes, gathered: gathered, operated: operated)
                XCTAssertEqual(both.gathered, alone(gathered), "gathered: \(gatheredName); operated: \(operatedName)")
                XCTAssertEqual(both.operated, alone(operated), "gathered: \(gatheredName); operated: \(operatedName)")
            }
        }
    }

    func testIssueCountsAreCategorizedWithoutLosingTotalOrExactWarnings() async throws {
        let directory = TraversalDirectory { _, _ in
            TraversalEnumeration(
                entries: [
                    TraversalEntry(
                        record: DiscoveredEntry(
                            displayName: "denied",
                            kind: .directory,
                            reportedBytes: nil
                        ),
                        issues: [.permissionDenied]
                    ),
                    TraversalEntry(
                        record: DiscoveredEntry(
                            displayName: "changed",
                            kind: .regularFile,
                            reportedBytes: nil
                        ),
                        issues: [.vanishedOrReplaced, .recoverableIO(code: 5)]
                    ),
                ],
                issues: [.permissionDenied, .mountBoundary]
            )
        }
        let service = ScanService()
        let request = ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: directory,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        })
        let handle = try await service.startScan(request)
        let events = await collect(handle.events)
        guard case let .finished(terminal) = events.last else {
            return XCTFail("finished must be terminal")
        }

        XCTAssertEqual(terminal.progress.issueCount, 5)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: terminal.progress.issueCounts.map {
            ($0.category, $0.count)
        }), [
            .permissionDenied: 2,
            .vanishedOrReplaced: 1,
            .mountBoundary: 1,
            .recoverableIO: 1,
        ])
        XCTAssertTrue(terminal.warnings.contains(.permissionDenied))
        XCTAssertTrue(terminal.warnings.contains(.recoverableIO(code: 5)))
    }

    func testStageTimingAttributionAndCountersAreBoundedAggregates() async throws {
        let sharedIdentity = StorageIdentity.hardLink(StorageObjectKey(
            scope: VolumeScopeID(low: 1),
            object: 42
        ))
        let directory = TraversalDirectory { _, _ in
            TraversalEnumeration(
                entries: [
                    TraversalEntry(record: DiscoveredEntry(
                        displayName: "leaf",
                        kind: .regularFile,
                        reportedBytes: 1
                    )),
                    TraversalEntry(record: DiscoveredEntry(
                        displayName: "leaf",
                        kind: .regularFile,
                        reportedBytes: 1
                    )),
                    TraversalEntry(record: DiscoveredEntry(
                        displayName: "z-first-owner",
                        kind: .regularFile,
                        reportedBytes: 9,
                        storageIdentity: sharedIdentity
                    )),
                    TraversalEntry(record: DiscoveredEntry(
                        displayName: "a-later-owner",
                        kind: .regularFile,
                        reportedBytes: 9,
                        storageIdentity: sharedIdentity
                    )),
                    TraversalEntry(record: DiscoveredEntry(
                        displayName: "y-later-reference",
                        kind: .regularFile,
                        reportedBytes: 9,
                        storageIdentity: sharedIdentity
                    )),
                ],
                stageTimings: TraversalStageTimings(
                    directoryEnumeration: .milliseconds(7),
                    adapterMetadata: .milliseconds(11)
                )
            )
        }
        let service = ScanService()
        let attribution = TreeStoreInsertionAttribution(
            nameInterningStrategy: .separateLookupAndInsertion
        )
        let request = ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: directory,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        })
        let handle = try await service.startScan(
            request,
            treeStoreInsertionAttribution: attribution
        )
        let events = await collect(handle.events)
        guard case let .finished(terminal) = events.last else {
            return XCTFail("finished must be terminal")
        }

        XCTAssertEqual(terminal.stageTimings.directoryEnumeration, .milliseconds(7))
        XCTAssertEqual(terminal.stageTimings.adapterMetadata, .milliseconds(11))
        XCTAssertEqual(terminal.stageTimings.enumeratedDirectories, 1)
        XCTAssertEqual(terminal.stageTimings.insertedNodes, 5)
        // The started event plus each progress emission a slow schedule
        // allowed: the default policy emits on its maximum interval alone.
        XCTAssertEqual(
            terminal.stageTimings.deliveredEventsBeforeTerminal,
            1 + terminal.stageTimings.replayAttribution.progressEmissionCount
        )
        XCTAssertEqual(
            terminal.stageTimings.replayAttribution.insertionBatchCount,
            1
        )
        XCTAssertEqual(
            terminal.stageTimings.replayAttribution.emptyInsertionBatchCount,
            0
        )
        XCTAssertEqual(
            terminal.stageTimings.replayAttribution.maximumInsertionBatchSize,
            5
        )
        XCTAssertEqual(
            terminal.stageTimings.replayAttribution.progressNoteCount,
            3
        )
        XCTAssertEqual(
            terminal.stageTimings.replayAttribution.progressChangeCount,
            12
        )
        XCTAssertLessThanOrEqual(
            terminal.stageTimings.replayAttribution.progressEmissionCount,
            terminal.stageTimings.replayAttribution.progressNoteCount
        )
        XCTAssertNil(terminal.stageTimings.cancellationDrain)
        XCTAssertGreaterThanOrEqual(terminal.stageTimings.storeInsertion, .zero)
        XCTAssertGreaterThanOrEqual(terminal.stageTimings.eventDelivery, .zero)
        XCTAssertGreaterThanOrEqual(terminal.stageTimings.terminalReconciliation, .zero)
        let snapshot = attribution.snapshot()
        XCTAssertEqual(snapshot.insertedNodeCount, 5)
        XCTAssertEqual(snapshot.reusedNameCount, 1)
        XCTAssertEqual(snapshot.newNameCount, 4)
        XCTAssertEqual(snapshot.storageNoIdentityEntryCount, 2)
        XCTAssertEqual(snapshot.storageIdentityEntryCount, 3)
        XCTAssertEqual(snapshot.storageFirstOwnerAssignmentCount, 1)
        XCTAssertEqual(snapshot.storageExistingOwnerCount, 2)
        XCTAssertEqual(snapshot.storageOwnerReassignmentCount, 1)
        XCTAssertEqual(snapshot.storageOwnerRetentionCount, 1)
        let storageClockReadCount =
            snapshot.storageNoIdentityEntryCount
            &+ snapshot.storageFirstOwnerAssignmentCount
            &+ snapshot.storageExistingOwnerCount &* 2
        // Each non-empty batch times its one ancestor walk and revision
        // with 3 clock reads.
        let replay = terminal.stageTimings.replayAttribution
        let nonEmptyBatchCount =
            replay.insertionBatchCount &- replay.emptyInsertionBatchCount
        XCTAssertEqual(
            snapshot.clockReadCount,
            snapshot.insertedNodeCount &* 8
                &+ nonEmptyBatchCount &* 3
                &+ snapshot.newNameCount &* 2
                &+ storageClockReadCount
        )
        XCTAssertEqual(snapshot.clockReadCount, 58)
        XCTAssertLessThanOrEqual(
            snapshot.storedNameGrowthEventCount,
            snapshot.newNameCount
        )
        XCTAssertLessThanOrEqual(
            snapshot.nameIndexGrowthEventCount,
            snapshot.newNameCount
        )
        XCTAssertEqual(
            snapshot.newNameInsertionNanoseconds,
            snapshot.storedNameAppendNanoseconds
                + snapshot.nameIndexInsertionNanoseconds
        )
        XCTAssertEqual(
            snapshot.nameInterningNanoseconds,
            snapshot.nameKeyConstructionNanoseconds
                + snapshot.existingNameLookupNanoseconds
                + snapshot.newNameInsertionNanoseconds
        )
        XCTAssertEqual(
            snapshot.storageOwnershipNanoseconds,
            snapshot.storageNoIdentityNanoseconds
                + snapshot.storageMemberAppendNanoseconds
                + snapshot.storageOwnerLookupAndFirstAssignmentNanoseconds
                + snapshot
                    .storageLaterOwnerComparisonAndReassignmentNanoseconds
        )
        XCTAssertEqual(
            snapshot.insertedNodeCount,
            snapshot.storageNoIdentityEntryCount
                + snapshot.storageIdentityEntryCount
        )
        XCTAssertEqual(
            snapshot.storageIdentityEntryCount,
            snapshot.storageFirstOwnerAssignmentCount
                + snapshot.storageExistingOwnerCount
        )
        XCTAssertEqual(
            snapshot.storageExistingOwnerCount,
            snapshot.storageOwnerReassignmentCount
                + snapshot.storageOwnerRetentionCount
        )

        let attributedSummary = try await service.summary(handle.id)
        let ordinaryService = ScanService()
        let ordinaryHandle = try await ordinaryService.startScan(ScanRequest(
            root: ScanRootToken {
                ResolvedScanRoot(
                    record: DiscoveredEntry(
                        displayName: "root",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: directory,
                    metric: .allocatedBytes,
                    mediaClass: .localUnknown
                )
            }
        ))
        _ = await collect(ordinaryHandle.events)
        let ordinarySummary = try await ordinaryService.summary(
            ordinaryHandle.id
        )
        XCTAssertEqual(attributedSummary.state, ordinarySummary.state)
        XCTAssertEqual(attributedSummary.root, ordinarySummary.root)
        XCTAssertEqual(attributedSummary.nodeCount, ordinarySummary.nodeCount)
        XCTAssertEqual(
            attributedSummary.unaccountedSpace,
            ordinarySummary.unaccountedSpace
        )

        let singleProbeService = ScanService()
        let singleProbeAttribution = TreeStoreInsertionAttribution(
            nameInterningStrategy: .singleProbe
        )
        let singleProbeHandle = try await singleProbeService.startScan(
            ScanRequest(root: ScanRootToken {
                ResolvedScanRoot(
                    record: DiscoveredEntry(
                        displayName: "root",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: directory,
                    metric: .allocatedBytes,
                    mediaClass: .localUnknown
                )
            }),
            treeStoreInsertionAttribution: singleProbeAttribution
        )
        _ = await collect(singleProbeHandle.events)
        let singleProbeSummary = try await singleProbeService.summary(
            singleProbeHandle.id
        )
        let singleProbeSnapshot = singleProbeAttribution.snapshot()
        XCTAssertEqual(singleProbeSnapshot.insertedNodeCount, 5)
        XCTAssertEqual(singleProbeSnapshot.reusedNameCount, 1)
        XCTAssertEqual(singleProbeSnapshot.newNameCount, 4)
        XCTAssertEqual(singleProbeSnapshot.clockReadCount, 58)
        XCTAssertEqual(
            singleProbeSnapshot.storageOwnerReassignmentCount,
            1
        )
        XCTAssertEqual(
            singleProbeSnapshot.storageOwnerRetentionCount,
            1
        )
        XCTAssertEqual(
            singleProbeSnapshot.existingNameLookupNanoseconds,
            singleProbeSnapshot.nameInterningNanoseconds
                - singleProbeSnapshot.nameKeyConstructionNanoseconds
                - singleProbeSnapshot.newNameInsertionNanoseconds
        )
        XCTAssertEqual(singleProbeSummary.state, ordinarySummary.state)
        XCTAssertEqual(singleProbeSummary.root, ordinarySummary.root)
        XCTAssertEqual(singleProbeSummary.nodeCount, ordinarySummary.nodeCount)
        XCTAssertEqual(
            singleProbeSummary.unaccountedSpace,
            ordinarySummary.unaccountedSpace
        )
    }

    /// A scan measures its stage durations and elapsed time only when asked,
    /// timing each listing once: by the adapter, or by the scanner where the
    /// root says so, as the macOS and Linux adapters' roots do. Its counts
    /// don't depend on measuring.
    func testScanMeasuresItsStagesOnlyWhenAskedAndTimesEachListingOnce() async throws {
        // Each listing takes at least 25 ms and reports an hour of
        // enumeration and 1 ms of metadata. With notices due every 20 ms, a
        // notice follows each listing.
        @Sendable func listing(_ entries: [TraversalEntry]) async throws -> TraversalEnumeration {
            try await Task.sleep(for: .milliseconds(25))
            return TraversalEnumeration(entries: entries, stageTimings: TraversalStageTimings(
                directoryEnumeration: .seconds(3_600),
                adapterMetadata: .milliseconds(1)
            ))
        }
        let child = TraversalDirectory { _, _ in
            try await listing([TraversalEntry(record: DiscoveredEntry(
                displayName: "b",
                kind: .regularFile,
                reportedBytes: 1
            ))])
        }
        let directory = TraversalDirectory { _, _ in
            try await listing([
                TraversalEntry(record: DiscoveredEntry(displayName: "a", kind: .regularFile, reportedBytes: 1)),
                TraversalEntry(
                    record: DiscoveredEntry(displayName: "sub", kind: .directory, reportedBytes: 0),
                    directory: child
                ),
            ])
        }
        for scannerTimesListings in [false, true] {
            for measures in [false, true] {
                let label = "scannerTimesListings \(scannerTimesListings), measures \(measures)"
                let service = ScanService()
                let handle = try await service.startScan(ScanRequest(
                    root: ScanRootToken {
                        var root = ResolvedScanRoot(
                            record: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0),
                            directory: directory,
                            metric: .allocatedBytes,
                            mediaClass: .localUnknown
                        )
                        root.scannerTimesListings = scannerTimesListings
                        return root
                    },
                    progress: ProgressPolicy(
                        minimumInterval: .milliseconds(20),
                        maximumInterval: .milliseconds(20),
                        changeThreshold: 1
                    ),
                    measuresStageTimings: measures
                ))
                let events = await collect(handle.events)
                guard case let .finished(terminal) = events.last else {
                    return XCTFail("finished must be terminal, \(label)")
                }
                let stages = terminal.stageTimings
                switch (measures, scannerTimesListings) {
                case (false, _):
                    XCTAssertEqual(stages.directoryEnumeration, .zero, label)
                    XCTAssertEqual(stages.adapterMetadata, .zero, label)
                    XCTAssertEqual(stages.storeInsertion, .zero, label)
                    XCTAssertEqual(stages.eventDelivery, .zero, label)
                    XCTAssertEqual(stages.terminalReconciliation, .zero, label)
                    XCTAssertEqual(terminal.elapsed, .zero, label)
                case (true, false):
                    // The adapter's own times, with nothing the scanner read.
                    XCTAssertEqual(stages.directoryEnumeration, .seconds(7_200), label)
                    XCTAssertEqual(stages.adapterMetadata, .milliseconds(2), label)
                case (true, true):
                    // The scanner's reading of each listing less its metadata.
                    XCTAssertGreaterThanOrEqual(stages.directoryEnumeration, .milliseconds(48), label)
                    XCTAssertLessThan(stages.directoryEnumeration, .seconds(3_600), label)
                    XCTAssertEqual(stages.adapterMetadata, .milliseconds(2), label)
                }
                if measures {
                    // Two listings of at least 25 ms each, one after the other.
                    XCTAssertGreaterThanOrEqual(terminal.elapsed, .milliseconds(50), label)
                    XCTAssertGreaterThan(stages.storeInsertion, .zero, label)
                    XCTAssertGreaterThan(stages.eventDelivery, .zero, label)
                    XCTAssertGreaterThan(stages.terminalReconciliation, .zero, label)
                }
                XCTAssertNil(stages.cancellationDrain, label)
                XCTAssertEqual(stages.enumeratedDirectories, 2, label)
                XCTAssertEqual(stages.insertedNodes, 3, label)
                XCTAssertEqual(stages.replayAttribution.insertionBatchCount, 2, label)
                XCTAssertGreaterThanOrEqual(stages.replayAttribution.progressEmissionCount, 1, label)
                XCTAssertEqual(
                    stages.deliveredEventsBeforeTerminal,
                    1 + stages.replayAttribution.progressEmissionCount,
                    label
                )
            }
        }
    }

    /// A cancelled scan that doesn't measure its stages records no
    /// cancellation request, so it reports no drain, and no elapsed time.
    func testUnmeasuredCancelledScanReportsNoDrain() async throws {
        let entered = AsyncGate()
        let held = AsyncGate()
        let directory = TraversalDirectory { _, _ in
            await entered.release()
            await held.wait()
            try Task.checkCancellation()
            return TraversalEnumeration(entries: [])
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token(directory),
            measuresStageTimings: false
        ))
        let (didEnter, _) = await race(scanEventTimeout) { await entered.wait() }
        XCTAssertTrue(didEnter, "expected the root's listing within \(scanEventTimeout)")
        await service.cancelScan(handle.id)
        let events = await collect(handle.events)
        guard case let .cancelled(terminal) = events.last else {
            return XCTFail("cancelled must be terminal")
        }
        XCTAssertNil(terminal.stageTimings.cancellationDrain)
        XCTAssertEqual(terminal.stageTimings.eventDelivery, .zero)
        XCTAssertEqual(terminal.elapsed, .zero)
    }

    func testDirectoryWorkerPreservesTypedTraversalFailure() async throws {
        let failingChild = TraversalDirectory { _, _ in
            throw TraversalEnumerationFailure(issue: .recoverableIO(code: 24))
        }
        let root = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "child",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: failingChild
                ),
            ])
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }))
        let events = await collect(handle.events)
        guard case let .finished(terminal) = events.last else {
            return XCTFail("finished must be terminal")
        }

        XCTAssertEqual(terminal.progress.issueCount, 1)
        XCTAssertEqual(terminal.progress.issueCounts, [
            ScanIssueCount(category: .recoverableIO, count: 1),
        ])
        XCTAssertEqual(terminal.warnings, [.recoverableIO(code: 24)])
    }

    func testRootPermissionFailureKeepsIssueAndReportsUnrecoverableRootIO() async throws {
        try await assertRootEnumerationFailure(
            TraversalEnumerationFailure(issue: .permissionDenied),
            reports: .permissionDenied,
            fatal: .unrecoverableRootIO
        )
    }

    func testRootDescriptorExhaustionKeepsIssueAndReportsUnrecoverableRootIO() async throws {
        // 24 is EMFILE.
        try await assertRootEnumerationFailure(
            TraversalEnumerationFailure(issue: .recoverableIO(code: 24)),
            reports: .recoverableIO(code: 24),
            fatal: .unrecoverableRootIO
        )
    }

    func testRootIOErrorKeepsIssueAndReportsUnrecoverableRootIO() async throws {
        // 5 is EIO.
        try await assertRootEnumerationFailure(
            TraversalEnumerationFailure(issue: .recoverableIO(code: 5)),
            reports: .recoverableIO(code: 5),
            fatal: .unrecoverableRootIO
        )
    }

    func testUntypedRootFailureKeepsIssueAndReportsUnrecoverableRootIO() async throws {
        struct RootUnreadable: Error {}
        try await assertRootEnumerationFailure(
            RootUnreadable(),
            reports: .unexpectedTraversalFailure,
            fatal: .unrecoverableRootIO
        )
    }

    func testRootDisappearanceKeepsIssueAndReportsRootLost() async throws {
        try await assertRootEnumerationFailure(
            TraversalEnumerationFailure(issue: .vanishedOrReplaced),
            reports: .vanishedOrReplaced,
            fatal: .rootLost
        )
    }

    func testRepeatedDirectoryAliasIsNeverScheduledAfterOwnershipIsEstablished() async throws {
        let identity = StorageIdentity.hardLink(StorageObjectKey(
            scope: VolumeScopeID(low: 1),
            object: 77
        ))
        let firstDirectory = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [TraversalEntry(record: DiscoveredEntry(
                displayName: "first-only.bin",
                kind: .regularFile,
                reportedBytes: 1
            ))])
        }
        let aliasDirectory = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [TraversalEntry(record: DiscoveredEntry(
                displayName: "must-not-appear.bin",
                kind: .regularFile,
                reportedBytes: 100
            ))])
        }
        let root = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "z-first-directory",
                        kind: .directory,
                        reportedBytes: 0,
                        storageIdentity: identity
                    ),
                    directory: firstDirectory
                ),
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "a-later-alias",
                        kind: .directory,
                        reportedBytes: 0,
                        storageIdentity: identity
                    ),
                    directory: aliasDirectory
                ),
            ])
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "root", kind: .directory, reportedBytes: 0),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }))
        let events = await collect(handle.events)
        guard case let .finished(terminal) = events.last else {
            return XCTFail("finished must be terminal")
        }

        XCTAssertEqual(terminal.progress.discoveredNodes, 4)
        XCTAssertEqual(terminal.progress.knownBytes, 1)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 3
        ))
        XCTAssertFalse(hierarchy.items.contains { $0.displayName == "must-not-appear.bin" })
    }

    func testMemoryPressureEvictsCachesWithoutChangingRetainedResult() async throws {
        let tree = FakeDirectory(entries: [
            .file("alpha", 7),
            .file("beta", 11),
        ])
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(for: tree)))
        _ = await collect(handle.events)

        let before = try await service.summary(handle.id)
        let hierarchy = try await service.projection(HierarchyQuery(
            scan: handle.id,
            focusedNode: NodeID(rawValue: 0),
            visibleDepth: 1
        ))
        let represented = hierarchy.items.map(\.record.id)
        let page = try await service.listPage(ListQuery(
            scan: handle.id,
            representedNodes: represented
        ))

        let warning = await service.handleMemoryPressure(.warning)
        XCTAssertEqual(warning.listSnapshots, 1)
        XCTAssertFalse(warning.treeSnapshot)
        do {
            _ = try await service.listPage(ListQuery(
                scan: handle.id,
                representedNodes: [],
                snapshot: page.snapshot
            ))
            XCTFail("evicted list snapshot must expire")
        } catch {
            XCTAssertEqual(error as? QueryError, .querySnapshotExpired)
        }

        _ = try await service.summary(handle.id)
        let critical = await service.handleMemoryPressure(.critical)
        XCTAssertEqual(critical.listSnapshots, 0)
        XCTAssertTrue(critical.treeSnapshot)

        let after = try await service.summary(handle.id)
        XCTAssertEqual(after.scan, before.scan)
        XCTAssertEqual(after.revision, before.revision)
        XCTAssertEqual(after.state, before.state)
        XCTAssertEqual(after.nodeCount, before.nodeCount)
        XCTAssertEqual(after.root, before.root)

        let rebuilt = try await service.listPage(ListQuery(
            scan: handle.id,
            representedNodes: represented
        ))
        XCTAssertEqual(rebuilt.revision, page.revision)
        XCTAssertEqual(rebuilt.items.map(\.record.id), page.items.map(\.record.id))
    }

    func testLocalAndNonLocalSchedulersUseTheirBoundedDefaults() async throws {
        let localProbe = ConcurrencyProbe(peak: 8)
        let local = try await runProbedScan(media: .localSolidState, probe: localProbe)
        XCTAssertEqual(local, 8)

        let networkProbe = ConcurrencyProbe(peak: 2)
        let network = try await runProbedScan(media: .nonLocal, probe: networkProbe)
        XCTAssertEqual(network, 2)
    }

    func testExplicitDirectoryConcurrencyOverrideRemainsBounded() async throws {
        let fourProbe = ConcurrencyProbe(peak: 4)
        let four = try await runProbedScan(
            media: .nonLocal,
            probe: fourProbe,
            maximumConcurrentDirectories: 4
        )
        XCTAssertEqual(four, 4)

        let cappedProbe = ConcurrencyProbe(peak: 12)
        let capped = try await runProbedScan(
            media: .nonLocal,
            probe: cappedProbe,
            maximumConcurrentDirectories: 1_000
        )
        XCTAssertEqual(capped, 12)
    }

    func testRootDefaultConcurrencyReplacesTheMediaDefaultButNotTheRequest() async throws {
        let rootProbe = ConcurrencyProbe(peak: 3)
        let root = try await runProbedScan(media: .localSolidState, probe: rootProbe, rootDefault: 3)
        XCTAssertEqual(root, 3)

        let requestProbe = ConcurrencyProbe(peak: 4)
        let requested = try await runProbedScan(
            media: .localSolidState,
            probe: requestProbe,
            maximumConcurrentDirectories: 4,
            rootDefault: 3
        )
        XCTAssertEqual(requested, 4)
    }

    func testEnumeratedDirectoryWorkIsReleasedBeforeTraversalEnds() async throws {
        // The first directory's source owns adapter state (on Windows an
        // open directory handle). Once it has been enumerated the runner
        // must not keep it alive for the rest of the traversal.
        let released = ReleaseFlag()
        let observedWhileRunning = ReleaseFlag()
        let second = TraversalDirectory { _, _ in
            for _ in 0 ..< 200 where !released.isSet {
                try await Task.sleep(for: .milliseconds(10))
            }
            if released.isSet { observedWhileRunning.set() }
            return TraversalEnumeration(entries: [])
        }
        // Only the first directory's source holds the state.
        let root = TraversalDirectory { _, _ in
            let state = AdapterStateLifetime(released)
            let first = TraversalDirectory { _, _ in
                withExtendedLifetime(state) {}
                return TraversalEnumeration(entries: [])
            }
            return TraversalEnumeration(entries: [
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "first",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: first
                ),
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "second",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: second
                ),
            ])
        }
        let token = ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token,
            maximumConcurrentDirectories: 1
        ))
        let events = await collect(handle.events)
        guard case .finished = events.last else {
            return XCTFail("expected a finished scan")
        }
        XCTAssertTrue(observedWhileRunning.isSet)
    }

    func testWorkersTakePendingFoldersWhileTheRunnerIsHeldUntilTooManyResultsWait() async throws {
        // One folder at a time. The runner is held once it has taken the
        // root's and the first leaf's results. The worker goes on listing
        // leaves itself while at most one result waits, so two more results
        // wait and three leaves are listed. A worker that waited for the
        // runner would list two; one with no bound, all twelve.
        let listed = LockedCounter()
        let leaves = (0..<12).map { index in
            TraversalEntry(
                record: DiscoveredEntry(displayName: "d\(index)", kind: .directory, reportedBytes: 0),
                directory: TraversalDirectory { _, _ in
                    listed.increment()
                    return TraversalEnumeration(entries: [])
                }
            )
        }
        let taken = LockedCounter()
        let held = AsyncGate()
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: { point in
            guard point == .resultTaken, taken.increment() == 2 else { return }
            await held.release()
            await proceed.wait()
        })
        let handle = try await service.startScan(ScanRequest(
            root: token(TraversalDirectory { _, _ in TraversalEnumeration(entries: leaves) }),
            maximumConcurrentDirectories: 1
        ))
        let (reached, _) = await race(scanEventTimeout) { await held.wait() }
        XCTAssertTrue(reached, "expected the runner to take the first leaf's result within \(scanEventTimeout)")

        let (ranAhead, _) = await race(scanEventTimeout) {
            while listed.value < 3, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
            return listed.value >= 3
        }
        XCTAssertTrue(ranAhead, "expected three leaves listed while the runner is held; listed \(listed.value)")
        // simplified: an unbounded worker lists the remaining leaves within
        // this pause on any usable host; a slower one would pass unnoticed.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(listed.value, 3, "at most twice the limit of results may wait for the runner")

        await proceed.release()
        let events = await collect(handle.events)
        guard case .finished = events.last else {
            return XCTFail("expected a finished scan")
        }
        XCTAssertEqual(listed.value, 12)
    }

    func testAnIdleWorkerWaitsForTheNextFolderInsteadOfEnding() async throws {
        // One folder at a time down a chain of nine: after each listing no
        // folder is pending until the runner inserts the next. A worker that
        // ended whenever it found none would be started again for every
        // folder; one that waits is started once.
        let listed = LockedCounter()
        var directory = TraversalDirectory { _, _ in
            listed.increment()
            return TraversalEnumeration(entries: [])
        }
        for depth in 1...8 {
            let child = directory
            directory = TraversalDirectory { _, _ in
                listed.increment()
                return TraversalEnumeration(entries: [TraversalEntry(
                    record: DiscoveredEntry(displayName: "d\(depth)", kind: .directory, reportedBytes: 0),
                    directory: child
                )])
            }
        }
        let started = LockedCounter()
        let service = ScanService(suspensionProbe: { point in
            if point == .traversalWorkerStarted { started.increment() }
        })
        let handle = try await service.startScan(ScanRequest(
            root: token(directory),
            maximumConcurrentDirectories: 1
        ))
        let events = await collect(handle.events)
        guard case .finished = events.last else {
            return XCTFail("expected a finished scan")
        }
        XCTAssertEqual(listed.value, 9)
        XCTAssertEqual(started.value, 1)
    }

    func testAReturnedListingsNamesBufferGathersALaterFoldersNames() async throws {
        // A chain of four folders, listed one at a time, each lending its
        // entries as the macOS and Linux adapters do. The runner returns each
        // listing once the store has its children, so one listing serves
        // every folder, and the root's names buffer, emptied in place, holds
        // the third folder's names.
        let adapter = LendingAdapter()
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token(adapter.folder(["a", "b", "c"])),
            maximumConcurrentDirectories: 1
        ))
        let events = await collect(handle.events)
        guard case .finished = events.last else {
            return XCTFail("expected a finished scan")
        }
        XCTAssertEqual(adapter.listingsMade, 1)
        XCTAssertEqual(adapter.listingsReturned, 4)
        let lent = adapter.lent
        XCTAssertEqual(lent.map(\.count), [5, 5, 5, 4])
        XCTAssertEqual(lent.count, 4)
        if lent.count == 4 {
            XCTAssertEqual(lent[2].storage, lent[0].storage)
            XCTAssertEqual(lent[3].storage, lent[1].storage)
        }

        let root = NodeID(rawValue: 0)
        var paths: [String] = []
        var pending = [(root, "")]
        while let (parent, prefix) = pending.popLast() {
            let page = try await service.treeChildren(TreeChildrenQuery(
                scan: handle.id, root: root, parent: parent
            ))
            for row in page.items {
                paths.append(prefix + row.displayName)
                if row.hasChildren { pending.append((row.record.id, prefix + row.displayName + "/")) }
            }
        }
        XCTAssertEqual(paths.sorted(), ["a", "a/b", "a/b/c", "a/b/c/file", "a/b/file", "a/file", "file"])
    }

    func testAReturnedListingWiderThanTheLimitGivesUpItsStorage() {
        // A listing keeps its entries' and names' storage for a folder of up
        // to `pooledEntryLimit` entries, and gives both up for a wider one,
        // so no pooled listing keeps a rare wide folder's size.
        let pool = LendingAdapter()
        for (width, keeps) in [(pooledEntryLimit, true), (pooledEntryLimit + 1, false)] {
            let listing = TraversalListing()
            var names = PackedNameScratch()
            let span = Array("x".utf8).withUnsafeBytes { names.append($0) }
            do {
                let buffer = listing.lend(from: pool, names: &names)
                let entry = TraversalEntry(record: DiscoveredEntry(
                    name: DiscoveredName(packed: buffer, span: span),
                    kind: .regularFile,
                    reportedBytes: 1
                ))
                for _ in 0 ..< width { listing.append(entry) }
            }
            listing.returnToPool()
            // The next lend gives the adapter's scratch the listing's names
            // storage, as it was returned.
            var returnedNames = PackedNameScratch()
            _ = listing.lend(from: pool, names: &returnedNames)
            XCTAssertEqual(listing.entries.capacity >= width, keeps, "\(width) entries")
            XCTAssertEqual(returnedNames.buffer.capacity > 0, keeps, "\(width) entries' names")
            XCTAssertTrue(listing.entries.isEmpty)
            XCTAssertTrue(returnedNames.buffer.isEmpty)
        }
    }

    /// A Windows or NTFS name packs its UTF-8 display and UTF-16LE comparison
    /// bytes: both must equal the owned name the adapters made
    /// before, an unpaired surrogate repaired in the display as before.
    func testPackedUTF16NamesMatchTheOwnedNames() {
        let cases: [[UInt16]] = [
            Array("a".utf16),
            Array("a name longer than fifteen bytes.txt".utf16),
            Array("h\u{E9}llo w\u{F6}rld".utf16),
            [0x0065, 0x0301],
            [0xD83D, 0xDE00],
            [0xD800],
            [0xDC00],
            [0xD800, 0x0061],
            [0xDC00, 0xD83D, 0xDE00],
        ]
        var scratch = PackedNameScratch()
        let spans = cases.map { units in units.withUnsafeBufferPointer { scratch.append(utf16: $0) } }
        let buffer = scratch.buffer
        for (units, span) in zip(cases, spans) {
            let packed = DiscoveredName(packed: buffer, span: span)
            let owned = DiscoveredName(
                display: String(decoding: units, as: UTF16.self),
                comparison: units.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }
            )
            XCTAssertEqual(Array(packed.display.utf8), Array(owned.display.utf8), "\(units)")
            XCTAssertEqual(packed.comparison, owned.comparison, "\(units)")
            XCTAssertEqual(packed, owned, "\(units)")
            XCTAssertTrue(span.comparisonStart.isMultiple(of: 2), "\(units)")
        }
    }

    func testStalledConsumerRetainsControlEventsAndAtMostTwoNotices() async throws {
        let children = (0..<12).map { index in
            FakeItem.directory(
                "d\(index)",
                FakeDirectory(entries: [], delay: .milliseconds(25))
            )
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token(for: FakeDirectory(entries: children), media: .nonLocal),
            progress: ProgressPolicy(
                minimumInterval: .milliseconds(20),
                maximumInterval: .milliseconds(20),
                changeThreshold: 1
            )
        ))

        // Drain only after completion: every notice is then already buffered,
        // so coalescing leaves at most two. A live consumer could get more.
        // simplified: polls the summary each millisecond, as no public wait
        // for completion leaves events unconsumed; such a wait would replace it.
        let deadline = ContinuousClock.now.advanced(by: scanEventTimeout)
        var state = try await service.summary(handle.id).state
        while state == .active, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
            state = try await service.summary(handle.id).state
        }
        XCTAssertEqual(state, .completed, "expected completion within \(scanEventTimeout)")
        let events = await collect(handle.events)
        XCTAssertLessThanOrEqual(events.filter(\.isChanged).count, 2)
        guard case .started = events.first else { return XCTFail("started was dropped") }
        guard case .finished = events.last else { return XCTFail("terminal was dropped") }
    }

    func testEverySentChangeNoticeCarriesTheProgressTheStoreHolds() async throws {
        // One folder at a time: the root, a and b are listed at once, then
        // each leaf fails its listing after 30 ms, so with a 20 ms policy the
        // completion it ends (a1; a2 and a; b1, b and the root) sends a
        // notice each time.
        func file(_ name: String, _ bytes: UInt64) -> TraversalEntry {
            TraversalEntry(record: DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: bytes))
        }
        func folder(_ name: String, _ directory: TraversalDirectory) -> TraversalEntry {
            TraversalEntry(
                record: DiscoveredEntry(displayName: name, kind: .directory, reportedBytes: 0),
                directory: directory
            )
        }
        func listing(_ entries: [TraversalEntry]) -> TraversalDirectory {
            TraversalDirectory { _, _ in TraversalEnumeration(entries: entries) }
        }
        let failing = TraversalDirectory { _, _ in
            try await Task.sleep(for: .milliseconds(30))
            throw TraversalEnumerationFailure(issue: .permissionDenied)
        }
        let root = listing([
            file("r", 7),
            folder("a", listing([file("f", 5), folder("a1", failing), folder("a2", failing)])),
            folder("b", listing([folder("b1", failing)])),
        ])
        let ledger = NoticeLedger(failingFolders: ["a1", "a2", "b1"])
        let service = ScanService(suspensionProbe: { point in
            guard point == .changeNoticeSent else { return }
            await ledger.recordStore()
        })
        let handle = try await service.startScan(ScanRequest(
            root: token(root),
            progress: ProgressPolicy(
                minimumInterval: .milliseconds(20),
                maximumInterval: .milliseconds(20),
                changeThreshold: 1
            ),
            maximumConcurrentDirectories: 1
        ))
        await ledger.attach(service: service, scan: handle.id)
        let events = await collect(handle.events)
        guard case let .finished(terminal) = events.last else {
            return XCTFail("expected a finished scan")
        }

        let attribution = terminal.stageTimings.replayAttribution
        let held = await ledger.progressByRevision
        let errors = await ledger.errors
        XCTAssertEqual(errors, [])
        XCTAssertGreaterThanOrEqual(attribution.progressEmissionCount, 3)
        let sent = await ledger.sentCount
        XCTAssertEqual(UInt64(sent), attribution.progressEmissionCount)
        let notices = events.compactMap { event -> ScanChangeNotice? in
            if case let .changed(notice) = event { return notice }
            return nil
        }
        XCTAssertFalse(notices.isEmpty)
        for notice in notices {
            XCTAssertEqual(notice.progress, held[notice.revision], "notice at revision \(notice.revision.rawValue)")
        }
        // Store calls: the root's start, 3 insertions, 3 completion cascades,
        // 6 at the end, and for each sent notice its progress and revision.
        XCTAssertEqual(attribution.storeCallCount, 13 + 2 * attribution.progressEmissionCount)
    }

    func testDisabledProgressStillDeliversControlEvents() async throws {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token(for: FakeDirectory(entries: [.file("leaf", 1)])),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))

        let events = await collect(handle.events)
        XCTAssertFalse(events.contains(where: \.isChanged))
        guard case .started = events.first else { return XCTFail("started was dropped") }
        guard case .finished = events.last else { return XCTFail("finished was dropped") }
    }

    func testCancellationDrainsAndRetainsPartialResult() async throws {
        // The runner starts a child only after inserting the root's entries.
        // Each child signals entry, then holds until cancelled, so the scan
        // can neither stay root-only nor finish before it is cancelled.
        let childEntered = AsyncGate()
        let held = AsyncGate()
        let slow = TraversalDirectory { _, _ in
            await childEntered.release()
            await held.wait()
            try Task.checkCancellation()
            return TraversalEnumeration(entries: [TraversalEntry(record: DiscoveredEntry(
                displayName: "leaf",
                kind: .regularFile,
                reportedBytes: 1
            ))])
        }
        let root = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: (0..<20).map { index in
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "slow\(index)",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: slow
                )
            })
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: .localSolidState
            )
        }))
        let (entered, _) = await race(scanEventTimeout) { await childEntered.wait() }
        XCTAssertTrue(entered, "expected a child enumeration within \(scanEventTimeout)")
        let clock = ContinuousClock()
        let start = clock.now
        await service.cancelScan(handle.id)
        let events = await collect(handle.events)
        let elapsed = start.duration(to: clock.now)

        guard case let .cancelled(terminal) = events.last else {
            return XCTFail("cancelled must be terminal")
        }
        XCTAssertEqual(terminal.reason, .requested)
        XCTAssertLessThan(elapsed, .milliseconds(250))
        let measuredDrain = try XCTUnwrap(terminal.stageTimings.cancellationDrain)
        XCTAssertLessThan(measuredDrain, .milliseconds(250))
        XCTAssertLessThanOrEqual(measuredDrain, elapsed)
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.state, .cancelled(.requested))
        XCTAssertGreaterThan(summary.nodeCount, 1)
        XCTAssertNotEqual(summary.root.completeness, .complete)
    }

    func testCompletedVolumeReconciliationAndMutationGuard() async throws {
        let identity = Array("volume".utf8)
        func source(_ used: UInt64?, capacity: UInt64 = 1_000) -> VolumeReconciliationSource {
            VolumeReconciliationSource(initial: VolumeStatistics(
                identity: identity,
                capacityBytes: 1_000,
                usedBytes: 100
            )) {
                used.map { VolumeStatistics(
                    identity: identity,
                    capacityBytes: capacity,
                    usedBytes: $0
                ) }
            }
        }

        let positive = ScanService()
        let positiveHandle = try await positive.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("reachable", 40)]),
            reconciliation: source(100)
        )))
        _ = await collect(positiveHandle.events)
        let positiveSummary = try await positive.summary(positiveHandle.id)
        XCTAssertEqual(positiveSummary.state, .completed)
        XCTAssertEqual(positiveSummary.unaccountedSpace?.bytes, 60)

        let equal = ScanService()
        let equalHandle = try await equal.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("reachable", 40)]),
            reconciliation: source(40)
        )))
        _ = await collect(equalHandle.events)
        let equalSummary = try await equal.summary(equalHandle.id)
        XCTAssertNil(equalSummary.unaccountedSpace)

        // An allocated total above the used bytes is a completed scan, not a
        // stale one, and arms change monitoring like any completed scan.
        let probe = InvalidationProbe()
        let overlapping = ScanService()
        let overlappingHandle = try await overlapping.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("reachable", 40)]),
            reconciliation: source(39),
            invalidation: probe.source
        )))
        let overlappingEvents = await collect(overlappingHandle.events)
        guard case .finished? = overlappingEvents.last else {
            return XCTFail("an overlapping allocation must finish")
        }
        XCTAssertFalse(overlappingEvents.contains {
            if case .snapshotInvalidated = $0 { true } else { false }
        })
        let overlappingSummary = try await overlapping.summary(overlappingHandle.id)
        XCTAssertEqual(overlappingSummary.state, .completed)
        XCTAssertNil(overlappingSummary.unaccountedSpace)
        await overlapping.snapshotDidBecomeVisible(overlappingHandle.id)
        XCTAssertEqual(probe.beginCount, 1)
        probe.signal()
        let next = await collect(overlappingHandle.events, until: "snapshot invalidation") { _ in true }
        guard case .snapshotInvalidated? = next.first else {
            return XCTFail("expected snapshot invalidation after an external change")
        }
        let invalidatedState = try await overlapping.summary(overlappingHandle.id).state
        XCTAssertEqual(invalidatedState, .stale)

        let resized = ScanService()
        let resizedHandle = try await resized.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("reachable", 40)]),
            reconciliation: source(100, capacity: 2_000)
        )))
        _ = await collect(resizedHandle.events)
        let resizedSummary = try await resized.summary(resizedHandle.id)
        XCTAssertEqual(resizedSummary.state, .completed)
        XCTAssertNil(resizedSummary.unaccountedSpace)

        let unavailable = ScanService()
        let unavailableHandle = try await unavailable.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("reachable", 40)]),
            reconciliation: source(nil)
        )))
        _ = await collect(unavailableHandle.events)
        let unavailableSummary = try await unavailable.summary(unavailableHandle.id)
        XCTAssertEqual(unavailableSummary.state, .completed)
        XCTAssertNil(unavailableSummary.unaccountedSpace)

        let crossing = ScanService()
        let crossingHandle = try await crossing.startScan(ScanRequest(
            root: token(
                for: FakeDirectory(entries: [.file("reachable", 40)]),
                reconciliation: source(100)
            ),
            mountPolicy: .crossMountedVolumes
        ))
        _ = await collect(crossingHandle.events)
        let crossingSummary = try await crossing.summary(crossingHandle.id)
        XCTAssertEqual(crossingSummary.state, .completed)
        XCTAssertNil(crossingSummary.unaccountedSpace)
    }

    func testCompletedSnapshotInvalidationMarksTreeStaleWithoutChangingTotals() async throws {
        let probe = InvalidationProbe()
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("leaf", 7)], delay: .milliseconds(100)),
            invalidation: probe.source
        )))
        probe.signal()
        _ = await collect(handle.events)
        let before = try await service.summary(handle.id)
        XCTAssertEqual(before.state, .completed)
        XCTAssertEqual(probe.discardedBeforeMonitoring, 1)

        await service.snapshotDidBecomeVisible(handle.id)
        probe.signal()
        // The next event, whatever it is, must be the invalidation.
        let next = await collect(handle.events, until: "snapshot invalidation") { _ in true }
        guard case let .snapshotInvalidated(notice) = next.first else {
            return XCTFail("expected snapshot invalidation")
        }
        let after = try await service.summary(handle.id)
        XCTAssertEqual(notice.revision, after.revision)
        XCTAssertEqual(after.state, .stale)
        XCTAssertEqual(after.root.aggregateBytes, before.root.aggregateBytes)
        XCTAssertEqual(after.nodeCount, before.nodeCount)
    }

    func testCancellationBeforeFinalProgressYieldsCancelledTerminal() async throws {
        let entered = AsyncGate()
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: holding(.finalProgress, entered: entered, proceed: proceed))
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("leaf", 7)])
        )))
        try await assertCancellationWins(service, handle, entered: entered, proceed: proceed)
    }

    func testCancellationBeforeRootRecordYieldsCancelledTerminal() async throws {
        let entered = AsyncGate()
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: holding(.rootRecord, entered: entered, proceed: proceed))
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("leaf", 7)])
        )))
        try await assertCancellationWins(service, handle, entered: entered, proceed: proceed)
    }

    func testCancellationDuringCompletionSampleYieldsCancelledTerminal() async throws {
        let entered = AsyncGate()
        let proceed = AsyncGate()
        let initial = VolumeStatistics(
            identity: Array("volume".utf8),
            capacityBytes: 1_000,
            usedBytes: 100
        )
        // The sample cannot throw and need not observe cancellation, so this
        // one returns normally after the scan is cancelled.
        let source = VolumeReconciliationSource(initial: initial) {
            await entered.release()
            await proceed.wait()
            return initial
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("reachable", 40)]),
            reconciliation: source
        )))
        try await assertCancellationWins(service, handle, entered: entered, proceed: proceed)
    }

    func testFinishedResultKeepsMonitoringAndMutationInvalidationAfterLateCancellation() async throws {
        let entered = AsyncGate()
        let proceed = AsyncGate()
        let probe = InvalidationProbe(activation: .scanCompletion)
        let service = ScanService(suspensionProbe: holding(.finalProgress, entered: entered, proceed: proceed))
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("leaf", 7)]),
            invalidation: probe.source
        )))
        let (reached, _) = await race(scanEventTimeout) { await entered.wait() }
        XCTAssertTrue(reached, "expected the runner at its final progress within \(scanEventTimeout)")
        await proceed.release()
        let events = await collect(handle.events)
        guard case .finished? = events.last else {
            return XCTFail("expected a finished terminal; got " + (events.last.map { "\($0)" } ?? "no event"))
        }
        await service.cancelScan(handle.id)
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.state, .completed)
        XCTAssertEqual(probe.beginCount, 1, "a completed result arms scan-completion monitoring")
        await service.filesystemOperationDidMutate(handle.id)
        let next = await collect(handle.events, until: "snapshot invalidation") { _ in true }
        guard case let .snapshotInvalidated(notice)? = next.first else {
            return XCTFail("expected snapshot invalidation")
        }
        let after = try await service.summary(handle.id)
        XCTAssertEqual(notice.revision, after.revision)
        XCTAssertEqual(after.state, .stale)
    }

    func testImmediateReplacementAfterFinishedTerminal() async throws {
        try await assertImmediateReplacement(
            of: FakeDirectory(entries: [.file("leaf", 7)]).source,
            expected: "finished"
        ) { if case .finished = $0 { true } else { false } }
    }

    func testImmediateReplacementAfterCancelledTerminal() async throws {
        let entered = AsyncGate()
        let proceed = AsyncGate()
        let root = TraversalDirectory { _, _ in
            await entered.release()
            await proceed.wait()
            return TraversalEnumeration(entries: [])
        }
        try await assertImmediateReplacement(
            of: root,
            cancellingAt: (entered, proceed),
            expected: "cancelled"
        ) { if case .cancelled = $0 { true } else { false } }
    }

    func testImmediateReplacementAfterFailedTerminal() async throws {
        struct RootUnreadable: Error {}
        try await assertImmediateReplacement(
            of: TraversalDirectory { _, _ in throw RootUnreadable() },
            expected: "failed"
        ) { if case .failed = $0 { true } else { false } }
    }

    func testMutationDuringTerminalHandoffFollowsTheTerminal() async throws {
        let entered = AsyncGate()
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: holding(.retained, entered: entered, proceed: proceed))
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("leaf", 7)])
        )))
        let (reached, _) = await race(scanEventTimeout) { await entered.wait() }
        XCTAssertTrue(reached, "expected the scan retained before its terminal within \(scanEventTimeout)")
        // Retained but not yet published: the invalidation is accepted and
        // must still reach the consumer after the terminal.
        await service.filesystemOperationDidMutate(handle.id)
        await proceed.release()
        let events = await collect(handle.events, until: "snapshot invalidation") {
            if case .snapshotInvalidated = $0 { true } else { false }
        }
        guard events.count >= 2,
              case .finished = events[events.count - 2],
              case .snapshotInvalidated = events[events.count - 1] else {
            return XCTFail("expected the terminal, then the invalidation; got \(events.suffix(2))")
        }
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.state, .stale)
    }

    func testConcurrentPresentationAcknowledgementsArmMonitoringOnce() async throws {
        let arrivals = ConcurrencyProbe(peak: 2)
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: { point in
            guard point == .acknowledgement else { return }
            await arrivals.enter()
            await proceed.wait()
        })
        let probe = InvalidationProbe()
        let handle = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("leaf", 7)]),
            invalidation: probe.source
        )))
        _ = await collect(handle.events)
        let first = Task { await service.snapshotDidBecomeVisible(handle.id) }
        let second = Task { await service.snapshotDidBecomeVisible(handle.id) }
        let (bothHeld, _) = await race(scanEventTimeout) { await arrivals.barrier.wait() }
        XCTAssertTrue(bothHeld, "expected both acknowledgements past their state read within \(scanEventTimeout)")
        await proceed.release()
        await first.value
        await second.value
        XCTAssertEqual(probe.beginCount, 1, "a presentation-gated source arms exactly once")
        probe.signal()
        let next = await collect(handle.events, until: "snapshot invalidation") { _ in true }
        guard case .snapshotInvalidated? = next.first else {
            return XCTFail("expected snapshot invalidation")
        }
        let summary = try await service.summary(handle.id)
        XCTAssertEqual(summary.state, .stale)
    }

    func testAcknowledgementRacingReplacementLeavesReplacementMonitoring() async throws {
        let entered = AsyncGate()
        let proceed = AsyncGate()
        let service = ScanService(suspensionProbe: holding(.acknowledgement, entered: entered, proceed: proceed))
        let replacedProbe = InvalidationProbe()
        let currentProbe = InvalidationProbe()
        let replaced = try await service.startScan(ScanRequest(root: token(
            for: FakeDirectory(entries: [.file("old", 7)]),
            invalidation: replacedProbe.source
        )))
        _ = await collect(replaced.events)
        let acknowledgement = Task { await service.snapshotDidBecomeVisible(replaced.id) }
        let (held, _) = await race(scanEventTimeout) { await entered.wait() }
        XCTAssertTrue(held, "expected the acknowledgement past its state read within \(scanEventTimeout)")

        let rootEntered = AsyncGate()
        let rootProceed = AsyncGate()
        let current = try await service.startScan(ScanRequest(root: token(
            TraversalDirectory { _, _ in
                await rootEntered.release()
                await rootProceed.wait()
                return TraversalEnumeration(entries: [])
            },
            invalidation: currentProbe.source
        )), replacing: replaced.id)
        let (traversing, _) = await race(scanEventTimeout) { await rootEntered.wait() }
        XCTAssertTrue(traversing, "expected the replacement traversing within \(scanEventTimeout)")
        await proceed.release()
        await acknowledgement.value
        XCTAssertEqual(replacedProbe.beginCount, 0, "a replaced scan must not arm monitoring")
        await assertUnknownScan(service, replaced.id)

        await rootProceed.release()
        _ = await collect(current.events)
        await assertUnknownScan(service, replaced.id)
        await service.snapshotDidBecomeVisible(current.id)
        XCTAssertEqual(currentProbe.beginCount, 1, "the current scan keeps its own pending source")
        currentProbe.signal()
        let next = await collect(current.events, until: "snapshot invalidation") { _ in true }
        guard case let .snapshotInvalidated(notice)? = next.first else {
            return XCTFail("expected snapshot invalidation")
        }
        XCTAssertEqual(notice.scan, current.id)
    }

    /// Cancels while the runner is held at a suspension before its terminal
    /// commit, then checks that the terminal, the committed store state and
    /// replacement readiness agree.
    func testAFolderListedInBlocksCountsEachBlockBeforeItsListingEnds() async throws {
        // The root sends a block of two files and a folder, then holds its
        // listing until the test has read the scan's node count; its last
        // block is one more file.
        @Sendable func file(_ name: String, _ bytes: UInt64) -> TraversalEntry {
            TraversalEntry(record: DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: bytes))
        }
        let sub = TraversalDirectory { _, _ in
            TraversalEnumeration(entries: [file("s1", 1), file("s2", 2)])
        }
        let proceed = AsyncGate()
        let root = TraversalDirectory.listedInBlocks { _, _, blocks in
            blocks.deliver(TraversalEnumeration(entries: [
                file("a", 10),
                file("b", 20),
                TraversalEntry(
                    record: DiscoveredEntry(displayName: "sub", kind: .directory, reportedBytes: 0),
                    directory: sub
                ),
            ]))
            await proceed.wait()
            return TraversalEnumeration(entries: [file("c", 30)])
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token(root),
            progress: ProgressPolicy(emitsChangeNotices: false)
        ))
        // The deadline only turns a scanner that never counts the block
        // into a failure rather than a hang.
        let deadline = ContinuousClock.now + .seconds(10)
        var during = try await service.summary(handle.id)
        while during.nodeCount < 4, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            during = try await service.summary(handle.id)
        }
        await proceed.release()
        _ = await collect(handle.events)
        let after = try await service.summary(handle.id)

        XCTAssertGreaterThanOrEqual(during.nodeCount, 4, "the first block is counted while the folder is listed")
        XCTAssertEqual(during.root.lifecycle, .enumerating, "the folder stays incomplete until its last block")
        XCTAssertEqual(after.nodeCount, 7)
        XCTAssertEqual(after.root.aggregateBytes, 63)
        XCTAssertEqual(after.root.lifecycle, .complete)
    }

    func testPartsOfAFolderAreInsertedInListingOrderWhenTheyFinishOutOfOrder() async throws {
        // The root offers its blocks as parts for idle workers.
        // Its first offer finds none idle, so it makes that block itself.
        // Its next three are offered until a worker takes each: the first
        // part waits until the second is made and the test has read the
        // scan, and the third reports an issue in place of entries. The
        // listing's own last block follows.
        @Sendable func file(_ name: String) -> TraversalEntry {
            TraversalEntry(record: DiscoveredEntry(displayName: name, kind: .regularFile, reportedBytes: 1))
        }
        // The waits' limits only turn a part that is never made, or never
        // taken, into a failure rather than a hang.
        let secondMade = DispatchSemaphore(value: 0)
        let firstMayFinish = DispatchSemaphore(value: 0)
        let parts: [@Sendable () -> TraversalEnumeration] = [
            {
                _ = secondMade.wait(timeout: .now() + 10)
                _ = firstMayFinish.wait(timeout: .now() + 10)
                return TraversalEnumeration(entries: [file("b")])
            },
            {
                defer { secondMade.signal() }
                return TraversalEnumeration(entries: [file("c")])
            },
            { TraversalEnumeration(entries: [], issues: [.recoverableIO(code: 5)]) },
        ]
        let listed = AsyncGate()
        let root = TraversalDirectory.listedInBlocks { _, _, blocks in
            let first: @Sendable () -> TraversalEnumeration = { TraversalEnumeration(entries: [file("a")]) }
            if !blocks.deliver(part: first) { blocks.deliver(first()) }
            let deadline = ContinuousClock.now + .seconds(10)
            for part in parts {
                while !blocks.deliver(part: part), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
            await listed.release()
            return TraversalEnumeration(entries: [file("d")])
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token(root),
            progress: ProgressPolicy(emitsChangeNotices: false),
            maximumConcurrentDirectories: 4
        ))
        await listed.wait()
        let during = try await service.summary(handle.id)
        firstMayFinish.signal()
        let events = await collect(handle.events)
        let after = try await service.summary(handle.id)
        let children = try await service.treeChildren(TreeChildrenQuery(
            scan: handle.id, root: after.root.id, parent: after.root.id
        )).items
        guard case let .finished(terminal) = events.last else {
            return XCTFail("finished must be terminal")
        }

        XCTAssertEqual(during.root.lifecycle, .enumerating, "the folder waits for its unmade first part")
        XCTAssertEqual(
            children.sorted { $0.record.id < $1.record.id }.map(\.displayName),
            ["a", "b", "c", "d"],
            "the parts' entries are inserted in listing order, the first part's before the second's"
        )
        XCTAssertEqual(after.root.lifecycle, .complete)
        XCTAssertEqual(after.root.aggregateBytes, 4)
        XCTAssertNotEqual(after.root.completeness, .complete, "the failed part leaves the folder incomplete")
        XCTAssertEqual(terminal.progress.issueCounts, [ScanIssueCount(category: .recoverableIO, count: 1)])
        XCTAssertEqual(terminal.warnings, [.recoverableIO(code: 5)])
    }

    private func assertCancellationWins(
        _ service: ScanService,
        _ handle: ScanHandle,
        entered: AsyncGate,
        proceed: AsyncGate,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let (reached, _) = await race(scanEventTimeout) { await entered.wait() }
        XCTAssertTrue(reached, "expected the runner at its suspension within \(scanEventTimeout)", file: file, line: line)
        await service.cancelScan(handle.id)
        await proceed.release()
        let events = await collect(handle.events, file: file, line: line)
        let summary = try await service.summary(handle.id)
        guard case let .cancelled(cancelled)? = events.last else {
            return XCTFail(
                "expected a cancelled terminal over store state \(summary.state); got "
                    + (events.last.map { "\($0)" } ?? "no event"),
                file: file,
                line: line
            )
        }
        XCTAssertEqual(summary.state, .cancelled(.requested), file: file, line: line)
        XCTAssertEqual(cancelled.reason, .requested, file: file, line: line)
        XCTAssertEqual(cancelled.revision, summary.revision, file: file, line: line)
        XCTAssertEqual(cancelled.completeness, summary.root.completeness, file: file, line: line)
        XCTAssertNotEqual(cancelled.completeness, .complete, file: file, line: line)
        let next = try await service.startScan(
            ScanRequest(root: token(for: FakeDirectory(entries: []))),
            replacing: handle.id
        )
        _ = await collect(next.events, file: file, line: line)
    }

    /// Starts a replacement the moment a terminal arrives. The probe holds the
    /// old runner task open after publication until that attempt is made, so
    /// the attempt cannot pass merely by losing a race to the handoff.
    private func assertImmediateReplacement(
        of root: TraversalDirectory,
        cancellingAt gates: (entered: AsyncGate, proceed: AsyncGate)? = nil,
        expected: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        where isExpected: @escaping @Sendable (ScanEvent) -> Bool
    ) async throws {
        let attempted = AsyncGate()
        let service = ScanService(suspensionProbe: { point in
            guard point == .terminalPublished else { return }
            // An unstructured task, so a cancelled runner still holds here.
            await Task { _ = await race(scanEventTimeout) { await attempted.wait() } }.value
        })
        let handle = try await service.startScan(ScanRequest(root: token(root)))
        if let gates {
            let (reached, _) = await race(scanEventTimeout) { await gates.entered.wait() }
            XCTAssertTrue(reached, "expected the root enumeration within \(scanEventTimeout)", file: file, line: line)
            await service.cancelScan(handle.id)
            await gates.proceed.release()
        }
        let events = await collect(handle.events, file: file, line: line)
        XCTAssertTrue(
            events.last.map(isExpected) == true,
            "expected a \(expected) terminal; got " + (events.last.map { "\($0)" } ?? "no event"),
            file: file,
            line: line
        )
        do {
            let next = try await service.startScan(
                ScanRequest(root: token(for: FakeDirectory(entries: [.file("next", 1)]))),
                replacing: handle.id
            )
            await attempted.release()
            _ = await collect(next.events, file: file, line: line)
        } catch {
            await attempted.release()
            XCTFail(
                "replacement right after the \(expected) terminal failed: \(error)",
                file: file,
                line: line
            )
        }
    }

    /// Scans a root whose enumeration throws `error` and checks the failed
    /// terminal: its fatal error, and `issue` alone in warnings and counts.
    private func assertRootEnumerationFailure(
        _ error: any Error,
        reports issue: EntryIssue,
        fatal: ScanFatalError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token(TraversalDirectory { _, _ in throw error })
        ))
        let events = await collect(handle.events, file: file, line: line)
        guard case let .failed(terminal) = events.last else {
            return XCTFail(
                "expected a failed terminal; got " + (events.last.map { "\($0)" } ?? "no event"),
                file: file,
                line: line
            )
        }
        XCTAssertEqual(terminal.error, fatal, file: file, line: line)
        XCTAssertEqual(terminal.warnings, [issue], file: file, line: line)
        XCTAssertEqual(terminal.progress.issueCount, 1, file: file, line: line)
        XCTAssertEqual(
            terminal.progress.issueCounts,
            [ScanIssueCount(category: issue.category, count: 1)],
            file: file,
            line: line
        )
    }

    private func assertUnknownScan(
        _ service: ScanService,
        _ id: ScanID,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await service.summary(id)
            XCTFail("replaced scan \(id) is queryable again", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? QueryError, .unknownScan, file: file, line: line)
        }
    }

    private func runProbedScan(
        media: ScanMediaClass,
        probe: ConcurrencyProbe,
        maximumConcurrentDirectories: Int? = nil,
        rootDefault: Int? = nil
    ) async throws -> Int {
        let root = TraversalDirectory {
            _, _ in
            TraversalEnumeration(entries: (0..<16).map { index in
                TraversalEntry(
                    record: DiscoveredEntry(
                        displayName: "d\(index)",
                        kind: .directory,
                        reportedBytes: 0
                    ),
                    directory: TraversalDirectory { _, _ in
                        await probe.enter()
                        let released = await probe.barrier.wait()
                        await probe.leave()
                        if !released { throw CancellationError() }
                        return TraversalEnumeration(entries: [])
                    }
                )
            })
        }
        let token = ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: root,
                metric: .allocatedBytes,
                mediaClass: media,
                defaultConcurrentDirectories: rootDefault
            )
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: token,
            maximumConcurrentDirectories: maximumConcurrentDirectories
        ))
        // A scheduler admitting fewer than `peak` never opens the barrier:
        // fail, then cancel the scan, which frees the held workers.
        let (reached, _) = await race(scanEventTimeout) { await probe.barrier.wait() }
        if !reached {
            let observed = await probe.maximum
            XCTFail("expected \(probe.peak) concurrent workers within \(scanEventTimeout); peak \(observed)")
            await service.cancelScan(handle.id)
        }
        _ = await collect(handle.events)
        return await probe.maximum
    }

    private func token(
        for directory: FakeDirectory,
        media: ScanMediaClass = .localUnknown,
        reconciliation: VolumeReconciliationSource? = nil,
        invalidation: SnapshotInvalidationSource? = nil
    ) -> ScanRootToken {
        token(
            directory.source,
            media: media,
            reconciliation: reconciliation,
            invalidation: invalidation
        )
    }

    private func token(
        _ directory: TraversalDirectory,
        media: ScanMediaClass = .localUnknown,
        reconciliation: VolumeReconciliationSource? = nil,
        invalidation: SnapshotInvalidationSource? = nil
    ) -> ScanRootToken {
        ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "root",
                    kind: .directory,
                    reportedBytes: 0
                ),
                directory: directory,
                metric: .allocatedBytes,
                mediaClass: media,
                reconciliation: reconciliation,
                invalidation: invalidation
            )
        }
    }

    private func projectionSignature(_ item: VisualizationProjectionItem) -> String {
        let ancestry = item.ancestry.map { String($0.rawValue) }.joined(separator: ".")
        let source: String
        switch item.source {
        case .node:
            source = "node"
        case .smallObjectAggregate:
            source = "aggregate"
        }
        return "\(source):\(item.id.rawValue):\(item.parent?.rawValue.description ?? "-"):"
            + "\(item.depth):\(item.branchIndex):\(ancestry):\(item.weight):"
            + "\(item.aggregateMemberCount):\(item.flags.rawValue):"
            + "\(item.hasHiddenDescendants):\(item.hiddenDescendantDepth)"
    }
}

/// Bounds every scanner test wait. These in-memory scans finish in
/// milliseconds, so this is generous on a loaded host, yet a lost event
/// still fails its test instead of hanging the package-test run.
let scanEventTimeout: Duration = .seconds(10)

/// Collects events until `isExpected` matches one. If none does within
/// `timeout`, or the stream ends first, fails the calling test naming
/// `expected` and the last observation, after cancelling and joining the
/// consumer.
func collect(
    _ stream: ScanEventStream,
    until expected: String = "a traversal terminal",
    timeout: Duration = scanEventTimeout,
    file: StaticString = #filePath,
    line: UInt = #line,
    where isExpected: @escaping @Sendable (ScanEvent) -> Bool = { $0.isTraversalTerminal }
) async -> [ScanEvent] {
    let (events, timedOut) = await race(timeout) {
        var events: [ScanEvent] = []
        // A cancelled consumer's `next()` returns nil, ending the loop.
        for await event in stream {
            events.append(event)
            if isExpected(event) { break }
        }
        return events
    }
    if events.last.map(isExpected) != true {
        let reason = timedOut ? "within \(timeout)" : "before the stream ended"
        XCTFail(
            "expected \(expected) \(reason); last observation: "
                + (events.last.map { "\($0)" } ?? "no event"),
            file: file,
            line: line
        )
    }
    return events
}

/// Runs `operation` against `timeout`. When the deadline comes first, the
/// operation is cancelled and still joined, so its partial result returns.
func race<T: Sendable>(
    _ timeout: Duration,
    _ operation: @escaping @Sendable () async -> T
) async -> (result: T, timedOut: Bool) {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        var result: T?
        var timedOut = false
        for await outcome in group {
            if let outcome { result = outcome } else if result == nil { timedOut = true }
            group.cancelAll()
        }
        // The operation always returns, so the group yields its result.
        return (result!, timedOut)
    }
}

private indirect enum FakeItem: Sendable {
    case file(String, UInt64)
    case directory(String, FakeDirectory)
}

private struct FakeDirectory: Sendable {
    let entries: [FakeItem]
    let delay: Duration

    init(entries: [FakeItem], delay: Duration = .zero) {
        self.entries = entries
        self.delay = delay
    }

    var source: TraversalDirectory {
        TraversalDirectory { [entries, delay] _, _ in
            if delay > .zero { try await Task.sleep(for: delay) }
            return TraversalEnumeration(entries: entries.map { item in
                switch item {
                case let .file(name, bytes):
                    TraversalEntry(record: DiscoveredEntry(
                        displayName: name,
                        kind: .regularFile,
                        reportedBytes: bytes
                    ))
                case let .directory(name, directory):
                    TraversalEntry(
                        record: DiscoveredEntry(
                            displayName: name,
                            kind: .directory,
                            reportedBytes: 0
                        ),
                        directory: directory.source
                    )
                }
            })
        }
    }
}

private final class ReleaseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

private final class AdapterStateLifetime: Sendable {
    private let released: ReleaseFlag

    init(_ released: ReleaseFlag) {
        self.released = released
    }

    deinit {
        released.set()
    }
}

/// Lends each folder's entries as the macOS and Linux adapters do:
/// one scratch gathers the folder's names, which a pooled listing
/// takes in exchange for its own emptied buffer.
private final class LendingAdapter: TraversalListingPool, @unchecked Sendable {
    /// Where a lent folder's names were stored, and their bytes.
    struct Lent {
        let storage: UnsafeRawPointer?
        let count: Int
    }

    private let lock = NSLock()
    private var names = PackedNameScratch()
    private var pooled: [TraversalListing] = []
    private var made = 0
    private var returned = 0
    private var lentNames: [Lent] = []

    var listingsMade: Int { lock.withLock { made } }
    var listingsReturned: Int { lock.withLock { returned } }
    var lent: [Lent] { lock.withLock { lentNames } }

    func checkIn(_ listing: TraversalListing) {
        lock.withLock {
            returned += 1
            pooled.append(listing)
        }
    }

    /// A folder holding a file and, unless `path` is empty, the folder named
    /// by its first name, which holds the rest.
    func folder(_ path: ArraySlice<String>) -> TraversalDirectory {
        TraversalDirectory { [self] _, _ in
            lock.withLock {
                let file = Array("file".utf8).withUnsafeBytes { names.append($0) }
                let child = path.first.map { name in Array(name.utf8).withUnsafeBytes { names.append($0) } }
                let listing: TraversalListing
                if let reused = pooled.popLast() {
                    listing = reused
                } else {
                    made += 1
                    listing = TraversalListing()
                }
                let buffer = listing.lend(from: self, names: &names)
                lentNames.append(Lent(storage: buffer.withUnsafeBytes { $0.baseAddress }, count: buffer.count))
                listing.append(TraversalEntry(record: DiscoveredEntry(
                    name: DiscoveredName(packed: buffer, span: file),
                    kind: .regularFile,
                    reportedBytes: 1
                )))
                if let child {
                    listing.append(TraversalEntry(
                        record: DiscoveredEntry(
                            name: DiscoveredName(packed: buffer, span: child),
                            kind: .directory,
                            reportedBytes: 0
                        ),
                        directory: folder(path.dropFirst())
                    ))
                }
                return TraversalEnumeration(lending: listing, issues: [], stageTimings: nil)
            }
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private actor ConcurrencyProbe {
    private var current = 0
    private(set) var maximum = 0
    /// Released once `peak` workers are inside together. Entered workers
    /// hold here, so none leaves before the peak is observed.
    /// simplified: a scheduler admitting more than `peak` is caught only if
    /// the extra workers enter before the held ones leave; an exact upper
    /// bound would need the scheduler to report its admissions.
    let barrier = AsyncGate()
    let peak: Int

    init(peak: Int) {
        self.peak = peak
    }

    func enter() async {
        current += 1
        maximum = max(maximum, current)
        if current == peak { await barrier.release() }
    }

    func leave() {
        current -= 1
    }
}

/// A suspension probe that holds the scanner at `point`, opening `entered`
/// on arrival, until `proceed` opens or the held task is cancelled.
private func holding(
    _ point: ScanSuspensionPoint,
    entered: AsyncGate,
    proceed: AsyncGate
) -> @Sendable (ScanSuspensionPoint) async -> Void {
    { reached in
        guard reached == point else { return }
        await entered.release()
        await proceed.wait()
    }
}

private actor AsyncGate {
    private var released = false
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiter = 0

    /// Returns true on release, or false once the waiting task is cancelled,
    /// so a held fixture worker never outlives a cancelled scan.
    @discardableResult
    func wait() async -> Bool {
        guard !released else { return true }
        let id = nextWaiter
        nextWaiter += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // The handler may already have run; it found no waiter.
                guard !Task.isCancelled else { return continuation.resume(returning: false) }
                waiters[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        released = true
        let current = waiters.values
        waiters.removeAll(keepingCapacity: false)
        for waiter in current { waiter.resume(returning: true) }
    }

    private func cancelWaiter(_ id: Int) {
        waiters.removeValue(forKey: id)?.resume(returning: false)
    }
}

/// At each sent change notice, while the runner waits at `changeNoticeSent`,
/// records the progress its scan's store then holds, by revision: nodes,
/// completed and pending folders, the root's bytes, and one permission issue
/// per completed folder in `failingFolders`.
private actor NoticeLedger {
    private let failingFolders: Set<String>
    private weak var service: ScanService?
    private var scan: ScanID?
    private let attached = AsyncGate()
    private(set) var progressByRevision: [Revision: ScanProgress] = [:]
    private(set) var sentCount = 0
    private(set) var errors: [String] = []

    init(failingFolders: Set<String>) {
        self.failingFolders = failingFolders
    }

    func attach(service: ScanService, scan: ScanID) async {
        self.service = service
        self.scan = scan
        await attached.release()
    }

    func recordStore() async {
        await attached.wait()
        sentCount += 1
        guard let service, let scan else { return errors.append("ledger detached") }
        do {
            let summary = try await service.summary(scan)
            var folders = [(name: "root", record: summary.root)]
            var pending = [summary.root.id]
            while let parent = pending.popLast() {
                let page = try await service.treeChildren(TreeChildrenQuery(
                    scan: scan, root: summary.root.id, parent: parent, pageSize: 1_000
                ))
                if page.nextCursor != nil { errors.append("unexpected second page") }
                for row in page.items where row.record.kind == .directory {
                    folders.append((row.displayName, row.record))
                    pending.append(row.record.id)
                }
            }
            let completed = folders.filter { $0.record.lifecycle == .complete }
            let issues = UInt64(completed.filter { failingFolders.contains($0.name) }.count)
            progressByRevision[summary.revision] = ScanProgress(
                discoveredNodes: UInt64(summary.nodeCount),
                completedContainers: UInt64(completed.count),
                pendingContainers: UInt64(folders.count - completed.count),
                knownBytes: summary.root.aggregateBytes,
                issueCount: issues,
                issueCounts: issues == 0 ? [] : [ScanIssueCount(category: .permissionDenied, count: issues)]
            )
        } catch {
            errors.append("\(error)")
        }
    }
}

private final class InvalidationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<Void>.Continuation
    private(set) var events: AsyncStream<Void>
    private let activation: SnapshotInvalidationActivation
    private var monitoring = false
    private var discarded = 0
    private var begins = 0

    init(activation: SnapshotInvalidationActivation = .resultPresentation) {
        self.activation = activation
        let pair = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        events = pair.stream
        continuation = pair.continuation
    }

    deinit { continuation.finish() }

    var source: SnapshotInvalidationSource {
        SnapshotInvalidationSource(
            events: events,
            retaining: self,
            activation: activation,
            beginMonitoring: { [weak self] in self?.beginMonitoring() }
        )
    }

    var discardedBeforeMonitoring: Int {
        lock.withLock { discarded }
    }

    var beginCount: Int {
        lock.withLock { begins }
    }

    func signal() {
        let shouldYield = lock.withLock {
            if monitoring { return true }
            discarded += 1
            return false
        }
        if shouldYield { continuation.yield(()) }
    }

    private func beginMonitoring() {
        lock.withLock {
            monitoring = true
            begins += 1
        }
    }
}

private extension ScanEvent {
    var isChanged: Bool {
        if case .changed = self { return true }
        return false
    }

    var isTraversalTerminal: Bool {
        switch self {
        case .finished, .cancelled, .failed: true
        case .started, .changed, .snapshotInvalidated: false
        }
    }
}
