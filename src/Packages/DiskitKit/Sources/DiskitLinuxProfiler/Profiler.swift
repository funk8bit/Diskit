import DiskitLinuxAdapter
import DiskitScanner
import Foundation
import Glibc

@main
struct DiskitLinuxProfiler {
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--self-check"] { exit(ProfilerWatch.selfCheck() ? 0 : 1) }
        // `--change-notices`, first when given, sends change notices with the
        // app's progress policy, as `diskit-mac-profile --change-notices` does.
        let changeNotices = arguments.first == "--change-notices"
        if changeNotices { arguments.removeFirst() }
        // `--watch-seconds N` keeps the product watch running after
        // a finished scan; see `ProfilerWatch`.
        var watchSeconds: Int?
        if arguments.count >= 2, arguments[0] == "--watch-seconds" {
            watchSeconds = Int(arguments[1])
            if watchSeconds == nil { arguments = [] } else { arguments.removeFirst(2) }
        }
        // `--dump FILE` writes every node of the finished result, as
        // `diskit-mac-profile --dump` does, so two builds' results compare.
        var dumpPath: String?
        if arguments.count >= 3, arguments[0] == "--dump" {
            dumpPath = arguments[1]
            arguments.removeFirst(2)
        }
        guard let parsed = parse(arguments) else {
            print(
                "Usage: diskit-linux-profile [--change-notices] "
                    + "[--watch-seconds N] [--dump FILE] "
                    + "[--concurrency 1|2|4|8 | --unknown-media] PATH | --self-check"
            )
            return
        }

        let attribution = LinuxScannerAttribution()
        let storeAttribution = TreeStoreInsertionAttribution()
        let service = ScanService()
        let usageBefore = resourceUsage()
        let handle: ScanHandle
        do {
            handle = try await service.startScan(
                ScanRequest(
                    root: LinuxMetadataAdapter(
                        scannerAttribution: attribution,
                        mediaClassificationStrategy: parsed.mediaStrategy
                    ).scanRootToken(atPath: parsed.path),
                    progress: changeNotices
                        ? ProgressPolicy()
                        : ProgressPolicy(emitsChangeNotices: false),
                    maximumConcurrentDirectories: parsed.concurrency
                ),
                treeStoreInsertionAttribution: storeAttribution
            )
        } catch {
            emit([
                "schemaVersion": 1,
                "path": parsed.path,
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
        let usageAfter = resourceUsage()
        var report: [String: Any] = [
            "schemaVersion": 1,
            "path": parsed.path,
            "status": status,
            "requestedDirectoryConcurrency": parsed.concurrency ?? 0,
            "mediaClassificationStrategy": parsed.mediaStrategy.label,
            "changeNotices": changeNotices,
            "elapsedNanoseconds": nanoseconds(elapsed),
            "nodeCount": summary?.nodeCount ?? Int(progress?.discoveredNodes ?? 0),
            "allocatedBytes":
                summary?.root.aggregateBytes ?? progress?.knownBytes ?? 0,
            "issueCount": progress?.issueCount ?? 0,
            "cpuUserNanoseconds": usageAfter.user &- usageBefore.user,
            "cpuSystemNanoseconds": usageAfter.system &- usageBefore.system,
            "peakRSSKiB": usageAfter.peakRSSKiB,
            "adapter": adapterReport(attribution.snapshot()),
            "storeInsertion": storeReport(storeAttribution.snapshot()),
        ]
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
                "progressNoteCount":
                    stages.replayAttribution.progressNoteCount,
                "progressEmissionCount":
                    stages.replayAttribution.progressEmissionCount,
                "storeCallCount": stages.replayAttribution.storeCallCount,
            ]
        }
        if let dumpPath, status == "finished", let summary {
            report["dump"] = await ScanResultDump.write(
                service: service,
                scan: handle.id,
                root: summary.root,
                to: dumpPath
            )
        }
        if let watchSeconds, status == "finished" {
            report["watch"] = await ProfilerWatch.run(
                service: service,
                handle: handle,
                seconds: watchSeconds
            )
        }
        emit(report)
    }

    private static func parse(
        _ arguments: [String]
    ) -> (
        path: String,
        concurrency: Int?,
        mediaStrategy: LinuxMediaClassificationStrategy
    )? {
        if arguments.count == 1 {
            return (arguments[0], nil, .automatic)
        }
        if arguments.count == 3, arguments[0] == "--concurrency",
           let value = Int(arguments[1]), [1, 2, 4, 8].contains(value) {
            return (arguments[2], value, .automatic)
        }
        if arguments.count == 2, arguments[0] == "--unknown-media" {
            return (arguments[1], nil, .localUnknownControl)
        }
        return nil
    }

