#if os(Windows)
import DiskitFrontendCore
import DiskitLocalization
import DiskitProductCore
import DiskitScanner
import DiskitWindowsAdapter
import DiskitWindowsMFT
import DiskitWindowsMFTAdapter
import Dispatch
import Foundation

extension FrontendEnvironment {
    static func native() -> Self {
        let adapter = WindowsMetadataAdapter()
        var environment = Self(scanRoot: { adapter.scanRootToken(atPath: $0) })
        environment.pathSeparator = "\\"
        // The shared presentation policy of Linux and macOS: depth 12 and the
        // 0.01% small-object threshold; Sunburst projects it to 5–8 rings.
        environment.presentationDepth = PresentationPolicy.hierarchyDepth
        environment.presentationFraction = PresentationPolicy.smallObjectFraction
        // File Type mode groups both charts by type, as on Linux (D8 decision).
        environment.supportsFileTypeGrouping = true
        environment.inspectionPath = { target, root, _ in
            // The shared session has revalidated this retained identity. The
            // path is for read-only shell inspection; Gather actions go
            // through `prepareGathered`. A name a Win32 path can't reproduce
            // exactly is refused, so the shell never acts on a different item.
            var path = root
            for raw in target.relativePathComponents {
                guard let name = try WindowsRawComponent(utf16LE: raw).win32PathComponent else {
                    throw QueryError.inspectionTargetUnavailable
                }
                if !path.hasSuffix("\\") && !path.hasSuffix("/") { path += "\\" }
                path += name
            }
            return path
        }
        // Gathered items are bound to the scanned object and act through the
        // handle that passed revalidation, after a standard or an MFT scan.
        environment.prepareGathered = { target, root in
            let prepared = try WindowsGatheredActions.prepare(target, root: root)
            return FrontendGatheredTarget { action, destination, decide in
                try await WindowsGatheredActions.perform(
                    action: action, target: prepared, destination: destination,
                    revalidate: { try await target.revalidate() }, decide: decide)
            }
        }
        environment.validateMFTOptions = { followLinks, crossVolumes in
            guard !followLinks, !crossVolumes else {
                throw NTFSSemanticTraversalAdapterError.invalidIndex
            }
        }
        environment.prepareMFT = { options, update in
            try WindowsScanPreparation.prepare(options, update: update)
        }
        return environment
    }
}

enum MFTScanTargetError: Error, Equatable, CustomStringConvertible, ProductMessageError {
    case identityMismatch(path: String)

    var productMessage: ProductMessage {
        switch self {
        case let .identityMismatch(path): ProductMessage(.mft_identity_mismatch, arguments: ["path": path])
        }
    }

    var description: String { productMessage.english }
}

private enum WindowsScanPreparation {
    static func prepare(_ options: FrontendMFTOptions,
                        update: @Sendable (FrontendPreparationUpdate) -> Void) throws -> FrontendPreparedScan {
        try mftRootToken(path: options.path, pathUTF16: options.pathUTF16 ?? Array(options.path.utf16),
            maximumReadSize: options.maximumReadSize,
            reusesReadBuffer: options.reusesReadBuffer,
            avoidsCommonAttributeCopy: options.avoidsCommonAttributeCopy,
            usesContiguousDisplayNameDecoding: options.usesContiguousDisplayNameDecoding,
            collectTreeStoreAttribution: options.collectTreeStoreAttribution,
            useSingleProbeNameInterning: options.useSingleProbeNameInterning,
            collectEdgeAttribution: options.collectEdgeAttribution, update: update)
    }

    private struct MFTPreparationTimings: Sendable {
        let readAndParseMilliseconds: UInt64
        let maximumReadSizeBytes: UInt64
        let reusesReadBuffer: Bool
        let rawReadMilliseconds: UInt64
        let rawReadCount: UInt64
        let rawReadBytes: UInt64
        let rawReadBufferAllocationCount: UInt64
        let recordFramingMilliseconds: UInt64
        let recordParseMilliseconds: UInt64
        let semanticConsumeMilliseconds: UInt64
        let hydratedRecordMilliseconds: UInt64
        let hydratedRecordCount: UInt64
        let semanticIndexMilliseconds: UInt64
        let semanticIndexBuildTimings: NTFSSemanticIndexBuildTimings
        let graphAdapterMilliseconds: UInt64
        let usesContiguousDisplayNameDecoding: Bool
        let edgeAttribution: NTFSEdgeMaterializationAttribution?
        let treeStoreAttribution: TreeStoreInsertionAttribution?
        let recordReleaseMilliseconds: UInt64
    }

