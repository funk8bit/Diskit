import DiskitScanner
import Foundation
import Glibc

/// `--watch-seconds N`: after a finished scan, presents the result
/// and keeps the product's own watch and size-relevant rule running for N
/// seconds. It reads only; it reports the rule's work, the process CPU and
/// resident memory over the window, and the stale cause if one arrived.
/// `--self-check` alone runs its runnable check instead, since the profiler has
/// no test target.
enum ProfilerWatch {
    static func run(service: ScanService, handle: ScanHandle, seconds: Int) async -> [String: Any] {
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
            "stale": stale == nil ? "no" : "yes",
        ]
        let cpu = deltaEntry("processCPUNanoseconds", before: before.cpu, after: after.cpu)
        report[cpu.key] = cpu.value
        if let nanoseconds = cpu.value as? Int64 {
            report["processCPUMillisecondsPerMinute"] = minutes > 0 ? Double(nanoseconds) / 1e6 / minutes : 0
        }
        let resident = deltaEntry("residentBytesDelta", before: before.residentBytes, after: after.residentBytes)
        report[resident.key] = resident.value
        if let stale {
            report["staleAfterNanoseconds"] = stale.0
            report["staleCause"] = stale.1
        }
        return report
    }

    /// One sampled value, or why its native query failed.
    typealias Sampled = Result<UInt64, SampleError>

    struct SampleError: Error, CustomStringConvertible {
        var description: String
    }

    /// Process CPU time when `getrusage` returned `result` as success; a failed
    /// call is an error, never the zeroed structure's 0 ns.
    static func cpu(getrusage result: Int32, errno code: Int32, usage: rusage) -> Sampled {
        guard result == 0 else {
            return .failure(SampleError(description: "getrusage(RUSAGE_SELF) failed: errno \(code)"))
        }
        func nanoseconds(_ value: timeval) -> UInt64 {
            UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_usec) * 1_000
        }
        return .success(nanoseconds(usage.ru_utime) + nanoseconds(usage.ru_stime))
    }

    /// Resident bytes from the text of `/proc/self/statm` (`size resident ...`,
    /// in pages) and the page size. An unreadable or unparsable file or a
    /// failed page-size query is an error, never 0 bytes.
    static func resident(statm: Result<String, any Error>, pageSize: Int) -> Sampled {
        let text: String
        switch statm {
        case let .success(value): text = value
        case let .failure(error):
            return .failure(SampleError(description: "cannot read /proc/self/statm: \(error)"))
        }
        let fields = text.split(separator: " ")
        guard fields.count > 1, let pages = Int64(fields[1]), pages >= 0 else {
            return .failure(SampleError(description: "cannot parse /proc/self/statm: \(text.debugDescription)"))
        }
        guard pageSize > 0 else {
            return .failure(SampleError(description: "sysconf(_SC_PAGESIZE) failed: \(pageSize)"))
        }
        let bytes = pages.multipliedReportingOverflow(by: Int64(pageSize))
        guard !bytes.overflow else {
            return .failure(SampleError(description: "resident size overflows: \(pages) pages of \(pageSize) bytes"))
        }
        return .success(UInt64(bytes.partialValue))
    }

    /// A watch report entry for the change in a sampled value: `key` and the
    /// difference from two valid samples; otherwise `key` + "Unavailable",
    /// naming each side whose query failed.
    static func deltaEntry(_ key: String, before: Sampled, after: Sampled) -> (key: String, value: Any) {
        switch (before, after) {
        case let (.success(old), .success(new)): (key, Int64(new) - Int64(old))
        case let (.failure(error), .success): (key + "Unavailable", "before: \(error)")
        case let (.success, .failure(error)): (key + "Unavailable", "after: \(error)")
        case let (.failure(first), .failure(second)): (key + "Unavailable", "before: \(first); after: \(second)")
        }
    }

    /// `--self-check`: failed samples are planted as the native results the
    /// sample passes on: unreadable or unparsable `statm` text, a failed
    /// page-size query and a failed `getrusage`.
    static func selfCheck() -> Bool {
        let valid = resident(statm: .success("300 16384 200 1 0 90 0\n"), pageSize: 4096)
        let unreadable = resident(statm: .failure(SampleError(description: "planted")), pageSize: 4096)
        let unparsable = resident(statm: .success("garbage\n"), pageSize: 4096)
        let unread = "cannot read /proc/self/statm: planted"
        let unparsed = "cannot parse /proc/self/statm: \"garbage\\n\""
        let usage = cpu(getrusage: 0, errno: 0, usage: rusage())
        let cases: [(String, String, Sampled, Sampled, String, String)] = [
            ("two valid samples give their difference", "residentBytesDelta",
             resident(statm: .success("300 4096 200 1 0 90 0\n"), pageSize: 4096), valid,
             "residentBytesDelta", "\(48 << 20)"),
            ("an unreadable statm before leaves the delta unavailable, naming the side", "residentBytesDelta",
             unreadable, valid, "residentBytesDeltaUnavailable", "before: \(unread)"),
            ("an unparsable statm after leaves the delta unavailable, naming the side", "residentBytesDelta",
             valid, unparsable, "residentBytesDeltaUnavailable", "after: \(unparsed)"),
            ("failed samples on both sides leave the delta unavailable, naming both", "residentBytesDelta",
             unreadable, unparsable, "residentBytesDeltaUnavailable", "before: \(unread); after: \(unparsed)"),
            ("a failed page-size query leaves the delta unavailable", "residentBytesDelta",
             valid, resident(statm: .success("300 16384 200 1 0 90 0\n"), pageSize: -1),
             "residentBytesDeltaUnavailable", "after: sysconf(_SC_PAGESIZE) failed: -1"),
            ("a failed getrusage leaves the CPU time unavailable, naming the side", "processCPUNanoseconds",
             cpu(getrusage: -1, errno: EINVAL, usage: rusage()), usage,
             "processCPUNanosecondsUnavailable", "before: getrusage(RUSAGE_SELF) failed: errno \(EINVAL)"),
        ]
        var passed = true
        for (name, entryKey, before, after, key, value) in cases {
            let entry = deltaEntry(entryKey, before: before, after: after)
            let ok = entry.key == key && "\(entry.value)" == value
            print(ok ? "ok: \(name)" : "FAILED: \(name): \(entry.key) = \(entry.value), expected \(key) = \(value)")
            passed = passed && ok
        }
        print(passed ? "self-check passed" : "self-check failed")
        return passed
    }

    private static func sample() -> (cpu: Sampled, residentBytes: Sampled) {
        var usage = rusage()
        let result = getrusage(RUSAGE_SELF.rawValue, &usage)
        let code = errno
        return (cpu(getrusage: result, errno: code, usage: usage),
                resident(statm: Result { try String(contentsOfFile: "/proc/self/statm", encoding: .utf8) },
                         pageSize: sysconf(Int32(_SC_PAGESIZE))))
    }
}
