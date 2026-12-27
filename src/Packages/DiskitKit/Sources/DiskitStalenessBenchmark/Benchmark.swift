import DiskitScanner
import Foundation

/// Cost harness: the size-relevant staleness rule against the
/// any-change rule, on a large synthetic snapshot whose real part is a
/// disposable fixture in the OS temporary directory, with real re-stat calls.
@main
struct StalenessBenchmark {
    static func main() async {
        do {
            try await run(try Options(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ options: Options) async throws {
        if options.selfCheck { return try SelfCheck.run(options) }
        let fixture = try Fixture(options: options)
        do { try await measure(fixture, options) } catch { throw fixture.remove(after: error) }
        try fixture.remove()
    }

    static func measure(_ fixture: Fixture, _ options: Options) async throws {
        var report = Report(options: options)
        print("fixture \(fixture.root.path)")

        report.add("restat", restatScenario(fixture))
        report.add("any-change decision", await anyChangeScenario())

        let large = try await Snapshot.build(fixture: fixture, syntheticNodes: options.nodes, seed: options.seed)
        report.note("large snapshot: \(large.nodeCount) nodes, root \(large.rootBytes) bytes, "
            + "threshold \(large.threshold) bytes, built in \(large.buildSeconds.formatted2) s, "
            + "private memory \(large.privateBytesDelta.deltaText(\.mebibytes, "MiB"))")
        report.add("flat-directory lookup", try await flatLookupScenario(fixture, large))
        report.add("steady profile, large snapshot", try await steadyScenario(fixture, large, options))
        report.add("storm, large snapshot", try await stormScenario(fixture, large, options))

        let small = try await Snapshot.build(fixture: fixture, syntheticNodes: 0, seed: options.seed)
        report.note("small snapshot: \(small.nodeCount) nodes, root \(small.rootBytes) bytes, "
            + "threshold \(small.threshold) bytes")
        report.add("steady profile, small snapshot", try await steadyScenario(fixture, small, options))

        print(report.text)
        if let output = options.output {
            try report.json.write(to: URL(fileURLWithPath: output), options: .atomic)
            print("wrote \(output)")
        }
    }

    // MARK: Scenarios

    static func restatScenario(_ fixture: Fixture) -> Measurement {
        var measurement = Measurement()
        let targets = [
            fixture.path("hot/d00/f00000"), fixture.path("hot/d00"), fixture.path("hot/d00/missing"),
        ]
        let before = Platform.sample()
        for index in 0 ..< 30_000 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = Platform.restat(targets[index % targets.count])
            measurement.record(nanoseconds: DispatchTime.now().uptimeNanoseconds - start, notices: 1)
        }
        measurement.finish(before: before, after: Platform.sample())
        measurement.detail = "existing file, directory and missing path, 10,000 each"
        return measurement
    }

    static func anyChangeScenario() async -> Measurement {
        // The current rule invalidates on its first event and stops watching.
        // Its decision is the only cost; afterwards it costs nothing.
        var measurement = Measurement()
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: DiscoveredEntry(
            displayName: "root", kind: .directory, reportedBytes: 0))
        await store.finishSuccess(unaccountedSpace: nil)
        let coverage = SnapshotChangeCoverage(newDirectories: true)
        let before = Platform.sample()
        for _ in 0 ..< 1_000 {
            guard var tracker = await SizeRelevantInvalidation.tracker(for: store, coverage: coverage) else { break }
            let start = DispatchTime.now().uptimeNanoseconds
            _ = await SizeRelevantInvalidation.evaluate(
                [.unlocated(.unspecified)], tracker: &tracker, store: store, restat: { _ in .failed })
            measurement.record(nanoseconds: DispatchTime.now().uptimeNanoseconds - start, notices: 1)
        }
        measurement.finish(before: before, after: Platform.sample())
        measurement.stale = "on the first notice, by design; watching then stops"
        measurement.detail = "at 143 changes/min the first notice arrives after ~0.42 s on average"
        return measurement
    }

    static func flatLookupScenario(_ fixture: Fixture, _ snapshot: Snapshot) async throws -> Measurement {
        var measurement = Measurement()
        var tracker = snapshot.tracker()
        let restatStart = (snapshot.restatClock.calls, snapshot.restatClock.nanoseconds)
        var generator = SplitMix64(seed: 7)
        let before = Platform.sample()
        var first: UInt64 = 0
        for index in 0 ..< 1_001 {
            let name = String(format: "flat/f%05d", Int(generator.next() % UInt64(fixture.flatFiles)))
            let start = DispatchTime.now().uptimeNanoseconds
            let outcome = await snapshot.evaluate([fixture.notice(name, .changed)], tracker: &tracker)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            if index == 0 { first = elapsed } else { measurement.record(nanoseconds: elapsed, notices: 1) }
            guard outcome == .unchanged else { throw BenchmarkError("flat lookup changed: \(outcome)") }
        }
        measurement.finish(before: before, after: Platform.sample())
        measurement.indexedEntries = await snapshot.store.changeLookupIndexedEntryCount
        measurement.restat(snapshot.restatClock, since: restatStart)
        measurement.detail = "first lookup in a \(fixture.flatFiles)-entry folder (builds its index) "
            + "\((Double(first) / 1e6).formatted2) ms; 1,000 later lookups below"
        return measurement
    }

    /// The Windows profile's 143 changes per minute, as a realistic mix.
    static func steadyScenario(_ fixture: Fixture, _ snapshot: Snapshot, _ options: Options) async throws -> Measurement {
        var measurement = Measurement()
        var tracker = snapshot.tracker()
        let restatStart = (snapshot.restatClock.calls, snapshot.restatClock.nanoseconds)
        var generator = SplitMix64(seed: options.seed ^ 0x51ead)
        let before = Platform.sample()
        var changes = 0
        outer: for minute in 0 ..< options.minutes {
            for _ in 0 ..< 143 {
                changes += 1
                for step in try fixture.steadyChange(&generator) {
                    try step.perform()
                    let batch = step.notices
                    guard !batch.isEmpty else { continue }
                    let outcome = await measurement.measure(notices: batch.count) {
                        await snapshot.evaluate(batch, tracker: &tracker)
                    }
                    if case let .stale(cause) = outcome {
                        measurement.stale = "after \(changes) changes (simulated minute \(minute + 1)): \(cause)"
                        break outer
                    }
                }
            }
        }
        measurement.finish(before: before, after: Platform.sample())
        measurement.trackedPaths = tracker.trackedPathCount
        measurement.driftingNodes = tracker.driftingNodeCount
        measurement.indexedEntries = await snapshot.store.changeLookupIndexedEntryCount
        measurement.rootDrift = tracker.drift(of: snapshot.store.rootID)
        measurement.restat(snapshot.restatClock, since: restatStart)
        measurement.detail = "\(changes) changes over \(options.minutes) simulated minutes"
        measurement.simulatedMinutes = Double(changes) / 143
        return measurement
    }

    /// A build or unpack: thousands of files created, then removed.
    static func stormScenario(_ fixture: Fixture, _ snapshot: Snapshot, _ options: Options) async throws -> Measurement {
        var measurement = Measurement()
        var tracker = snapshot.tracker()
        let restatStart = (snapshot.restatClock.calls, snapshot.restatClock.nanoseconds)
        let before = Platform.sample()
        var peakTracked = 0
        var peakPrivate = before.privateBytes
        for phase in [Fixture.StormPhase.create, .remove] {
            for batch in try fixture.storm(phase, files: options.stormFiles, batchSize: 256) {
                let outcome = await measurement.measure(notices: batch.count) {
                    await snapshot.evaluate(batch, tracker: &tracker)
                }
                if case let .stale(cause) = outcome {
                    measurement.stale = "\(phase): \(cause)"
                    break
                }
                peakTracked = max(peakTracked, tracker.trackedPathCount)
            }
            peakPrivate = peakPrivate.flatMap { peak in Platform.sample().privateBytes.map { max(peak, $0) } }
        }
        measurement.finish(before: before, after: Platform.sample())
        measurement.trackedPaths = tracker.trackedPathCount
        measurement.peakTrackedPaths = peakTracked
        measurement.peakPrivateDelta = before.privateBytes.flatMap { start in
            peakPrivate.map { Int64($0) - Int64(start) }
        }
        measurement.rootDrift = tracker.drift(of: snapshot.store.rootID)
        measurement.restat(snapshot.restatClock, since: restatStart)
        measurement.detail = "\(options.stormFiles) files created in new folders, then removed; batches of 256 notices"
        return measurement
    }
}

// MARK: - Snapshot

struct Snapshot {
    let store: TreeStore
    let nodeCount: Int
    let rootBytes: UInt64
    let threshold: UInt64
    let buildSeconds: Double
    let privateBytesDelta: Metric<Int64>

