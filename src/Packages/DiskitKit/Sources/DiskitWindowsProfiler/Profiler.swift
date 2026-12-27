import DiskitScanner
import DiskitWindowsAdapter
import Foundation

@main
struct DiskitWindowsProfiler {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--self-check"] { exit(await ProfilerSelfCheck.run() ? 0 : 1) }
        let options: ProfilerOptions
        switch parse(arguments) {
        case let .success(value):
            options = value
        case .failure(.usage):
            print(usage)
            return
        case let .failure(error):
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(2)
        }
        let directoryConcurrency = options.directoryConcurrency
        let metadataPermits = options.metadataPermits
        let watchSeconds = options.watchSeconds
        let signaturePath = options.signaturePath
        let production = options.production
        let strategy = options.streamBufferStrategy
        let metadataPipelineStrategy = options.metadataPipelineStrategy
        let mediaClassificationStrategy = options.mediaClassificationStrategy
        let path = options.path
        let adapterAttribution = WindowsScannerAttribution()
        let storeAttribution = TreeStoreInsertionAttribution()
        let service = ScanService()
        let handle: ScanHandle
        do {
            handle = production ? try await service.startScan(
                ScanRequest(
                    root: WindowsMetadataAdapter().scanRootToken(atPath: path),
                    progress: ProgressPolicy(emitsChangeNotices: false),
                    maximumConcurrentDirectories: signaturePath == nil
                        ? directoryConcurrency
                        : directoryConcurrency ?? 1
                )
            ) : try await service.startScan(
                ScanRequest(
                    root: WindowsMetadataAdapter(
                        scannerAttribution: adapterAttribution,
                        streamBufferStrategy: strategy,
                        metadataPipelineStrategy: metadataPipelineStrategy,
                        mediaClassificationStrategy: mediaClassificationStrategy,
                        metadataPermits: metadataPermits
                    ).scanRootToken(atPath: path),
                    progress: ProgressPolicy(emitsChangeNotices: false),
                    maximumConcurrentDirectories: directoryConcurrency
                ),
                treeStoreInsertionAttribution: storeAttribution
            )
        } catch {
            emit([
                "schemaVersion": 1,
                "path": path,
                "status": "startFailed",
                "error": String(describing: error),
            ])
            return
        }

        var status = "streamEnded"
        var elapsed: Duration = .zero
        var progress: ScanProgress?
        var stages: ScanStageTimings?
        for await event in handle.events {
            switch event {
            case let .finished(value):
                status = "finished"
                elapsed = value.elapsed
                progress = value.progress
                stages = value.stageTimings
            case let .cancelled(value):
                status = "cancelled"
                elapsed = value.elapsed
                progress = value.progress
                stages = value.stageTimings
            case let .failed(value):
                status = "failed"
                elapsed = value.elapsed
                progress = value.progress
                stages = value.stageTimings
            case .started, .changed, .snapshotInvalidated:
                continue
            }
            if stages != nil { break }
        }