    private static func mftRootToken(
        path pathValue: String,
        pathUTF16: [UInt16],
        maximumReadSize: Int,
        reusesReadBuffer: Bool,
        avoidsCommonAttributeCopy: Bool,
        usesContiguousDisplayNameDecoding: Bool,
        collectTreeStoreAttribution: Bool,
        useSingleProbeNameInterning: Bool,
        collectEdgeAttribution: Bool,
        update: @Sendable (FrontendPreparationUpdate) -> Void
    ) throws -> FrontendPreparedScan {
        // The name walk below takes the stored spelling, so a case alias or
        // 8.3 component in the supplied path still finds its record.
        let (path, identity): (NTFSSemanticAbsolutePath, NTFSPathIdentity)
        do {
            (path, identity) = try NTFSPathIdentity.normalize(utf16: pathUTF16)
        } catch NTFSInventoryError.io(_, let code) {
            // People read the root's open failure as an ordinary scan reports it.
            throw WindowsMetadataAdapter().rootOpenStartError(code)
        }
        // simplified: the change watch opens the root by its String path, and
        // one that does not reproduce the units would watch another folder, so
        // that root is not watched and its result never reads as stale. The
        // upgrade opens the watch from the units.
        let watchesRoot = Array(pathValue.utf16) == pathUTF16
        let semantic = try NTFSSemanticMFTReader.read(
            driveRoot: path.driveRoot,
            maximumReadSize: maximumReadSize,
            reusesReadBuffer: reusesReadBuffer,
            avoidsCommonAttributeCopy: avoidsCommonAttributeCopy,
            isCancelled: { Task.isCancelled },
            progress: { value in
                update(.progress(parsedRecords: value.parsedRecordCount, logicalBytes: value.logicalBytesRead,
                    totalBytes: value.totalLogicalBytes, totalRecords: value.totalRecordSlots))
            },
            willBuildIndex: {
                update(.stage(
                    phase: "mft-index",
                    text: ProductMessage(.bridge_indexing).english
                ))
            }
        )
        let stream = semantic.summary
        guard !stream.stream.wasCancelled else {
            throw CancellationError()
        }
        let index = semantic.index
        let graphStartedAt = DispatchTime.now().uptimeNanoseconds
        update(.stage(
            phase: "mft-graph",
            text: ProductMessage(.bridge_preparing_graph).english
        ))
        guard let rootNode = index.nodes.first(where: {
            $0.identity.recordNumber == 5
        }) else {
            throw NTFSSemanticTraversalAdapterError.missingRoot
        }
        let volumeRoot = NTFSFileReference(
            rawValue: 5 | UInt64(rootNode.identity.sequenceNumber) << 48
        )
        let selected = path.components.isEmpty
            ? volumeRoot
            : try index.resolve(from: volumeRoot, components: path.components)
        // Names resolve the record; the path's own file ID must agree, so a
        // junction, mount point or case alias never projects another subtree.
        guard identity.matches(
            selected, volumeSerialNumber: stream.geometry.volumeSerialNumber
        ) else {
            throw MFTScanTargetError.identityMismatch(path: pathValue)
        }
        let subtree = selected == volumeRoot
            ? index
            : try index.projectedIndex(root: selected, isCancelled: { Task.isCancelled })
        let edgeAttribution = collectEdgeAttribution
            ? NTFSEdgeMaterializationAttribution()
            : nil
        let treeStoreAttribution = collectTreeStoreAttribution
            ? TreeStoreInsertionAttribution(
                nameInterningStrategy: useSingleProbeNameInterning
                    ? .singleProbe
                    : .separateLookupAndInsertion
            )
            : nil
        let adapter = try NTFSSemanticTraversalAdapter(
            index: subtree,
            root: selected,
            volumeSerialNumber: stream.geometry.volumeSerialNumber,
            invalidation: { [pathValue] in
                watchesRoot ? WindowsMetadataAdapter().mftSnapshotChangeSource(atPath: pathValue) : nil
            },
            edgeAttribution: edgeAttribution,
            usesContiguousDisplayNameDecoding:
                usesContiguousDisplayNameDecoding,
            reconciliation: selected == volumeRoot
                ? WindowsVolumeStatistics.reconciliationSource(volumePath: path.driveRoot)
                : nil,
            inspection: WindowsMetadataAdapter().mftInspectionResolver(
                atPath: pathValue,
                volumeSerialNumber: stream.geometry.volumeSerialNumber,
                rootReference: selected.rawValue
            )
        )
        let graphMilliseconds =
            (DispatchTime.now().uptimeNanoseconds - graphStartedAt) / 1_000_000
        let timings = MFTPreparationTimings(
            readAndParseMilliseconds:
                semantic.timings.readAndParseMilliseconds,
            maximumReadSizeBytes:
                semantic.timings.maximumReadSizeBytes,
            reusesReadBuffer:
                semantic.timings.reusesReadBuffer,
            rawReadMilliseconds:
                semantic.timings.rawReadMilliseconds,
            rawReadCount:
                semantic.timings.rawReadCount,
            rawReadBytes:
                semantic.timings.rawReadBytes,
            rawReadBufferAllocationCount:
                semantic.timings.rawReadBufferAllocationCount,
            recordFramingMilliseconds:
                semantic.timings.recordFramingMilliseconds,
            recordParseMilliseconds:
                semantic.timings.recordParseMilliseconds,
            semanticConsumeMilliseconds:
                semantic.timings.semanticConsumeMilliseconds,
            hydratedRecordMilliseconds:
                semantic.timings.hydratedRecordMilliseconds,
            hydratedRecordCount:
                semantic.timings.hydratedRecordCount,
            semanticIndexMilliseconds:
                semantic.timings.semanticIndexMilliseconds,
            semanticIndexBuildTimings:
                semantic.timings.semanticIndexBuildTimings,
            graphAdapterMilliseconds: graphMilliseconds,
            usesContiguousDisplayNameDecoding:
                usesContiguousDisplayNameDecoding,
            edgeAttribution: edgeAttribution,
            treeStoreAttribution: treeStoreAttribution,
            recordReleaseMilliseconds: semantic.timings.recordReleaseMilliseconds
        )
        // A folder scan keeps only its projection; the whole-volume index is
        // freed off the scan's path. A volume scan's adapter keeps the index.
        releaseInBackground((semantic, index))
        let name = URL(fileURLWithPath: pathValue).lastPathComponent
        let displayName = name.isEmpty ? pathValue : name
        // The scanner-owned import builds the store in one pass; it
        // draws no partial charts. DISKIT_MFT_TRAVERSAL=1 selects generic
        // traversal, the developer control and oracle.
        let usesTreeImport =
            ProcessInfo.processInfo.environment["DISKIT_MFT_TRAVERSAL"] != "1"
        return FrontendPreparedScan(root: usesTreeImport
                ? adapter.importScanRootToken(displayName: displayName)
                : adapter.scanRootToken(displayName: displayName),
            treeStoreAttribution: treeStoreAttribution, performance: { elapsed, stages, projection in
                makePerformance(timings, scanElapsed: elapsed, stages: stages,
                    presentationProjection: projection).transport
            })
    }