    func tracker() -> SizeRelevanceTracker {
        SizeRelevanceTracker(
            rootBytes: rootBytes,
            policy: SizeRelevancePolicy(coverage: SnapshotChangeCoverage(newDirectories: true))
        )
    }

    /// Re-stat calls and their wall time across every evaluation.
    final class RestatClock: @unchecked Sendable {
        var calls = 0
        var nanoseconds: UInt64 = 0
    }

    let restatClock = RestatClock()

    func evaluate(
        _ batch: [SnapshotChangeNotice],
        tracker: inout SizeRelevanceTracker
    ) async -> SizeRelevantInvalidation.Outcome {
        let clock = restatClock
        return await SizeRelevantInvalidation.evaluate(batch, tracker: &tracker, store: store, restat: {
            let start = DispatchTime.now().uptimeNanoseconds
            defer {
                clock.calls += 1
                clock.nanoseconds += DispatchTime.now().uptimeNanoseconds - start
            }
            return Platform.restat($0.displayPath)
        })
    }

    /// The fixture as scanned, plus a synthetic subtree of absent entries that
    /// no notice touches. Synthetic sizes average about 227 KB per file.
    static func build(fixture: Fixture, syntheticNodes: Int, seed: UInt64) async throws -> Snapshot {
        let before = Platform.sample()
        let started = DispatchTime.now().uptimeNanoseconds
        let store = TreeStore(scanID: ScanID(rawValue: 1), root: try entry(fixture.root.lastPathComponent, fixture.root.path))
        try await insertTree(store, under: store.rootID, path: fixture.root.path)
        if syntheticNodes > 0 {
            var generator = SplitMix64(seed: seed)
            let synthetic = try await store.insert(
                DiscoveredEntry(displayName: "synthetic", kind: .directory, reportedBytes: 4_096), under: store.rootID)
            var remaining = syntheticNodes - 1
            var top = 0
            while remaining > 0 {
                let folder = try await store.insert(DiscoveredEntry(
                    displayName: String(format: "t%04d", top), kind: .directory, reportedBytes: 4_096), under: synthetic)
                remaining -= 1
                top += 1
                for sub in 0 ..< 49 where remaining > 0 {
                    let inner = try await store.insert(DiscoveredEntry(
                        displayName: String(format: "s%02d", sub), kind: .directory, reportedBytes: 4_096), under: folder)
                    remaining -= 1
                    for file in 0 ..< 19 where remaining > 0 {
                        let bytes = UInt64(4_096) << (generator.next() % 9)
                        try await store.insert(DiscoveredEntry(
                            displayName: String(format: "f%02d.bin", file), kind: .regularFile, reportedBytes: bytes),
                            under: inner)
                        remaining -= 1
                    }
                }
            }
        }
        await store.finishSuccess(unaccountedSpace: nil)
        let root = try await store.record(store.rootID)
        let count = await store.count
        let after = Platform.sample()
        let probe = SizeRelevanceTracker(
            rootBytes: root.aggregateBytes, policy: SizeRelevancePolicy(coverage: .init(newDirectories: true)))
        return Snapshot(
            store: store,
            nodeCount: count,
            rootBytes: root.aggregateBytes,
            threshold: probe.threshold,
            buildSeconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9,
            privateBytesDelta: before.privateBytes.change(to: after.privateBytes) { Int64($1) - Int64($0) }
        )
    }

