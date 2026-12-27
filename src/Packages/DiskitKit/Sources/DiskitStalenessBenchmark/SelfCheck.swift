import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// `--self-check`: the benchmark's runnable check, since it has no test
/// target. Fixture cases run in a directory this check creates under the
/// fixture parent and removes again; failures come from the fixture's seam.
enum SelfCheck {
    static func run(_ options: Options) throws {
        let parent = options.fixtureParent.map(URL.init(fileURLWithPath:)) ?? FileManager.default.temporaryDirectory
        let home = parent.appendingPathComponent("diskit-stl01-selfcheck-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try Data().write(to: home.appendingPathComponent("keep"))
        } catch {
            throw BenchmarkError("self-check: cannot prepare \(home.path): \(error)")
        }
        var small = options
        small.hotFiles = 200
        small.flatFiles = 10
        small.fixtureParent = home.path

        var failed = 0
        func check(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                print("ok: \(name)")
            } catch {
                failed += 1
                print("FAILED: \(name): \(error)")
            }
        }
        /// Only the sentinel is left: the fixture is gone and nothing else was touched.
        func expectOnlySentinel() throws {
            let left = try FileManager.default.contentsOfDirectory(atPath: home.path)
            try expect(left == ["keep"], "\(home.path) holds \(left.sorted())")
        }

        check("a failed construction removes its own root and keeps the error") {
            var writes = 0
            let message = thrown {
                _ = try Fixture(options: small, fault: { _ in
                    writes += 1
                    if writes == 50 { throw BenchmarkError("planted write failure") }
                })
            }
            try expect(message?.contains("planted write failure") == true, "original error lost: \(message ?? "no error")")
            try expect(message?.contains(home.path + "/diskit-stl01-") == true, "full path missing: \(message ?? "")")
            try expect(message?.contains("fixture left at") == false, "rollback reported as failed: \(message ?? "")")
            try expectOnlySentinel()
        }

        check("a failed removal names the leftover path beside the primary error") {
            var failing = false
            let fixture = try Fixture(options: small, fault: { _ in
                if failing { throw BenchmarkError("planted removal failure") }
            })
            let left = "fixture left at \(fixture.root.path): planted removal failure"
            failing = true
            let alone = thrown { try fixture.remove() }
            let both = "\(fixture.remove(after: BenchmarkError("planted run failure")))"
            failing = false
            try expect(alone == left, "removal failure not reported: \(alone ?? "no error")")
            try expect(both == "planted run failure; " + left, "primary error or leftover path lost: \(both)")
            try expect(FileManager.default.fileExists(atPath: fixture.path("logs/app.log")), "fixture gone after a failed removal")
            let primary = "\(fixture.remove(after: BenchmarkError("planted run failure")))"
            try expect(primary == "planted run failure", "primary error changed: \(primary)")
            try expectOnlySentinel()
        }

        #if canImport(Darwin)
        check("a live-memory drop below an earlier peak is visible") {
            let size = 64 << 20
            guard let block = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
                  block != MAP_FAILED else { throw BenchmarkError("mmap failed: \(errno)") }
            memset(block, 1, size)
            let held = Platform.sample()
            munmap(block, size)
            let released = Platform.sample()
            let report = "held \(held), released \(released)"
            try expect(released.peakResidentBytes.get() >= held.peakResidentBytes.get(), "peak fell: \(report)")
            try expect(released.privateBytes.get() + UInt64(size / 2) <= held.privateBytes.get(), "private memory did not fall: \(report)")
            try expect(released.residentBytes.get() + UInt64(size / 2) <= held.residentBytes.get(), "resident memory did not fall: \(report)")
        }
        #endif

        check("CPU time converts from FILETIME halves, with no clock involved") {
            try expect(Platform.seconds(fileTimeHigh: 0, low: 10_000_000) == 1, "10,000,000 units are not 1 s")
            try expect(Platform.seconds(fileTimeHigh: 0, low: 156_250) == 0.015625, "156,250 units are not 15.625 ms")
            try expect(Platform.seconds(fileTimeHigh: 1, low: 0) == 429.4967296, "the high half is not 2^32 units")
        }

        func sample(failing: Bool, cpu: Double = 0, privateBytes: UInt64 = 0) -> ProcessSample {
            func metric<Value>(_ value: Value) -> Metric<Value> {
                failing ? .failure(BenchmarkError("planted query failure")) : .success(value)
            }
            return ProcessSample(
                cpu: metric(CPUTime(seconds: cpu, cycles: nil)), residentBytes: metric(privateBytes),
                peakResidentBytes: metric(privateBytes), privateBytes: metric(privateBytes))
        }
        func finished(before: ProcessSample, after: ProcessSample) -> Measurement {
            var measurement = Measurement()
            measurement.finish(before: before, after: after)
            return measurement
        }
        let valid = sample(failing: false, cpu: 2, privateBytes: 64 << 20)