    private static func makePerformance(
        _ mftPreparationTimings: MFTPreparationTimings,
        scanElapsed: Duration,
        stages: ScanStageTimings,
        presentationProjection: Duration
    ) -> BridgePerformance {
        return BridgePerformance(
            mftReadAndParseMilliseconds:
                mftPreparationTimings.readAndParseMilliseconds,
            maximumReadSizeBytes:
                mftPreparationTimings.maximumReadSizeBytes,
            reusesReadBuffer:
                mftPreparationTimings.reusesReadBuffer,
            rawReadMilliseconds:
                mftPreparationTimings.rawReadMilliseconds,
            rawReadCount:
                mftPreparationTimings.rawReadCount,
            rawReadBytes:
                mftPreparationTimings.rawReadBytes,
            rawReadBufferAllocationCount:
                mftPreparationTimings.rawReadBufferAllocationCount,
            recordFramingMilliseconds:
                mftPreparationTimings.recordFramingMilliseconds,
            recordParseMilliseconds:
                mftPreparationTimings.recordParseMilliseconds,
            semanticConsumeMilliseconds:
                mftPreparationTimings.semanticConsumeMilliseconds,
            hydratedRecordMilliseconds:
                mftPreparationTimings.hydratedRecordMilliseconds,
            hydratedRecordCount:
                mftPreparationTimings.hydratedRecordCount,
            semanticIndexMilliseconds:
                mftPreparationTimings.semanticIndexMilliseconds,
            semanticIndexBreakdown: BridgeSemanticIndexPerformance(
                mftPreparationTimings.semanticIndexBuildTimings
            ),
            graphAdapterMilliseconds:
                mftPreparationTimings.graphAdapterMilliseconds,
            usesContiguousDisplayNameDecoding:
                mftPreparationTimings.usesContiguousDisplayNameDecoding,
            scannerElapsedMilliseconds: milliseconds(scanElapsed),
            scannerReplayBreakdown: BridgeScannerReplayPerformance(
                stages,
                edgeAttribution: mftPreparationTimings.edgeAttribution,
                treeStoreAttribution:
                    mftPreparationTimings.treeStoreAttribution
            ),
            directoryEnumerationMilliseconds:
                milliseconds(stages.directoryEnumeration),
            adapterMetadataMilliseconds:
                milliseconds(stages.adapterMetadata),
            storeInsertionMilliseconds:
                milliseconds(stages.storeInsertion),
            eventDeliveryMilliseconds:
                milliseconds(stages.eventDelivery),
            terminalReconciliationMilliseconds:
                milliseconds(stages.terminalReconciliation),
            presentationProjectionMilliseconds:
                milliseconds(presentationProjection),
            recordReleaseMilliseconds:
                mftPreparationTimings.recordReleaseMilliseconds,
            enumeratedDirectories: stages.enumeratedDirectories,
            insertedNodes: stages.insertedNodes,
            deliveredEventsBeforeTerminal:
                stages.deliveredEventsBeforeTerminal
        )
    }
}