    private static func entry(_ name: String, _ path: String) throws -> DiscoveredEntry {
        guard case let .present(kind, bytes, _) = Platform.restat(path) else {
            throw BenchmarkError("cannot measure \(path)")
        }
        return DiscoveredEntry(displayName: name, kind: kind, reportedBytes: bytes)
    }

    private static func insertTree(_ store: TreeStore, under parent: NodeID, path: String) async throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: path).sorted() {
            let child = path + "/" + name
            let record = try entry(name, child)
            let id = try await store.insert(record, under: parent)
            if record.kind == .directory { try await insertTree(store, under: id, path: child) }
        }
    }
}

// MARK: - Fixture

/// A disposable tree in the OS temporary directory. Every mutation stays in it.
final class Fixture {
    enum StormPhase: String { case create, remove }

    let root: URL
    let flatFiles: Int
    private var hotFiles: [String] = []
    private var serial = 0
    /// Self-check seam: called with the full path before each file write and
    /// before the root's removal; a throw fails that step.
    private let fault: (String) throws -> Void

    init(options: Options, fault: @escaping (String) throws -> Void = { _ in }) throws {
        let parent = options.fixtureParent.map(URL.init(fileURLWithPath:)) ?? FileManager.default.temporaryDirectory
        root = parent.appendingPathComponent("diskit-stl01-\(UUID().uuidString)", isDirectory: true)
        flatFiles = options.flatFiles
        self.fault = fault
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            // Fails when the root exists, so `remove` only ever deletes a
            // directory this fixture created.
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        } catch {
            throw BenchmarkError("cannot create fixture \(root.path): \(error)")
        }
        do { try populate(options) } catch {
            throw remove(after: BenchmarkError("cannot build fixture \(root.path): \(error)"))
        }
    }

    private func populate(_ options: Options) throws {
        var generator = SplitMix64(seed: options.seed ^ 0xf1)
        let manager = FileManager.default
        for directory in ["hot/cache", "logs", "flat"] + (0 ..< 20).map({ String(format: "hot/d%02d", $0) }) {
            try manager.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        for index in 0 ..< options.hotFiles {
            let name = String(format: "hot/d%02d/f%05d", index % 20, index)
            try write(name, bytes: 1_024 + Int(generator.next() % 64_512))
            hotFiles.append(name)
        }
        try write("logs/app.log", bytes: 4_096)
        for index in 0 ..< flatFiles { try write(String(format: "flat/f%05d", index), bytes: 0) }
    }

    /// Removes the owned root and nothing else. The error names what is left.
    func remove() throws {
        do {
            try fault(root.path)
            try FileManager.default.removeItem(at: root)
        } catch {
            throw BenchmarkError("fixture left at \(root.path): \(error)")
        }
    }

    /// Removes the fixture after a failure. `primary` stays the error; a
    /// failed removal is noted after it.
    func remove(after primary: any Error) -> any Error {
        do { try remove() } catch { return BenchmarkError("\(primary); \(error)") }
        return primary
    }

    func path(_ relative: String) -> String { root.path + "/" + relative }

    func notice(_ relative: String, _ kind: SnapshotChangeKind) -> SnapshotChangeNotice {
        .located(SnapshotChangePath(
            components: relative.split(separator: "/").map { Array($0.utf8) },
            displayPath: path(relative)
        ), kind)
    }

    private func write(_ relative: String, bytes: Int) throws {
        try fault(path(relative))
        guard FileManager.default.createFile(atPath: path(relative), contents: Data(count: bytes)) else {
            throw BenchmarkError("cannot write \(path(relative))")
        }
    }

    private func append(_ relative: String, bytes: Int) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path(relative)))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(count: bytes))
    }

    private func delete(_ relative: String) throws {
        try FileManager.default.removeItem(atPath: path(relative))
    }

    private func size(_ relative: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path(relative)))?[.size] as? NSNumber)?.intValue ?? 0
    }

    struct Step {
        let perform: () throws -> Void
        let notices: [SnapshotChangeNotice]
    }

    /// One change of the steady mix: filesystem steps, each followed by the
    /// notice batch a watch would deliver for it.
    func steadyChange(_ generator: inout SplitMix64) throws -> [Step] {
        serial += 1
        let roll = generator.next() % 100
        let hot = hotFiles[Int(generator.next() % UInt64(hotFiles.count))]
        switch roll {
        case 0 ..< 45: // in-place rewrite, same length
            let length = size(hot)
            return [Step(perform: { try self.write(hot, bytes: length) },
                         notices: [notice(hot, .changed), notice(hot, .changed)])]
        case 45 ..< 60: // log append
            let length = 512 + Int(generator.next() % 3_585)
            return [Step(perform: { try self.append("logs/app.log", bytes: length) },
                         notices: [notice("logs/app.log", .changed)])]
        case 60 ..< 75: // short-lived temporary file, judged with or between its steps
            let temporary = "hot/d\(String(format: "%02d", serial % 20))/~tmp\(serial)"
            let length = 1_024 + Int(generator.next() % 64_512)
            let created = [notice(temporary, .created), notice(temporary, .changed)]
            let removed = [notice(temporary, .removed)]
            if generator.next() % 2 == 0 {
                return [Step(perform: {
                    try self.write(temporary, bytes: length)
                    try self.delete(temporary)
                }, notices: created + removed)]
            }
            return [Step(perform: { try self.write(temporary, bytes: length) }, notices: created),
                    Step(perform: { try self.delete(temporary) }, notices: removed)]
        case 75 ..< 85: // atomic save over a presented file
            let temporary = hot + ".tmp"
            let length = max(0, size(hot) + Int(generator.next() % 2_049) - 1_024)
            return [Step(perform: {
                try self.write(temporary, bytes: length)
                try Platform.renameReplacing(self.path(temporary), self.path(hot))
            }, notices: [notice(temporary, .created), notice(temporary, .changed),
                         notice(temporary, .renamedFrom), notice(hot, .renamedTo)])]
        case 85 ..< 95: // new cache entry
            let name = "hot/cache/c\(serial)"
            let length = 1_024 + Int(generator.next() % 15_361)
            return [Step(perform: { try self.write(name, bytes: length) },
                         notices: [notice(name, .created), notice(name, .changed)])]
        default: // cache eviction of a presented file
            guard hotFiles.count > 100 else { return [] }
            hotFiles.removeAll { $0 == hot }
            return [Step(perform: { try self.delete(hot) }, notices: [notice(hot, .removed)])]
        }
    }

    func storm(_ phase: StormPhase, files: Int, batchSize: Int) throws -> [[SnapshotChangeNotice]] {
        var batches: [[SnapshotChangeNotice]] = []
        var current: [SnapshotChangeNotice] = []
        func emit(_ items: [SnapshotChangeNotice]) {
            current += items
            if current.count >= batchSize {
                batches.append(current)
                current = []
            }
        }
        switch phase {
        case .create:
            for index in 0 ..< files {
                let folder = String(format: "storm/d%03d", index / 100)
                if index % 100 == 0 {
                    try FileManager.default.createDirectory(atPath: path(folder), withIntermediateDirectories: true)
                    emit([notice(folder, .created)])
                }
                let name = folder + String(format: "/f%05d.o", index)
                try write(name, bytes: 1 + index % 4_096)
                emit([notice(name, .created), notice(name, .changed)])
            }
        case .remove:
            for index in 0 ..< files {
                let folder = String(format: "storm/d%03d", index / 100)
                let name = folder + String(format: "/f%05d.o", index)
                try delete(name)
                emit([notice(name, .removed)])
                if index % 100 == 99 || index == files - 1 {
                    try delete(folder)
                    emit([notice(folder, .removed)])
                }
            }
            try delete("storm")
            emit([notice("storm", .removed)])
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }
}

