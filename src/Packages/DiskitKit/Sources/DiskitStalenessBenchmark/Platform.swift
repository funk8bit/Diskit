import DiskitScanner
import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// One metric of a sample: its value, or why its native query failed.
typealias Metric<Value> = Result<Value, BenchmarkError>

extension Result where Failure == BenchmarkError {
    /// `difference(self, after)` when both were sampled; otherwise unavailable,
    /// naming each side whose query failed.
    func change<Output>(to after: Self, _ difference: (Success, Success) -> Output) -> Metric<Output> {
        switch (self, after) {
        case let (.success(old), .success(new)): .success(difference(old, new))
        case let (.failure(error), .success): .failure(BenchmarkError("before: \(error)"))
        case let (.success, .failure(error)): .failure(BenchmarkError("after: \(error)"))
        case let (.failure(first), .failure(second)): .failure(BenchmarkError("before: \(first); after: \(second)"))
        }
    }
}

/// User plus kernel CPU, as a reading or as the use between two readings.
/// `cycles` is the same in raw processor cycles, read where the clock behind
/// `seconds` is too coarse for short windows (Windows).
struct CPUTime {
    var seconds: Double
    var cycles: UInt64?

    static func + (left: CPUTime, right: CPUTime) -> CPUTime {
        CPUTime(seconds: left.seconds + right.seconds,
                cycles: left.cycles.flatMap { cycles in right.cycles.map { cycles + $0 } })
    }

    static func - (left: CPUTime, right: CPUTime) -> CPUTime {
        CPUTime(seconds: left.seconds - right.seconds,
                cycles: left.cycles.flatMap { cycles in right.cycles.map { cycles - $0 } })
    }
}

/// Process-wide CPU and memory, sampled around measured work.
struct ProcessSample {
    let cpu: Metric<CPUTime>
    let residentBytes: Metric<UInt64>
    let peakResidentBytes: Metric<UInt64>
    let privateBytes: Metric<UInt64>
}

enum Platform {
    /// `GetProcessTimes` advances with the clock interrupt. A summed CPU time
    /// under this floor is reported as raw cycles where they were read.
    /// simplified: assumes the default 15.625 ms interrupt and takes 20 of
    /// them (5% steps) as enough; `GetSystemTimeAdjustment` gives the real one.
    static let coarseCPUFloorSeconds = 20 * 0.015625

    /// A `FILETIME` duration in seconds, from its two halves: 100 ns units.
    static func seconds(fileTimeHigh high: UInt32, low: UInt32) -> Double {
        Double(UInt64(high) << 32 | UInt64(low)) / 1e7
    }