private func milliseconds(_ duration: Duration) -> UInt64 {
    let components = duration.components
    guard components.seconds >= 0 else { return 0 }
    let whole = UInt64(components.seconds) * 1_000
    let fractional = UInt64(max(0, components.attoseconds)) /
        1_000_000_000_000_000
    return whole + fractional
}

private struct BridgePerformance: Codable, Sendable {
    let mftReadAndParseMilliseconds: UInt64
    let maximumReadSizeBytes: UInt64
    let reusesReadBuffer: Bool
    let rawReadMilliseconds: UInt64
    let rawReadCount: UInt64
    let rawReadBytes: UInt64
    let rawReadBufferAllocationCount: UInt64
    let recordFramingMilliseconds: UInt64
    let recordParseMilliseconds: UInt64
    let semanticConsumeMilliseconds: UInt64
    let hydratedRecordMilliseconds: UInt64
    let hydratedRecordCount: UInt64
    let semanticIndexMilliseconds: UInt64
    let semanticIndexBreakdown: BridgeSemanticIndexPerformance
    let graphAdapterMilliseconds: UInt64
    let usesContiguousDisplayNameDecoding: Bool
    let scannerElapsedMilliseconds: UInt64
    let scannerReplayBreakdown: BridgeScannerReplayPerformance
    let directoryEnumerationMilliseconds: UInt64
    let adapterMetadataMilliseconds: UInt64
    let storeInsertionMilliseconds: UInt64
    let eventDeliveryMilliseconds: UInt64
    let terminalReconciliationMilliseconds: UInt64
    let presentationProjectionMilliseconds: UInt64
    let recordReleaseMilliseconds: UInt64
    let enumeratedDirectories: UInt64
    let insertedNodes: UInt64
    let deliveredEventsBeforeTerminal: UInt64
}

private struct BridgeScannerReplayPerformance: Codable, Sendable {
    let semanticChildEnumerationMilliseconds: UInt64
    let edgeMaterializationMilliseconds: UInt64
    let edgeMaterializationBreakdown:
        BridgeEdgeMaterializationPerformance?
    let treeStoreInsertionMilliseconds: UInt64
    let treeStoreInsertionBreakdown:
        BridgeTreeStoreInsertionPerformance?
    let insertionBatchCount: UInt64
    let emptyInsertionBatchCount: UInt64
    let maximumInsertionBatchSize: UInt64
    let progressNoteCount: UInt64
    let progressChangeCount: UInt64
    let progressEmissionCount: UInt64
    let coalescedProgressEmissionCount: UInt64
    let maximumAdaptiveProgressThreshold: UInt64