// MARK: - Measurement and report

struct Measurement {
    var latencies: [UInt64] = []
    var notices = 0
    /// Summed over `measure` windows; nil until one runs, and then `finish`
    /// takes the whole scenario.
    var cpu: Metric<CPUTime>?
    var privateDelta: Metric<Int64> = .failure(BenchmarkError("not sampled"))
    var peakResidentBytes: Metric<UInt64> = .failure(BenchmarkError("not sampled"))
    var trackedPaths: Int?
    var peakTrackedPaths: Int?
    var driftingNodes: Int?
    var indexedEntries: Int?
    var rootDrift: Int64?
    var peakPrivateDelta: Metric<Int64>?
    var simulatedMinutes: Double?
    var stale: String?
    var detail = ""
    var restatCalls: Int?
    var restatMilliseconds: Double?

    mutating func restat(_ clock: Snapshot.RestatClock, since start: (Int, UInt64)) {
        restatCalls = clock.calls - start.0
        restatMilliseconds = Double(clock.nanoseconds - start.1) / 1e6
    }

    mutating func record(nanoseconds: UInt64, notices count: Int) {
        latencies.append(nanoseconds)
        notices += count
    }

    /// Times one judged batch; CPU is sampled only around the evaluation.
    mutating func measure(
        notices count: Int,
        _ body: () async -> SizeRelevantInvalidation.Outcome
    ) async -> SizeRelevantInvalidation.Outcome {
        let before = Platform.cpu()
        let start = DispatchTime.now().uptimeNanoseconds
        let outcome = await body()
        record(nanoseconds: DispatchTime.now().uptimeNanoseconds - start, notices: count)
        let window = before.change(to: Platform.cpu()) { $1 - $0 }
        cpu = cpu.map { total in total.flatMap { sum in window.map { sum + $0 } } } ?? window
        return outcome
    }

