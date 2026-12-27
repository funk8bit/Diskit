import Darwin
import DiskitMacAdapter
import DiskitScanner
import Foundation

/// `diskit-mac-profile [--change-notices] [--watch-seconds N] [--dump FILE]
/// [--concurrency 1...8] PATH`: scans PATH with the product adapter,
/// at most `--concurrency` folders at once (the media default without it),
/// sending change notices with the app's progress policy only with
/// `--change-notices` (first, when given), and, with
/// `--watch-seconds`, presents the finished result and keeps the product's own
/// FSEvents watch and size-relevant rule running for N seconds. It reads only;
/// it reports the scan (with the process CPU, the scanner's stage timings, the
/// adapter's attribution and the package classification totals, whose recorders
/// add clock reads), the rule's work, the process CPU and resident memory over
/// the window, and the stale cause if one arrived. `--dump FILE` writes every
/// node of the finished result to FILE, one line per node sorted by path, so
/// two builds' results can be compared. `--self-check` alone runs its runnable
/// check instead, since it has no test target.
@main
struct DiskitMacProfiler {
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--self-check"] { exit(selfCheck() ? 0 : 1) }
        let changeNotices = arguments.first == "--change-notices"
        if changeNotices { arguments.removeFirst() }
        var watchSeconds: Int?
        var dumpPath: String?
        var concurrency: Int?
        while arguments.count >= 3 {
            if arguments[0] == "--watch-seconds", watchSeconds == nil, let value = Int(arguments[1]) {
                watchSeconds = value
            } else if arguments[0] == "--dump", dumpPath == nil {
                dumpPath = arguments[1]
            } else if arguments[0] == "--concurrency", concurrency == nil,
                      let value = Int(arguments[1]), (1...8).contains(value) {
                concurrency = value
            } else {
                break
            }
            arguments.removeFirst(2)
        }
        guard arguments.count == 1, !arguments[0].hasPrefix("--") else {
            print("Usage: diskit-mac-profile [--change-notices] [--watch-seconds N] [--dump FILE] [--concurrency 1...8] PATH | --self-check")
            return
        }
        let path = arguments[0]
        let attribution = MacScannerAttribution()
        let packageMeasurements = PackageClassificationMeasurementRecorder()
        let service = ScanService()
        let cpuBefore = cpuTimes()
        let started = DispatchTime.now().uptimeNanoseconds
        let handle: ScanHandle
        do {
            handle = try await service.startScan(ScanRequest(
                root: MacMetadataAdapter(
                    packageClassificationMeasurements: packageMeasurements,
                    scannerAttribution: attribution
                ).scanRootToken(atPath: path),
                progress: changeNotices ? ProgressPolicy() : ProgressPolicy(emitsChangeNotices: false),
                maximumConcurrentDirectories: concurrency
            ))
        } catch {
            emit(["schemaVersion": 1, "path": path, "status": "startFailed", "error": String(describing: error)])
            return
        }
        var status = "streamEnded"
        var stages: ScanStageTimings?
        for await event in handle.events {
            switch event {
            case let .finished(value): status = "finished"; stages = value.stageTimings
            case let .cancelled(value): status = "cancelled"; stages = value.stageTimings
            case let .failed(value): status = "failed"; stages = value.stageTimings
            case .started, .changed, .snapshotInvalidated: continue
            }
            break
        }
        let summary = try? await service.summary(handle.id)
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        let cpuAfter = cpuTimes()
        let package = packageMeasurements.snapshot()
        var report: [String: Any] = [
            "schemaVersion": 1,
            "path": path,
            "status": status,
            "requestedDirectoryConcurrency": concurrency ?? 0,
            "changeNotices": changeNotices,
            "elapsedNanoseconds": elapsed,
            "nodeCount": summary?.nodeCount ?? 0,
            "allocatedBytes": summary?.root.aggregateBytes ?? 0,
            "cpuUserNanoseconds": cpuAfter.user &- cpuBefore.user,
            "cpuSystemNanoseconds": cpuAfter.system &- cpuBefore.system,
            "adapter": adapterReport(attribution.snapshot()),
            "packageClassification": [
                "callCount": package.callCount,
                "positiveCount": package.positiveCount,
                "fallbackCount": package.fallbackCount,
                "summedNanoseconds": nanoseconds(package.summedDuration),
            ],
        ]
        if let stages {
            report["scannerStages"] = [
                "directoryEnumerationNanoseconds": nanoseconds(stages.directoryEnumeration),
                "adapterMetadataNanoseconds": nanoseconds(stages.adapterMetadata),
                "storeInsertionNanoseconds": nanoseconds(stages.storeInsertion),
                "eventDeliveryNanoseconds": nanoseconds(stages.eventDelivery),
                "terminalReconciliationNanoseconds": nanoseconds(stages.terminalReconciliation),
                "enumeratedDirectories": stages.enumeratedDirectories,
                "insertedNodes": stages.insertedNodes,
                "progressNoteCount": stages.replayAttribution.progressNoteCount,
                "progressEmissionCount": stages.replayAttribution.progressEmissionCount,
                "storeCallCount": stages.replayAttribution.storeCallCount,
            ]
        }
        if let dumpPath, status == "finished", let summary {
            report["dump"] = await ScanResultDump.write(service: service, scan: handle.id, root: summary.root, to: dumpPath)
        }
        if let watchSeconds, status == "finished" {
            report["watch"] = await watch(service: service, handle: handle, seconds: watchSeconds)
        }
        emit(report)
    }

    private static func adapterReport(_ value: MacScannerAttributionSnapshot) -> [String: Any] {
        [
            "directoryCount": value.directoryCount,
            "bulkAttemptCount": value.bulkAttemptCount,
            "bulkCompletedCount": value.bulkCompletedCount,
            "bulkFallbackDirectoryCount": value.bulkFallbackDirectoryCount,
            "bulkBufferAllocationCount": value.bulkBufferAllocationCount,
            "bulkBufferCheckoutCount": value.bulkBufferCheckoutCount,
            "peakSimultaneousBulkBufferCheckouts": value.peakSimultaneousBulkBufferCheckouts,
            "bulkBufferAllocationBytes": value.bulkBufferAllocationBytes,
            "bulkCallCount": value.bulkCallCount,
            "bulkRecordCount": value.bulkRecordCount,
            "bulkRecordBytes": value.bulkRecordBytes,
            "inspectionCount": value.inspectionCount,
            "fallbackInspectionCount": value.fallbackInspectionCount,
            "rawNameCopyAllocationCount": value.rawNameCopyAllocationCount,
            "rawNameCopyBytes": value.rawNameCopyBytes,
            "clockReadCount": value.clockReadCount,
            "directoryReopenAndValidationNanoseconds": value.directoryReopenAndValidationNanoseconds,
            "bulkSyscallNanoseconds": value.bulkSyscallNanoseconds,
            "bulkDecodeNanoseconds": value.bulkDecodeNanoseconds,
            "inspectionNanoseconds": value.inspectionNanoseconds,
            "fallbackInspectionNanoseconds": value.fallbackInspectionNanoseconds,
        ]
    }

    private static func cpuTimes() -> (user: UInt64, system: UInt64) {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return (0, 0) }
        func nanoseconds(_ value: timeval) -> UInt64 {
            UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_usec) * 1_000
        }
        return (nanoseconds(usage.ru_utime), nanoseconds(usage.ru_stime))
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0 else { return 0 }
        let whole = UInt64(components.seconds).multipliedReportingOverflow(by: 1_000_000_000)
        guard !whole.overflow else { return UInt64.max }
        let total = whole.partialValue.addingReportingOverflow(UInt64(max(0, components.attoseconds)) / 1_000_000_000)
        return total.overflow ? UInt64.max : total.partialValue
    }

    private static func watch(service: ScanService, handle: ScanHandle, seconds: Int) async -> [String: Any] {
        let before = sample()
        await service.snapshotDidBecomeVisible(handle.id)
        let started = DispatchTime.now().uptimeNanoseconds
        let stale = await withTaskGroup(of: (UInt64, String)?.self) { group in
            group.addTask {
                for await event in handle.events {
                    if case let .snapshotInvalidated(value) = event {
                        return (DispatchTime.now().uptimeNanoseconds - started, String(describing: value.cause))
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        let after = sample()
        let statistics = await service.snapshotChangeStatistics(handle.id) ?? SnapshotChangeStatistics()
        let minutes = Double(elapsed) / 60e9
        var report: [String: Any] = [
            "requestedSeconds": seconds,
            "watchedNanoseconds": elapsed,
            "batches": statistics.batches,
            "notices": statistics.notices,
            "noticesPerMinute": minutes > 0 ? Double(statistics.notices) / minutes : 0,
            "trackedPaths": statistics.trackedPaths,
            "judgingNanoseconds": statistics.judgingNanoseconds,
            "processCPUNanoseconds": after.cpu - before.cpu,
            "processCPUMillisecondsPerMinute": minutes > 0 ? Double(after.cpu - before.cpu) / 1e6 / minutes : 0,
            "stale": stale == nil ? "no" : "yes",
        ]
        let resident = residentEntry(before: before.residentBytes, after: after.residentBytes)
        report[resident.key] = resident.value
        if let stale {
            report["staleAfterNanoseconds"] = stale.0
            report["staleCause"] = stale.1
        }
        return report
    }

    /// Resident memory at one sample, or why its `task_info` query failed.
    typealias Resident = Result<UInt64, SampleError>

    struct SampleError: Error, CustomStringConvertible {
        var description: String
    }

    /// `bytes` when `task_info` returned `result` as success; a failed query is
    /// an error, never 0 bytes.
    static func resident(taskInfo result: kern_return_t, bytes: UInt64) -> Resident {
        result == KERN_SUCCESS
            ? .success(bytes) : .failure(SampleError(description: "task_info(MACH_TASK_BASIC_INFO) failed: \(result)"))
    }

    /// The watch report's resident entry: the change between two sampled
    /// values; otherwise unavailable, naming each side whose query failed.
    static func residentEntry(before: Resident, after: Resident) -> (key: String, value: Any) {
        switch (before, after) {
        case let (.success(old), .success(new)): ("residentBytesDelta", Int64(new) - Int64(old))
        case let (.failure(error), .success): ("residentBytesDeltaUnavailable", "before: \(error)")
        case let (.success, .failure(error)): ("residentBytesDeltaUnavailable", "after: \(error)")
        case let (.failure(first), .failure(second)):
            ("residentBytesDeltaUnavailable", "before: \(first); after: \(second)")
        }
    }

    /// `--self-check`: failed samples are planted as failed `task_info` results.
    private static func selfCheck() -> Bool {
        let valid = resident(taskInfo: KERN_SUCCESS, bytes: 64 << 20)
        let failed = resident(taskInfo: KERN_INVALID_ARGUMENT, bytes: 0)
        let why = "task_info(MACH_TASK_BASIC_INFO) failed: \(KERN_INVALID_ARGUMENT)"
        let unavailable = "residentBytesDeltaUnavailable"
        var passed = true
        for (name, before, after, key, value) in [
            ("two valid samples give their difference",
             resident(taskInfo: KERN_SUCCESS, bytes: 16 << 20), valid, "residentBytesDelta", "\(48 << 20)"),
            ("a failed sample before leaves the delta unavailable, naming the side",
             failed, valid, unavailable, "before: \(why)"),
            ("a failed sample after leaves the delta unavailable, naming the side",
             valid, failed, unavailable, "after: \(why)"),
            ("failed samples on both sides leave the delta unavailable, naming both",
             failed, failed, unavailable, "before: \(why); after: \(why)"),
        ] {
            let entry = residentEntry(before: before, after: after)
            let ok = entry.key == key && "\(entry.value)" == value
            print(ok ? "ok: \(name)" : "FAILED: \(name): \(entry.key) = \(entry.value), expected \(key) = \(value)")
            passed = passed && ok
        }
        let escaped = ScanResultDump.escaped("a\tb\nc\rd\\e/f")
        let escapedOK = escaped == "a\\tb\\nc\\rd\\\\e/f"
        print(escapedOK ? "ok: dump names escape their separators" : "FAILED: dump names escape their separators: \(escaped)")
        passed = passed && escapedOK
        print(passed ? "self-check passed" : "self-check failed")
        return passed
    }

    private static func sample() -> (cpu: UInt64, residentBytes: Resident) {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func nanoseconds(_ value: timeval) -> UInt64 {
            UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_usec) * 1_000
        }
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return (nanoseconds(usage.ru_utime) + nanoseconds(usage.ru_stime),
                resident(taskInfo: result, bytes: UInt64(info.resident_size)))
    }

    private static func emit(_ value: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            print("{\"schemaVersion\":1,\"status\":\"serializationFailed\"}")
            return
        }
        print(text)
    }
}