    init(
        _ stages: ScanStageTimings,
        edgeAttribution: NTFSEdgeMaterializationAttribution?,
        treeStoreAttribution: TreeStoreInsertionAttribution?
    ) {
        semanticChildEnumerationMilliseconds =
            milliseconds(stages.directoryEnumeration)
        edgeMaterializationMilliseconds =
            milliseconds(stages.adapterMetadata)
        edgeMaterializationBreakdown = edgeAttribution.map {
            BridgeEdgeMaterializationPerformance($0.snapshot())
        }
        treeStoreInsertionMilliseconds =
            milliseconds(stages.storeInsertion)
        treeStoreInsertionBreakdown = treeStoreAttribution.map {
            BridgeTreeStoreInsertionPerformance(
                $0.snapshot(),
                usesSingleProbeNameInterning:
                    $0.nameInterningStrategy == .singleProbe
            )
        }
        insertionBatchCount =
            stages.replayAttribution.insertionBatchCount
        emptyInsertionBatchCount =
            stages.replayAttribution.emptyInsertionBatchCount
        maximumInsertionBatchSize =
            stages.replayAttribution.maximumInsertionBatchSize
        progressNoteCount =
            stages.replayAttribution.progressNoteCount
        progressChangeCount =
            stages.replayAttribution.progressChangeCount
        progressEmissionCount =
            stages.replayAttribution.progressEmissionCount
        coalescedProgressEmissionCount =
            stages.replayAttribution.coalescedProgressEmissionCount
        maximumAdaptiveProgressThreshold =
            stages.replayAttribution.maximumAdaptiveProgressThreshold
    }
}

private struct BridgeTreeStoreInsertionPerformance: Codable, Sendable {
    let usesSingleProbeNameInterning: Bool
    let instrumentedNodeCount: UInt64
    let clockReadCount: UInt64
    let reusedNameCount: UInt64
    let newNameCount: UInt64
    let storedNameGrowthEventCount: UInt64
    let nameIndexGrowthEventCount: UInt64
    let validationAndPreparationMilliseconds: UInt64
    let nameInterningMilliseconds: UInt64
    let nameKeyConstructionMilliseconds: UInt64
    let existingNameLookupMilliseconds: UInt64
    let newNameInsertionMilliseconds: UInt64
    let storedNameAppendMilliseconds: UInt64
    let nameIndexInsertionMilliseconds: UInt64
    let nodeAndInspectionAppendMilliseconds: UInt64
    let storageOwnershipMilliseconds: UInt64
    let storageIdentityEntryCount: UInt64
    let storageNoIdentityEntryCount: UInt64
    let storageFirstOwnerAssignmentCount: UInt64
    let storageExistingOwnerCount: UInt64
    let storageOwnerReassignmentCount: UInt64
    let storageOwnerRetentionCount: UInt64
    let storageNoIdentityMilliseconds: UInt64
    let storageMemberAppendMilliseconds: UInt64
    let storageOwnerLookupAndFirstAssignmentMilliseconds: UInt64
    let storageLaterOwnerComparisonAndReassignmentMilliseconds: UInt64
    let aggregateAndReasonPropagationMilliseconds: UInt64
    let revisionMilliseconds: UInt64
    let lifecycleMilliseconds: UInt64
    let attributedMilliseconds: UInt64