    mutating func finish(before: ProcessSample, after: ProcessSample) {
        if cpu == nil { cpu = before.cpu.change(to: after.cpu) { $1 - $0 } }
        privateDelta = before.privateBytes.change(to: after.privateBytes) { Int64($1) - Int64($0) }
        peakResidentBytes = after.peakResidentBytes
    }

    /// CPU as reported: time where the clock resolved the summed work, raw
    /// cycles where it did not, or why there is no figure.
    private enum CPUFigure {
        case seconds(Double), cycles(UInt64), unavailable(String)
    }

    private var cpuFigure: CPUFigure {
        switch cpu {
        case nil: .unavailable("not sampled")
        case let .failure(error): .unavailable(error.description)
        case let .success(used):
            if let cycles = used.cycles, used.seconds < Platform.coarseCPUFloorSeconds {
                .cycles(cycles)
            } else {
                .seconds(used.seconds)
            }
        }
    }

    /// A metric under `key`, or its diagnostic under `key` + "Unavailable".
    private static func put<Value>(_ metric: Metric<Value>, _ key: String, into result: inout [String: Any]) {
        switch metric {
        case let .success(value): result[key] = value
        case let .failure(error): result[key + "Unavailable"] = error.description
        }
    }

    func percentile(_ fraction: Double) -> Double {
        guard !latencies.isEmpty else { return 0 }
        let sorted = latencies.sorted()
        let index = min(sorted.count - 1, Int((Double(sorted.count) * fraction).rounded(.up)) - 1)
        return Double(sorted[max(0, index)]) / 1_000
    }