    private static func adapterReport(
        _ value: LinuxScannerAttributionSnapshot
    ) -> [String: Any] {
        [
            "rootCount": value.rootCount,
            "directoryCount": value.directoryCount,
            "processedEntryCount": value.processedEntryCount,
            "constructedEntryCount": value.constructedEntryCount,
            "failedEntryCount": value.failedEntryCount,
            "followedLinkAttemptCount": value.followedLinkAttemptCount,
            "followedLinkSuccessCount": value.followedLinkSuccessCount,
            "watchInstallCount": value.watchInstallCount,
            "localSolidStateRootCount": value.localSolidStateRootCount,
            "localUnknownRootCount": value.localUnknownRootCount,
            "nonLocalRootCount": value.nonLocalRootCount,
            "readdirCallCount": value.readdirCallCount,
            "readdirRecordCount": value.readdirRecordCount,
            "rawNameByteCount": value.rawNameByteCount,
            "initialMetadataCallCount": value.initialMetadataCallCount,
            "initialMetadataSuccessCount": value.initialMetadataSuccessCount,
            "initialMetadataFailureCount": value.initialMetadataFailureCount,
            "finalMetadataCallCount": value.finalMetadataCallCount,
            "finalMetadataSuccessCount": value.finalMetadataSuccessCount,
            "finalMetadataFailureCount": value.finalMetadataFailureCount,
            "statxSuccessCount": value.statxSuccessCount,
            "fallbackMetadataSuccessCount": value.fallbackMetadataSuccessCount,
            "childDirectoryOpenAttemptCount":
                value.childDirectoryOpenAttemptCount,
            "childDirectoryOpenSuccessCount":
                value.childDirectoryOpenSuccessCount,
            "childDirectoryOpenFailureCount":
                value.childDirectoryOpenFailureCount,
            "clockReadCount": value.clockReadCount,
            "directoryReopenAndValidationNanoseconds":
                value.directoryReopenAndValidationNanoseconds,
            "readableDirectoryOpenNanoseconds":
                value.readableDirectoryOpenNanoseconds,
            "readdirNanoseconds": value.readdirNanoseconds,
            "rawNameCopyNanoseconds": value.rawNameCopyNanoseconds,
            "initialMetadataNanoseconds": value.initialMetadataNanoseconds,
            "childDirectoryOpenNanoseconds":
                value.childDirectoryOpenNanoseconds,
            "finalMetadataNanoseconds": value.finalMetadataNanoseconds,
            "followedLinkNanoseconds": value.followedLinkNanoseconds,
            "watchInstallNanoseconds": value.watchInstallNanoseconds,
            "entryConstructionNanoseconds":
                value.entryConstructionNanoseconds,
        ]
    }

    private static func storeReport(
        _ value: TreeStoreInsertionAttributionSnapshot
    ) -> [String: Any] {
        [
            "insertedNodeCount": value.insertedNodeCount,
            "clockReadCount": value.clockReadCount,
            "validationAndPreparationNanoseconds":
                value.validationAndPreparationNanoseconds,
            "nameInterningNanoseconds": value.nameInterningNanoseconds,
            "nodeAndInspectionAppendNanoseconds":
                value.nodeAndInspectionAppendNanoseconds,
            "storageOwnershipNanoseconds":
                value.storageOwnershipNanoseconds,
            "aggregateAndReasonPropagationNanoseconds":
                value.aggregateAndReasonPropagationNanoseconds,
        ]
    }

    private struct Usage {
        let user: UInt64
        let system: UInt64
        let peakRSSKiB: UInt64
    }

    private static func resourceUsage() -> Usage {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF.rawValue, &usage) == 0 else {
            return Usage(user: 0, system: 0, peakRSSKiB: 0)
        }
        return Usage(
            user: timevalNanoseconds(usage.ru_utime),
            system: timevalNanoseconds(usage.ru_stime),
            peakRSSKiB: UInt64(max(0, usage.ru_maxrss))
        )
    }

    private static func timevalNanoseconds(_ value: timeval) -> UInt64 {
        let seconds = UInt64(max(0, value.tv_sec))
        let microseconds = UInt64(max(0, value.tv_usec))
        return seconds &* 1_000_000_000 &+ microseconds &* 1_000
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