        let summary = try? await service.summary(handle.id)
        let adapter = adapterAttribution.snapshot()
        let store = storeAttribution.snapshot()
        var report = settingsReport(options, adapter: adapter, store: store)
        report.merge([
            "schemaVersion": 1,
            "path": path,
            "status": status,
            "elapsedNanoseconds": nanoseconds(elapsed),
            "nodeCount": summary?.nodeCount ?? Int(progress?.discoveredNodes ?? 0),
            "allocatedBytes": summary?.root.aggregateBytes ?? progress?.knownBytes ?? 0,
            "issueCount": progress?.issueCount ?? 0,
        ]) { _, new in new }
        if let signaturePath, status == "finished", let summary, let progress {
            do {
                let rows = try await ProfilerSignature.rows(
                    service: service,
                    scan: handle.id,
                    root: summary.root.id,
                    progress: progress
                )
                try (rows.joined(separator: "\n") + "\n").write(
                    toFile: signaturePath,
                    atomically: true,
                    encoding: .utf8
                )
                report["signatureRows"] = rows.count
                report["signatureDigest"] = ProfilerSignature.digest(rows)
            } catch {
                report["signatureError"] = String(describing: error)
            }
        }
        if let watchSeconds, status == "finished" {
            report["watch"] = await ProfilerWatch.run(
                service: service,
                handle: handle,
                seconds: watchSeconds
            )
        }
        if let stages {
            report["scannerStages"] = [
                "directoryEnumerationNanoseconds":
                    nanoseconds(stages.directoryEnumeration),
                "adapterMetadataNanoseconds":
                    nanoseconds(stages.adapterMetadata),
                "storeInsertionNanoseconds":
                    nanoseconds(stages.storeInsertion),
                "eventDeliveryNanoseconds":
                    nanoseconds(stages.eventDelivery),
                "terminalReconciliationNanoseconds":
                    nanoseconds(stages.terminalReconciliation),
                "enumeratedDirectories": stages.enumeratedDirectories,
                "insertedNodes": stages.insertedNodes,
            ]
        }
        emit(report)
    }

    static let usage = "Usage: diskit-windows-profile " +
        "[--directories N] [--width N] [--permits N] [--watch-seconds N] " +
        "[--signature FILE] [--production | --fresh-stream-buffer | " +
        "--serial-metadata | --unknown-media] PATH | --self-check\n" +
        "--production and --signature refuse --width, --permits, " +
        "--fresh-stream-buffer, --serial-metadata and --unknown-media; " +
        "--serial-metadata refuses --width and --permits."

    /// Developer controls. `--production` scans through the
    /// public adapter without attribution, as the product does; the
    /// counts override concurrency within the request's own bounds. The
    /// product adapter's settings are fixed, so production and signature mode
    /// refuse the controls only the attributed adapter applies.
    static func parse(_ input: [String]) -> Result<ProfilerOptions, ProfilerArgumentError> {
        var arguments = input
        func takeCount(_ name: String) -> Int? {
            guard let index = arguments.firstIndex(of: name),
                  index + 1 < arguments.count,
                  let value = Int(arguments[index + 1]), value > 0
            else { return nil }
            arguments.removeSubrange(index ... index + 1)
            return value
        }
        let directoryConcurrency = takeCount("--directories")
        let pipelineWidth = takeCount("--width")
        let metadataPermits = takeCount("--permits")
        let watchSeconds = takeCount("--watch-seconds")
        // `--signature FILE` writes canonical rows of a one-directory-at-a-
        // time production scan, for comparing builds' results.
        var signaturePath: String?
        if let index = arguments.firstIndex(of: "--signature"),
           index + 1 < arguments.count {
            signaturePath = arguments[index + 1]
            arguments.removeSubrange(index ... index + 1)
        }
        let production = signaturePath != nil ||
            arguments.first == "--production"
        if arguments.first == "--production" { arguments.removeFirst() }
        guard let path = arguments.last, arguments.count <= 2 else { return .failure(.usage) }
        // The defaults are the product adapter's fixed settings
        // (`WindowsMetadataAdapter.init()`), so they describe both modes.
        var options = ProfilerOptions(
            path: path,
            production: production,
            signaturePath: signaturePath,
            directoryConcurrency: directoryConcurrency,
            metadataPermits: metadataPermits,
            watchSeconds: watchSeconds,
            streamBufferStrategy: .directoryScratch,
            metadataPipelineStrategy: .bounded(width: 8),
            mediaClassificationStrategy: .automatic
        )
        var requested: [String] = []
        if pipelineWidth != nil { requested.append("--width") }
        if metadataPermits != nil { requested.append("--permits") }
        if arguments.count == 2 {
            switch arguments[0] {
            case "--fresh-stream-buffer": options.streamBufferStrategy = .freshPerEntry
            case "--serial-metadata": options.metadataPipelineStrategy = .serial
            case "--unknown-media": options.mediaClassificationStrategy = .localUnknownControl
            default: return .failure(.usage)
            }
            requested.append(arguments[0])
        }
        if production, !requested.isEmpty { return .failure(.notAppliedInProduction(requested)) }
        // Serial metadata runs no pipeline and takes no permits.
        let unusedBySerial = requested.filter { $0 == "--width" || $0 == "--permits" }
        if options.metadataPipelineStrategy == .serial, !unusedBySerial.isEmpty {
            return .failure(.notAppliedWithSerialMetadata(unusedBySerial))
        }
        if let pipelineWidth {
            options.metadataPipelineStrategy = .bounded(width: pipelineWidth)
        }
        return .success(options)
    }

    /// The report's settings and attribution entries. A production scan
    /// attaches no attribution, so its blocks are marked unavailable rather
    /// than reported as zero counters.
    static func settingsReport(
        _ options: ProfilerOptions,
        adapter: WindowsScannerAttributionSnapshot,
        store: TreeStoreInsertionAttributionSnapshot
    ) -> [String: Any] {
        var report: [String: Any] = [
            "production": options.production,
            "streamBufferStrategy": options.streamBufferStrategy.rawValue,
            "metadataPipelineStrategy": options.metadataPipelineStrategy.label,
            "mediaClassificationStrategy": options.mediaClassificationStrategy.label,
            "metadataPipelineWidth":
                options.metadataPipelineStrategy.boundedWidth ?? 1,
        ]
        // The adapter's permit pool: `--permits`, else the pipeline width.
        if let width = options.metadataPipelineStrategy.boundedWidth {
            report["metadataPermits"] = options.metadataPermits ?? width
        } else {
            report["metadataPermitsUnavailable"] = "serial metadata has no permit pool"
        }
        if options.production {
            let reason = "production and signature scans attach no attribution"
            report["adapterUnavailable"] = reason
            report["storeInsertionUnavailable"] = reason
        } else {
            report["adapter"] = adapterReport(adapter)
            report["storeInsertion"] = storeReport(store)
        }
        return report
    }

    private static func adapterReport(
        _ value: WindowsScannerAttributionSnapshot
    ) -> [String: Any] {
        [
            "rootCount": value.rootCount,
            "solidStateRootCount": value.solidStateRootCount,
            "unknownMediaRootCount": value.unknownMediaRootCount,
            "directoryCount": value.directoryCount,
            "parsedRecordCount": value.parsedRecordCount,
            "processedEntryCount": value.processedEntryCount,
            "constructedEntryCount": value.constructedEntryCount,
            "metadataOpenSkippedCount": value.metadataOpenSkippedCount,
            "entryMetadataFailureCount": value.entryMetadataFailureCount,
            "metadataPipelineDirectoryCount":
                value.metadataPipelineDirectoryCount,
            "metadataPipelineEntryCount":
                value.metadataPipelineEntryCount,
            "metadataPipelineWorkerCount":
                value.metadataPipelineWorkerCount,
            "metadataPipelineMaximumWidth":
                value.metadataPipelineMaximumWidth,
            "directoryQueryCallCount": value.directoryQueryCallCount,
            "directoryQuerySuccessCount": value.directoryQuerySuccessCount,
            "directoryQueryEndCount": value.directoryQueryEndCount,
            "directoryQueryFailureCount": value.directoryQueryFailureCount,
            "directoryQueryBufferBytes": value.directoryQueryBufferBytes,
            "directoryBufferAllocationCount":
                value.directoryBufferAllocationCount,
            "directoryParsedBytes": value.directoryParsedBytes,
            "maximumDirectoryParsedBytes":
                value.maximumDirectoryParsedBytes,
            "directoryParseFailureCount": value.directoryParseFailureCount,
            "relativeOpenCallCount": value.relativeOpenCallCount,
            "relativeOpenSuccessCount": value.relativeOpenSuccessCount,
            "relativeOpenFailureCount": value.relativeOpenFailureCount,
            "entryRelativeOpenCallCount": value.entryRelativeOpenCallCount,
            "reparseFollowOpenCallCount": value.reparseFollowOpenCallCount,
            "folderReopenCallCount": value.folderReopenCallCount,
            "identityQueryCallCount": value.identityQueryCallCount,
            "identityQuerySuccessCount": value.identityQuerySuccessCount,
            "identityQueryFailureCount": value.identityQueryFailureCount,
            "legacyIdentityQueryCount": value.legacyIdentityQueryCount,
            "folderMeasureQueryCallCount": value.folderMeasureQueryCallCount,
            "folderMeasureQuerySuccessCount": value.folderMeasureQuerySuccessCount,
            "folderMeasureQueryFailureCount": value.folderMeasureQueryFailureCount,
            "standardQueryCallCount": value.standardQueryCallCount,
            "standardQuerySuccessCount": value.standardQuerySuccessCount,
            "standardQueryFailureCount": value.standardQueryFailureCount,
            "statQueryCallCount": value.statQueryCallCount,
            "statQuerySuccessCount": value.statQuerySuccessCount,
            "statQueryFailureCount": value.statQueryFailureCount,
            "byNameQueryCallCount": value.byNameQueryCallCount,
            "byNameQuerySuccessCount": value.byNameQuerySuccessCount,
            "byNameQueryFailureCount": value.byNameQueryFailureCount,
            "byNameFallbackCount": value.byNameFallbackCount,
            "streamQueryCallCount": value.streamQueryCallCount,
            "streamQuerySuccessCount": value.streamQuerySuccessCount,
            "streamQueryEndFallbackCount":
                value.streamQueryEndFallbackCount,
            "streamQueryRetryCount": value.streamQueryRetryCount,
            "streamQueryFailureCount": value.streamQueryFailureCount,
            "streamBufferGrowthCount": value.streamBufferGrowthCount,
            "streamBufferAllocationCount":
                value.streamBufferAllocationCount,
            "streamBufferAllocationBytes":
                value.streamBufferAllocationBytes,
            "streamBufferReuseCount": value.streamBufferReuseCount,
            "streamMaximumBufferBytes": value.streamMaximumBufferBytes,
            "streamParseFailureCount": value.streamParseFailureCount,
            "reparseEntryCount": value.reparseEntryCount,
            "reparseFollowAttemptCount": value.reparseFollowAttemptCount,
            "reparseFollowSuccessCount": value.reparseFollowSuccessCount,
            "reparseFollowFailureCount": value.reparseFollowFailureCount,
            "clockReadCount": value.clockReadCount,
            "directoryQueryNanoseconds": value.directoryQueryNanoseconds,
            "directoryParseNanoseconds": value.directoryParseNanoseconds,
            "relativeOpenNanoseconds": value.relativeOpenNanoseconds,
            "identityQueryNanoseconds": value.identityQueryNanoseconds,
            "folderMeasureQueryNanoseconds": value.folderMeasureQueryNanoseconds,
            "standardQueryNanoseconds": value.standardQueryNanoseconds,
            "statQueryNanoseconds": value.statQueryNanoseconds,
            "byNameQueryNanoseconds": value.byNameQueryNanoseconds,
            "streamQueryNanoseconds": value.streamQueryNanoseconds,
            "streamParseNanoseconds": value.streamParseNanoseconds,
            "reparseWorkNanoseconds": value.reparseWorkNanoseconds,
            "entryConstructionNanoseconds":
                value.entryConstructionNanoseconds,
            "handleCloseCount": value.handleCloseCount,
            "handleCloseNanoseconds": value.handleCloseNanoseconds,
            "folderReopenNanoseconds": value.folderReopenNanoseconds,
            "folderHandleCloseCount": value.folderHandleCloseCount,
            "folderHandleCloseNanoseconds": value.folderHandleCloseNanoseconds,
        ]
    }

    private static func storeReport(
        _ value: TreeStoreInsertionAttributionSnapshot
    ) -> [String: Any] {
        [
            "insertedNodeCount": value.insertedNodeCount,
            "clockReadCount": value.clockReadCount,
            "reusedNameCount": value.reusedNameCount,
            "newNameCount": value.newNameCount,
            "validationAndPreparationNanoseconds":
                value.validationAndPreparationNanoseconds,
            "nameInterningNanoseconds": value.nameInterningNanoseconds,
            "nodeAndInspectionAppendNanoseconds":
                value.nodeAndInspectionAppendNanoseconds,
            "storageOwnershipNanoseconds":
                value.storageOwnershipNanoseconds,
            "aggregateAndReasonPropagationNanoseconds":
                value.aggregateAndReasonPropagationNanoseconds,
            "revisionNanoseconds": value.revisionNanoseconds,
            "lifecycleNanoseconds": value.lifecycleNanoseconds,
        ]
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds)
        let whole = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !whole.overflow else { return UInt64.max }
        let fractional = UInt64(max(0, components.attoseconds)) / 1_000_000_000
        let total = whole.partialValue.addingReportingOverflow(fractional)
        return total.overflow ? UInt64.max : total.partialValue
    }

    private static func emit(_ value: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                withJSONObject: value,
                options: [.sortedKeys]
              ),
              let text = String(data: data, encoding: .utf8)
        else {
            print("{\"schemaVersion\":1,\"status\":\"serializationFailed\"}")
            return
        }
        print(text)
    }
}