    var dictionary: [String: Any] {
        var result: [String: Any] = [
            "detail": detail,
            "batches": latencies.count,
            "notices": notices,
            "latencyMicroseconds": [
                "p50": percentile(0.5), "p95": percentile(0.95), "p99": percentile(0.99),
                "max": percentile(1.0),
            ],
        ]
        switch cpuFigure {
        case let .seconds(seconds):
            result["cpuMilliseconds"] = seconds * 1_000
            result["cpuMicrosecondsPerNotice"] = notices > 0 ? seconds * 1e6 / Double(notices) : 0
            if let simulatedMinutes {
                result["cpuMillisecondsPerMinuteAt143"] = simulatedMinutes > 0 ? seconds * 1_000 / simulatedMinutes : 0
            }
        case let .cycles(cycles):
            result["cpuCycles"] = cycles
            result["cpuCyclesPerNotice"] = notices > 0 ? Double(cycles) / Double(notices) : 0
            if let simulatedMinutes {
                result["cpuCyclesPerMinuteAt143"] = simulatedMinutes > 0 ? Double(cycles) / simulatedMinutes : 0
            }
        case let .unavailable(why):
            result["cpuUnavailable"] = why
        }
        Self.put(privateDelta, "privateBytesDelta", into: &result)
        Self.put(peakResidentBytes, "peakResidentBytes", into: &result)
        if let trackedPaths { result["trackedPaths"] = trackedPaths }
        if let peakTrackedPaths { result["peakTrackedPaths"] = peakTrackedPaths }
        if let driftingNodes { result["driftingNodes"] = driftingNodes }
        if let indexedEntries { result["indexedEntries"] = indexedEntries }
        if let rootDrift { result["rootDriftBytes"] = rootDrift }
        if let peakPrivateDelta { Self.put(peakPrivateDelta, "peakPrivateBytesDelta", into: &result) }
        if let restatCalls { result["restatCalls"] = restatCalls }
        if let restatMilliseconds { result["restatWallMilliseconds"] = restatMilliseconds }
        if let simulatedMinutes { result["simulatedMinutes"] = simulatedMinutes }
        result["stale"] = stale ?? "no"
        return result
    }

