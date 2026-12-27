import DiskitScanner
import Foundation
import WinSDK

/// `--watch-seconds N`: after a finished scan, presents the result
/// and keeps the product's own watch and size-relevant rule running for N
/// seconds. It reads only; it reports the rule's work, the process CPU and
/// private memory over the window, and the stale cause if one arrived.
/// A figure whose native query failed on either side is reported as
/// unavailable with the cause, never as zero.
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
        let memory = deltaEntry("privateBytesDelta", before: before.privateBytes, after: after.privateBytes)
        report[memory.key] = memory.value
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

    /// Process CPU time when `GetProcessTimes` succeeded; a failed call is an
    /// error with its Windows error, never the zeroed times' 0 ns.
    static func cpu(getProcessTimes succeeded: Bool, lastError: DWORD, kernel: FILETIME, user: FILETIME) -> Sampled {
        guard succeeded else {
            return .failure(SampleError(description: "GetProcessTimes failed: Windows error \(lastError)"))
        }
        func nanoseconds(_ time: FILETIME) -> UInt64? {
            let value = (UInt64(time.dwHighDateTime) << 32 | UInt64(time.dwLowDateTime))
                .multipliedReportingOverflow(by: 100)
            return value.overflow ? nil : value.partialValue
        }
        let overflow = SampleError(description: "GetProcessTimes CPU time overflows UInt64 nanoseconds")
        guard let kernel = nanoseconds(kernel), let user = nanoseconds(user) else { return .failure(overflow) }
        let total = kernel.addingReportingOverflow(user)
        return total.overflow ? .failure(overflow) : .success(total.partialValue)
    }

    /// Private bytes when `K32GetProcessMemoryInfo` succeeded; a failed call is
    /// an error with its Windows error, never the zeroed counters' 0 bytes.
    static func privateBytes(memoryInfo succeeded: Bool, lastError: DWORD, counters: PROCESS_MEMORY_COUNTERS) -> Sampled {
        succeeded
            ? .success(UInt64(counters.PagefileUsage))
            : .failure(SampleError(description: "K32GetProcessMemoryInfo failed: Windows error \(lastError)"))
    }

    /// A watch report entry for the change in a sampled value: `key` and the
    /// difference of two valid samples; otherwise `key` + "Unavailable",
    /// naming each side whose query failed. No case can trap.
    static func deltaEntry(_ key: String, before: Sampled, after: Sampled) -> (key: String, value: Any) {
        switch (before, after) {
        case let (.success(old), .success(new)):
            // Both in 0...Int64.max, so the difference cannot overflow.
            guard let old = Int64(exactly: old), let new = Int64(exactly: new) else {
                return (key + "Unavailable", "sample exceeds Int64: before \(old), after \(new)")
            }
            return (key, new - old)
        case let (.failure(error), .success): return (key + "Unavailable", "before: \(error)")
        case let (.success, .failure(error)): return (key + "Unavailable", "after: \(error)")
        case let (.failure(first), .failure(second)):
            return (key + "Unavailable", "before: \(first); after: \(second)")
        }
    }

    private static func sample() -> (cpu: Sampled, privateBytes: Sampled) {
        var creation = FILETIME(), exit = FILETIME(), kernel = FILETIME(), user = FILETIME()
        let timesSucceeded = GetProcessTimes(GetCurrentProcess(), &creation, &exit, &kernel, &user)
        let timesError = GetLastError()
        var counters = PROCESS_MEMORY_COUNTERS()
        counters.cb = DWORD(MemoryLayout<PROCESS_MEMORY_COUNTERS>.size)
        let memorySucceeded = K32GetProcessMemoryInfo(GetCurrentProcess(), &counters, counters.cb)
        let memoryError = GetLastError()
        return (cpu(getProcessTimes: timesSucceeded, lastError: timesError, kernel: kernel, user: user),
                privateBytes(memoryInfo: memorySucceeded, lastError: memoryError, counters: counters))
    }
}