    init(
        _ value: TreeStoreInsertionAttributionSnapshot,
        usesSingleProbeNameInterning: Bool
    ) {
        self.usesSingleProbeNameInterning =
            usesSingleProbeNameInterning
        instrumentedNodeCount = value.insertedNodeCount
        clockReadCount = value.clockReadCount
        reusedNameCount = value.reusedNameCount
        newNameCount = value.newNameCount
        storedNameGrowthEventCount = value.storedNameGrowthEventCount
        nameIndexGrowthEventCount = value.nameIndexGrowthEventCount
        validationAndPreparationMilliseconds =
            value.validationAndPreparationNanoseconds / 1_000_000
        nameInterningMilliseconds =
            value.nameInterningNanoseconds / 1_000_000
        nameKeyConstructionMilliseconds =
            value.nameKeyConstructionNanoseconds / 1_000_000
        existingNameLookupMilliseconds =
            value.existingNameLookupNanoseconds / 1_000_000
        newNameInsertionMilliseconds =
            value.newNameInsertionNanoseconds / 1_000_000
        storedNameAppendMilliseconds =
            value.storedNameAppendNanoseconds / 1_000_000
        nameIndexInsertionMilliseconds =
            value.nameIndexInsertionNanoseconds / 1_000_000
        nodeAndInspectionAppendMilliseconds =
            value.nodeAndInspectionAppendNanoseconds / 1_000_000
        storageOwnershipMilliseconds =
            value.storageOwnershipNanoseconds / 1_000_000
        storageIdentityEntryCount = value.storageIdentityEntryCount
        storageNoIdentityEntryCount = value.storageNoIdentityEntryCount
        storageFirstOwnerAssignmentCount =
            value.storageFirstOwnerAssignmentCount
        storageExistingOwnerCount = value.storageExistingOwnerCount
        storageOwnerReassignmentCount =
            value.storageOwnerReassignmentCount
        storageOwnerRetentionCount = value.storageOwnerRetentionCount
        storageNoIdentityMilliseconds =
            value.storageNoIdentityNanoseconds / 1_000_000
        storageMemberAppendMilliseconds =
            value.storageMemberAppendNanoseconds / 1_000_000
        storageOwnerLookupAndFirstAssignmentMilliseconds =
            value.storageOwnerLookupAndFirstAssignmentNanoseconds / 1_000_000
        storageLaterOwnerComparisonAndReassignmentMilliseconds =
            value.storageLaterOwnerComparisonAndReassignmentNanoseconds
            / 1_000_000
        aggregateAndReasonPropagationMilliseconds =
            value.aggregateAndReasonPropagationNanoseconds / 1_000_000
        revisionMilliseconds =
            value.revisionNanoseconds / 1_000_000
        lifecycleMilliseconds =
            value.lifecycleNanoseconds / 1_000_000
        attributedMilliseconds =
            (
                value.validationAndPreparationNanoseconds
                &+ value.nameInterningNanoseconds
                &+ value.nodeAndInspectionAppendNanoseconds
                &+ value.storageOwnershipNanoseconds
                &+ value.aggregateAndReasonPropagationNanoseconds
                &+ value.revisionNanoseconds
                &+ value.lifecycleNanoseconds
            ) / 1_000_000
    }
}

private struct BridgeEdgeMaterializationPerformance: Codable, Sendable {
    let instrumentedEdgeCount: UInt64
    let clockReadCount: UInt64
    let childNodeLookupMilliseconds: UInt64
    let classificationMilliseconds: UInt64
    let displayNameMilliseconds: UInt64
    let comparisonNameMilliseconds: UInt64
    let entryConstructionMilliseconds: UInt64
    let attributedMilliseconds: UInt64

    init(_ value: NTFSEdgeMaterializationAttributionSnapshot) {
        instrumentedEdgeCount = value.edgeCount
        clockReadCount = value.clockReadCount
        childNodeLookupMilliseconds =
            value.childNodeLookupNanoseconds / 1_000_000
        classificationMilliseconds =
            value.classificationNanoseconds / 1_000_000
        displayNameMilliseconds =
            value.displayNameNanoseconds / 1_000_000
        comparisonNameMilliseconds =
            value.comparisonNameNanoseconds / 1_000_000
        entryConstructionMilliseconds =
            value.entryConstructionNanoseconds / 1_000_000
        attributedMilliseconds =
            (
                value.childNodeLookupNanoseconds
                &+ value.classificationNanoseconds
                &+ value.displayNameNanoseconds
                &+ value.comparisonNameNanoseconds
                &+ value.entryConstructionNanoseconds
            ) / 1_000_000
    }
}

private struct BridgeSemanticIndexPerformance: Codable, Sendable {
    let recordClassificationMilliseconds: UInt64
    let extensionGroupingMilliseconds: UInt64
    let nodeConstructionMilliseconds: UInt64
    let nodeLookupMilliseconds: UInt64
    let edgeSortMilliseconds: UInt64
    let edgeConstructionMilliseconds: UInt64
    let indexLookupConstructionMilliseconds: UInt64
    let acyclicValidationMilliseconds: UInt64
    let inputRecordCount: UInt64
    let activeRecordCount: UInt64
    let baseRecordCount: UInt64
    let extensionRecordCount: UInt64
    let nodeCount: UInt64
    let edgeCount: UInt64
    let avoidsCommonAttributeCopy: Bool