    var text: String {
        var lines = ["  \(detail)"]
        let figure = cpuFigure
        let work = "  batches \(latencies.count), notices \(notices), CPU "
        switch figure {
        case let .seconds(seconds):
            lines.append(work + String(
                format: "%.2f ms (%.2f µs/notice)",
                seconds * 1_000, notices > 0 ? seconds * 1e6 / Double(notices) : 0))
        case let .cycles(cycles):
            lines.append(work + String(
                format: "\(cycles) raw cycles (%.0f cycles/notice), below the process CPU clock's resolution",
                notices > 0 ? Double(cycles) / Double(notices) : 0))
        case let .unavailable(why):
            lines.append(work + "unavailable (\(why))")
        }
        lines.append(String(
            format: "  latency µs p50 %.1f p95 %.1f p99 %.1f max %.1f",
            percentile(0.5), percentile(0.95), percentile(0.99), percentile(1.0)))
        var memory = "  private memory \(privateDelta.deltaText(\.kibibytes, "KiB"))"
        if let peakPrivateDelta { memory += ", peak \(peakPrivateDelta.deltaText(\.kibibytes, "KiB"))" }
        lines.append(memory)
        var state: [String] = []
        if let trackedPaths { state.append("tracked paths \(trackedPaths)") }
        if let peakTrackedPaths { state.append("peak tracked \(peakTrackedPaths)") }
        if let driftingNodes { state.append("drifting nodes \(driftingNodes)") }
        if let indexedEntries { state.append("indexed names \(indexedEntries)") }
        if let rootDrift { state.append("root drift \(rootDrift) B") }
        if !state.isEmpty { lines.append("  " + state.joined(separator: ", ")) }
        if let restatCalls, let restatMilliseconds {
            let total = Double(latencies.reduce(0, +)) / 1e6
            lines.append(String(
                format: "  re-stat: %d calls, %.2f ms wall (%.0f%% of judged-batch wall time)",
                restatCalls, restatMilliseconds, total > 0 ? restatMilliseconds * 100 / total : 0))
        }
        if let simulatedMinutes, simulatedMinutes > 0 {
            switch figure {
            case let .seconds(seconds):
                lines.append(String(format: "  CPU per minute at 143 changes/min: %.3f ms", seconds * 1_000 / simulatedMinutes))
            case let .cycles(cycles):
                lines.append(String(
                    format: "  CPU per minute at 143 changes/min: %.0f raw cycles", Double(cycles) / simulatedMinutes))
            case .unavailable:
                break
            }
        }
        lines.append("  stale: \(stale ?? "no")")
        return lines.joined(separator: "\n")
    }
}