        check("two valid samples give their difference") {
            let measurement = finished(before: sample(failing: false, cpu: 0.5, privateBytes: 16 << 20), after: valid)
            try expect(measurement.text.contains("CPU 1500.00 ms"), "CPU is not the difference: \(measurement.text)")
            try expect(measurement.text.contains("private memory +49152 KiB"), "memory is not the difference: \(measurement.text)")
            try expect(measurement.dictionary["privateBytesDelta"] as? Int64 == 48 << 20, "report: \(measurement.dictionary)")
        }

        check("a failed sample on one side leaves its deltas unavailable, naming the side") {
            for (side, measurement) in [
                ("before", finished(before: sample(failing: true), after: valid)),
                ("after", finished(before: valid, after: sample(failing: true))),
            ] {
                let diagnostic = "unavailable (\(side): planted query failure)"
                try expect(measurement.text.contains("CPU " + diagnostic), "\(side) CPU: \(measurement.text)")
                try expect(measurement.text.contains("private memory " + diagnostic), "\(side) memory: \(measurement.text)")
                let report = measurement.dictionary
                try expect(report["cpuMilliseconds"] == nil && report["privateBytesDelta"] == nil, "\(side) figures reported: \(report)")
                try expect(report["cpuUnavailable"] != nil && report["privateBytesDeltaUnavailable"] != nil, "\(side) diagnostics missing: \(report)")
            }
        }

        check("failed samples on both sides leave their deltas unavailable, naming both") {
            let measurement = finished(before: sample(failing: true), after: sample(failing: true))
            let diagnostic = "unavailable (before: planted query failure; after: planted query failure)"
            try expect(measurement.text.contains("CPU " + diagnostic), "CPU: \(measurement.text)")
            try expect(measurement.text.contains("private memory " + diagnostic), "memory: \(measurement.text)")
            let report = measurement.dictionary
            try expect(report["cpuMilliseconds"] == nil && report["privateBytesDelta"] == nil, "figures reported: \(report)")
            try expect(report["peakResidentBytes"] == nil && report["peakResidentBytesUnavailable"] != nil, "peak reported: \(report)")
        }

        check("summed CPU below the coarse clock's floor is labeled as raw cycles") {
            var measurement = Measurement()
            measurement.record(nanoseconds: 1, notices: 4)
            measurement.cpu = .success(CPUTime(seconds: Platform.coarseCPUFloorSeconds / 2, cycles: 1_000))
            try expect(measurement.text.contains("CPU 1000 raw cycles (250 cycles/notice)"), "short window: \(measurement.text)")
            try expect(measurement.dictionary["cpuCycles"] as? UInt64 == 1_000, "short window: \(measurement.dictionary)")
            try expect(measurement.dictionary["cpuMilliseconds"] == nil, "short window as time: \(measurement.dictionary)")
            measurement.cpu = .success(CPUTime(seconds: Platform.coarseCPUFloorSeconds, cycles: 1_000))
            try expect(measurement.text.contains("CPU 312.50 ms"), "long window: \(measurement.text)")
            measurement.cpu = .success(CPUTime(seconds: 0.001, cycles: nil))
            try expect(measurement.text.contains("CPU 1.00 ms"), "fine clock: \(measurement.text)")
        }

        check("a /proc/self/status field is its value in bytes, or an error") {
            let status = "Name:\tdiskit\nVmHWM:\t    2048 kB\nVmRSS:\t    1024 kB\nThreads:\t4\n"
            try expect(try Platform.statusBytes("VmRSS:", in: status).get() == 1_048_576, "VmRSS misread")
            try expect(try Platform.statusBytes("VmHWM:", in: status).get() == 2_097_152, "VmHWM misread")
            try expect((try? Platform.statusBytes("RssAnon:", in: status).get()) == nil, "a missing field read as a value")
            try expect((try? Platform.statusBytes("VmRSS:", in: "VmRSS:\tmany kB\n").get()) == nil, "a malformed field read as a value")
        }

        do { try FileManager.default.removeItem(at: home) } catch {
            throw BenchmarkError("self-check: left \(home.path): \(error)")
        }
        guard failed == 0 else { throw BenchmarkError("self-check: \(failed) failed") }
        print("self-check passed")
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw BenchmarkError(message()) }
    }

    /// The description of the error `body` throws, or nil when it returns.
    private static func thrown(_ body: () throws -> Void) -> String? {
        do { try body() } catch { return "\(error)" }
        return nil
    }
}