    init(_ timings: NTFSSemanticIndexBuildTimings) {
        recordClassificationMilliseconds =
            timings.recordClassificationMilliseconds
        extensionGroupingMilliseconds =
            timings.extensionGroupingMilliseconds
        nodeConstructionMilliseconds =
            timings.nodeConstructionMilliseconds
        nodeLookupMilliseconds =
            timings.nodeLookupMilliseconds
        edgeSortMilliseconds = timings.edgeSortMilliseconds
        edgeConstructionMilliseconds =
            timings.edgeConstructionMilliseconds
        indexLookupConstructionMilliseconds =
            timings.indexLookupConstructionMilliseconds
        acyclicValidationMilliseconds =
            timings.acyclicValidationMilliseconds
        inputRecordCount = timings.inputRecordCount
        activeRecordCount = timings.activeRecordCount
        baseRecordCount = timings.baseRecordCount
        extensionRecordCount = timings.extensionRecordCount
        nodeCount = timings.nodeCount
        edgeCount = timings.edgeCount
        avoidsCommonAttributeCopy = timings.avoidsCommonAttributeCopy
    }
}

private extension BridgePerformance {
    var transport: FrontendPerformance {
        FrontendPerformance(self, presentationProjectionMilliseconds: presentationProjectionMilliseconds,
                            projecting: { self.projecting($0).transport })
    }

    func projecting(_ duration: Duration) -> BridgePerformance {
        let current = self
        return BridgePerformance(
            mftReadAndParseMilliseconds:
                current.mftReadAndParseMilliseconds,
            maximumReadSizeBytes:
                current.maximumReadSizeBytes,
            reusesReadBuffer:
                current.reusesReadBuffer,
            rawReadMilliseconds:
                current.rawReadMilliseconds,
            rawReadCount:
                current.rawReadCount,
            rawReadBytes:
                current.rawReadBytes,
            rawReadBufferAllocationCount:
                current.rawReadBufferAllocationCount,
            recordFramingMilliseconds:
                current.recordFramingMilliseconds,
            recordParseMilliseconds:
                current.recordParseMilliseconds,
            semanticConsumeMilliseconds:
                current.semanticConsumeMilliseconds,
            hydratedRecordMilliseconds:
                current.hydratedRecordMilliseconds,
            hydratedRecordCount:
                current.hydratedRecordCount,
            semanticIndexMilliseconds:
                current.semanticIndexMilliseconds,
            semanticIndexBreakdown:
                current.semanticIndexBreakdown,
            graphAdapterMilliseconds:
                current.graphAdapterMilliseconds,
            usesContiguousDisplayNameDecoding:
                current.usesContiguousDisplayNameDecoding,
            scannerElapsedMilliseconds:
                current.scannerElapsedMilliseconds,
            scannerReplayBreakdown:
                current.scannerReplayBreakdown,
            directoryEnumerationMilliseconds:
                current.directoryEnumerationMilliseconds,
            adapterMetadataMilliseconds:
                current.adapterMetadataMilliseconds,
            storeInsertionMilliseconds:
                current.storeInsertionMilliseconds,
            eventDeliveryMilliseconds:
                current.eventDeliveryMilliseconds,
            terminalReconciliationMilliseconds:
                current.terminalReconciliationMilliseconds,
            presentationProjectionMilliseconds:
                milliseconds(duration),
            recordReleaseMilliseconds:
                current.recordReleaseMilliseconds,
            enumeratedDirectories:
                current.enumeratedDirectories,
            insertedNodes:
                current.insertedNodes,
            deliveredEventsBeforeTerminal:
                current.deliveredEventsBeforeTerminal
        )
    }
}

/// The UI language's `operation.copy-suffix` and `operation.copy-number` text
/// (UTF-8), which Keep Both names on disk follow. Null
/// arguments are ignored.
@_cdecl("du_frontend_copy_names")
public func duFrontendCopyNames(_ suffix: UnsafePointer<CChar>?, _ number: UnsafePointer<CChar>?) {
    guard let suffix, let number else { return }
    let names = (suffix: String(cString: suffix), number: String(cString: number))
    WindowsGatheredActions.copyNames.withLock { $0 = names }
}
#endif