struct Report {
    private var sections: [(String, Measurement)] = []
    private var notes: [String] = []
    private let options: Options

    init(options: Options) { self.options = options }

    mutating func add(_ name: String, _ measurement: Measurement) {
        sections.append((name, measurement))
        print("done: \(name)")
    }
    mutating func note(_ text: String) { notes.append(text) }

    var text: String {
        (notes + sections.map { "\n\($0.0)\n\($0.1.text)" }).joined(separator: "\n")
    }

    var json: Data {
        let object: [String: Any] = [
            "options": options.dictionary,
            "notes": notes,
            "scenarios": Dictionary(uniqueKeysWithValues: sections.map { ($0.0, $0.1.dictionary) }),
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}

struct Options {
    var nodes = 1_000_000
    var hotFiles = 2_000
    var flatFiles = 20_000
    var minutes = 60
    var stormFiles = 25_000
    var seed: UInt64 = 0x57_1001
    var output: String?
    var fixtureParent: String?
    var selfCheck = false

    init<Arguments: Sequence>(_ arguments: Arguments) throws where Arguments.Element == String {
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            if argument == "--self-check" {
                selfCheck = true
                continue
            }
            guard let value = iterator.next() else { throw BenchmarkError("missing value for \(argument)") }
            switch argument {
            case "--nodes": nodes = try Self.integer(value)
            case "--hot-files": hotFiles = try Self.integer(value)
            case "--flat-files": flatFiles = try Self.integer(value)
            case "--minutes": minutes = try Self.integer(value)
            case "--storm-files": stormFiles = try Self.integer(value)
            case "--output": output = value
            case "--fixture-parent": fixtureParent = value
            default: throw BenchmarkError("unknown option \(argument)")
            }
        }
        guard hotFiles >= 200, flatFiles >= 1, minutes >= 1, stormFiles >= 1 else {
            throw BenchmarkError("--hot-files ≥ 200, --flat-files ≥ 1, --minutes ≥ 1, --storm-files ≥ 1")
        }
    }

    private static func integer(_ value: String) throws -> Int {
        guard let result = Int(value), result >= 0 else { throw BenchmarkError("bad number \(value)") }
        return result
    }

    var dictionary: [String: Any] {
        ["nodes": nodes, "hotFiles": hotFiles, "flatFiles": flatFiles, "minutes": minutes, "stormFiles": stormFiles]
    }
}

struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

extension Double {
    var formatted2: String { String(format: "%.2f", self) }
}

extension Int64 {
    var kibibytes: Int64 { self / 1_024 }
    var mebibytes: Int64 { self / 1_048_576 }
}

extension Result where Success == Int64, Failure == BenchmarkError {
    /// A signed byte delta in `unit`, or why there is none.
    func deltaText(_ scaled: KeyPath<Int64, Int64>, _ unit: String) -> String {
        switch self {
        case let .success(bytes): "\(bytes >= 0 ? "+" : "")\(bytes[keyPath: scaled]) \(unit)"
        case let .failure(error): "unavailable (\(error))"
        }
    }
}