struct ProfilerOptions {
    var path: String
    var production: Bool
    var signaturePath: String?
    var directoryConcurrency: Int?
    var metadataPermits: Int?
    var watchSeconds: Int?
    var streamBufferStrategy: WindowsStreamBufferStrategy
    var metadataPipelineStrategy: WindowsMetadataPipelineStrategy
    var mediaClassificationStrategy: WindowsMediaClassificationStrategy
}

enum ProfilerArgumentError: Error, Equatable, CustomStringConvertible {
    case usage
    /// Controls the product adapter does not apply, as given.
    case notAppliedInProduction([String])
    /// Pipeline controls `--serial-metadata` does not apply, as given.
    case notAppliedWithSerialMetadata([String])

    var description: String {
        switch self {
        case .usage:
            DiskitWindowsProfiler.usage
        case let .notAppliedInProduction(controls):
            "diskit-windows-profile: \(controls.joined(separator: ", ")) not applied: " +
                "--production and --signature scan through the product adapter, " +
                "whose settings are fixed; remove \(controls.count == 1 ? "it" : "them") " +
                "or drop --production and --signature"
        case let .notAppliedWithSerialMetadata(controls):
            "diskit-windows-profile: \(controls.joined(separator: ", ")) not applied: " +
                "--serial-metadata runs no metadata pipeline and takes no permits; " +
                "remove \(controls.count == 1 ? "it" : "them") or drop --serial-metadata"
        }
    }
}