    /// A `kB` field of `/proc/self/status` text, such as `VmRSS:`, in bytes.
    static func statusBytes(_ name: String, in status: String) -> Metric<UInt64> {
        for line in status.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if fields.count >= 2, fields[0] == name, let kilobytes = UInt64(fields[1]) {
                return .success(kilobytes * 1_024)
            }
        }
        return .failure(BenchmarkError("/proc/self/status has no \(name) value"))
    }

    #if os(Windows)
    static func cpu() -> Metric<CPUTime> {
        var creation = FILETIME(), exit = FILETIME(), kernel = FILETIME(), user = FILETIME()
        guard GetProcessTimes(GetCurrentProcess(), &creation, &exit, &kernel, &user) else {
            return .failure(BenchmarkError("GetProcessTimes failed: \(GetLastError())"))
        }
        var cycles: ULONG64 = 0
        guard QueryProcessCycleTime(GetCurrentProcess(), &cycles) else {
            return .failure(BenchmarkError("QueryProcessCycleTime failed: \(GetLastError())"))
        }
        return .success(CPUTime(
            seconds: seconds(fileTimeHigh: kernel.dwHighDateTime, low: kernel.dwLowDateTime)
                + seconds(fileTimeHigh: user.dwHighDateTime, low: user.dwLowDateTime),
            cycles: UInt64(cycles)
        ))
    }

    static func sample() -> ProcessSample {
        var counters = PROCESS_MEMORY_COUNTERS()
        counters.cb = DWORD(MemoryLayout<PROCESS_MEMORY_COUNTERS>.size)
        let memory: Metric<PROCESS_MEMORY_COUNTERS> =
            K32GetProcessMemoryInfo(GetCurrentProcess(), &counters, counters.cb)
            ? .success(counters) : .failure(BenchmarkError("K32GetProcessMemoryInfo failed: \(GetLastError())"))
        return ProcessSample(
            cpu: cpu(),
            residentBytes: memory.map { UInt64($0.WorkingSetSize) },
            peakResidentBytes: memory.map { UInt64($0.PeakWorkingSetSize) },
            privateBytes: memory.map { UInt64($0.PagefileUsage) }
        )
    }

    static func restat(_ path: String) -> SnapshotRestat {
        let opened = path.withCString(encodedAs: UTF16.self) {
            CreateFileW(
                $0,
                DWORD(FILE_READ_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT),
                nil
            )
        }
        guard let handle = opened, handle != INVALID_HANDLE_VALUE else {
            let error = GetLastError()
            return error == DWORD(ERROR_FILE_NOT_FOUND) || error == DWORD(ERROR_PATH_NOT_FOUND)
                ? .notFound : .failed
        }
        defer { CloseHandle(handle) }
        var tag = FILE_ATTRIBUTE_TAG_INFO()
        var standard = FILE_STANDARD_INFO()
        guard GetFileInformationByHandleEx(
            handle, FileAttributeTagInfo, &tag, DWORD(MemoryLayout.size(ofValue: tag))
        ), GetFileInformationByHandleEx(
            handle, FileStandardInfo, &standard, DWORD(MemoryLayout.size(ofValue: standard))
        ) else { return .failed }
        let isDirectory = standard.Directory != 0
        let isReparse = tag.FileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0
        var bytes = UInt64(max(0, standard.AllocationSize.QuadPart))
        // The ordinary adapter sums every stream's allocation on NTFS.
        if !isDirectory, let streams = streamAllocation(handle) { bytes = streams }
        let kind: NodeKind = isReparse ? .symbolicLink : isDirectory ? .directory : .regularFile
        return .present(kind: kind, bytes: bytes, sharedStorage: !isDirectory && standard.NumberOfLinks > 1)
    }

    private static func streamAllocation(_ handle: HANDLE) -> UInt64? {
        // A stack temporary, not zeroed: only the entries the call writes,
        // chained by their next-entry offsets, are read.
        withUnsafeTemporaryAllocation(byteCount: 4_096, alignment: 8) { buffer -> UInt64? in
            guard GetFileInformationByHandleEx(
                handle, FileStreamInfo, buffer.baseAddress, DWORD(buffer.count)
            ) else { return nil }
            var total: UInt64 = 0
            var offset = 0
            while offset + 24 <= buffer.count {
                let next = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                let allocation = buffer.loadUnaligned(fromByteOffset: offset + 16, as: Int64.self)
                total &+= UInt64(max(0, allocation))
                if next == 0 { break }
                offset += next
            }
            return total
        }
    }

    static func renameReplacing(_ source: String, _ destination: String) throws {
        let moved = source.withCString(encodedAs: UTF16.self) { from in
            destination.withCString(encodedAs: UTF16.self) { to in
                MoveFileExW(from, to, DWORD(MOVEFILE_REPLACE_EXISTING))
            }
        }
        guard moved else { throw BenchmarkError("rename failed: \(GetLastError())") }
    }
    #else
    static func cpu() -> Metric<CPUTime> {
        var time = timespec()
        guard clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time) == 0 else {
            return .failure(BenchmarkError("clock_gettime(CLOCK_PROCESS_CPUTIME_ID) failed: errno \(errno)"))
        }
        return .success(CPUTime(seconds: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9, cycles: nil))
    }

    static func sample() -> ProcessSample {
        let cpu = Self.cpu()
        let resident: Metric<UInt64>
        let peak: Metric<UInt64>
        let anonymous: Metric<UInt64>
        #if os(Linux)
        let status = Result { try String(contentsOfFile: "/proc/self/status", encoding: .utf8) }
            .mapError { BenchmarkError("cannot read /proc/self/status: \($0)") }
        resident = status.flatMap { statusBytes("VmRSS:", in: $0) }
        peak = status.flatMap { statusBytes("VmHWM:", in: $0) }
        anonymous = status.flatMap { statusBytes("RssAnon:", in: $0) }
        #else
        var usage = rusage()
        peak = getrusage(RUSAGE_SELF, &usage) == 0
            ? .success(UInt64(usage.ru_maxrss)) : .failure(BenchmarkError("getrusage failed: errno \(errno)"))
        // `ru_maxrss` is the lifetime high-water mark: live memory is task_info's.
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let memory: Metric<task_vm_info_data_t> = result == KERN_SUCCESS
            ? .success(info) : .failure(BenchmarkError("task_info(TASK_VM_INFO) failed: \(result)"))
        resident = memory.map(\.resident_size)
        anonymous = memory.map(\.phys_footprint)
        #endif
        return ProcessSample(
            cpu: cpu,
            residentBytes: resident,
            peakResidentBytes: peak,
            privateBytes: anonymous
        )
    }

    static func restat(_ path: String) -> SnapshotRestat {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .notFound : .failed
        }
        let mode = info.st_mode & S_IFMT
        let kind: NodeKind = mode == S_IFDIR ? .directory
            : mode == S_IFLNK ? .symbolicLink
            : mode == S_IFREG ? .regularFile : .other
        return .present(
            kind: kind,
            bytes: UInt64(max(0, info.st_blocks)) * 512,
            sharedStorage: kind != .directory && info.st_nlink > 1
        )
    }

    static func renameReplacing(_ source: String, _ destination: String) throws {
        guard rename(source, destination) == 0 else { throw BenchmarkError("rename failed: \(errno)") }
    }
    #endif
}

struct BenchmarkError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
