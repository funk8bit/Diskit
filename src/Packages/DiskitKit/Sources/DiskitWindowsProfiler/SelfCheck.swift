import DiskitScanner
import DiskitWindowsAdapter
import Foundation
import WinSDK

/// `--self-check` alone: the profiler's runnable check, since it has no test
/// target. It covers the argument-to-report rules for production and
/// signature mode and for serial metadata, signature
/// rows from raw names on fixture scans, and watch samples whose native
/// queries failed.
enum ProfilerSelfCheck {
    static func run() async -> Bool {
        var passed = true
        func check(_ name: String, _ failure: String?) {
            print(failure == nil ? "ok: \(name)" : "FAILED: \(name): \(failure!)")
            passed = passed && failure == nil
        }
        for (arguments, refused) in [
            (["--production", "--width", "2", "C:\\fixture"], ["--width"]),
            (["--production", "--permits", "4", "C:\\fixture"], ["--permits"]),
            (["--production", "--serial-metadata", "C:\\fixture"], ["--serial-metadata"]),
            (["--signature", "rows.txt", "--fresh-stream-buffer", "C:\\fixture"], ["--fresh-stream-buffer"]),
            (["--signature", "rows.txt", "--unknown-media", "C:\\fixture"], ["--unknown-media"]),
            (["--signature", "rows.txt", "--width", "2", "--permits", "4", "C:\\fixture"], ["--width", "--permits"]),
        ] {
            let result = DiskitWindowsProfiler.parse(arguments)
            var named: [String]?
            if case let .failure(.notAppliedInProduction(controls)) = result { named = controls }
            check("\(arguments.joined(separator: " ")) is refused, naming \(refused.joined(separator: " "))",
                  named == refused ? nil : "parsed as \(result)")
        }
        for (arguments, refused) in [
            (["--width", "2", "--serial-metadata", "C:\\fixture"], ["--width"]),
            (["--permits", "4", "--serial-metadata", "C:\\fixture"], ["--permits"]),
            (["--width", "2", "--permits", "4", "--serial-metadata", "C:\\fixture"], ["--width", "--permits"]),
        ] {
            let result = DiskitWindowsProfiler.parse(arguments)
            var named: [String]?
            if case let .failure(.notAppliedWithSerialMetadata(controls)) = result { named = controls }
            check("\(arguments.joined(separator: " ")) is refused, naming \(refused.joined(separator: " "))",
                  named == refused ? nil : "parsed as \(result)")
        }
        let fixedSettings = [
            "production": "true", "streamBufferStrategy": "directoryScratch",
            "metadataPipelineStrategy": "bounded", "metadataPipelineWidth": "8", "metadataPermits": "8",
            "mediaClassificationStrategy": "automatic", "adapter": "absent", "storeInsertion": "absent",
            "adapterUnavailable": "production and signature scans attach no attribution",
            "storeInsertionUnavailable": "production and signature scans attach no attribution",
        ]
        for (name, arguments, expected) in [
            ("--production --directories 2 reports the fixed settings and no attribution",
             ["--production", "--directories", "2", "C:\\fixture"], fixedSettings),
            ("--signature reports the fixed settings and no attribution",
             ["--signature", "rows.txt", "C:\\fixture"], fixedSettings),
            ("a local scan reports its requested settings and attribution",
             ["--width", "2", "--permits", "3", "--fresh-stream-buffer", "C:\\fixture"], [
                 "production": "false", "streamBufferStrategy": "freshPerEntry",
                 "metadataPipelineStrategy": "bounded", "metadataPipelineWidth": "2", "metadataPermits": "3",
                 "mediaClassificationStrategy": "automatic", "adapter": "present", "storeInsertion": "present",
                 "adapterUnavailable": "absent", "storeInsertionUnavailable": "absent",
             ]),
            ("a local scan's permits follow its width unless given",
             ["--width", "4", "C:\\fixture"], [
                 "metadataPipelineStrategy": "bounded", "metadataPipelineWidth": "4", "metadataPermits": "4",
                 "metadataPermitsUnavailable": "absent",
             ]),
            ("a serial local scan reports no permit pool",
             ["--serial-metadata", "C:\\fixture"], [
                 "production": "false", "metadataPipelineStrategy": "serial", "metadataPipelineWidth": "1",
                 "metadataPermits": "absent", "metadataPermitsUnavailable": "serial metadata has no permit pool",
             ]),
        ] {
            guard case let .success(options) = DiskitWindowsProfiler.parse(arguments) else {
                check(name, "refused")
                continue
            }
            let report = DiskitWindowsProfiler.settingsReport(
                options,
                adapter: WindowsScannerAttribution().snapshot(),
                store: TreeStoreInsertionAttribution().snapshot()
            )
            let differences = expected.keys.sorted().compactMap { key -> String? in
                let actual = switch report[key] {
                case nil: "absent"
                case let value? where value is [String: Any]: "present"
                case let value?: "\(value)"
                }
                return actual == expected[key] ? nil : "\(key) = \(actual), expected \(expected[key]!)"
            }
            check(name, differences.isEmpty ? nil : differences.joined(separator: "; "))
        }

        await checkSignature(check)

        let error5 = "K32GetProcessMemoryInfo failed: Windows error 5"
        let memory = { (bytes: UInt64) in
            var counters = PROCESS_MEMORY_COUNTERS()
            counters.PagefileUsage = SIZE_T(bytes)
            return ProfilerWatch.privateBytes(memoryInfo: true, lastError: 0, counters: counters)
        }
        let failedMemory = ProfilerWatch.privateBytes(
            memoryInfo: false, lastError: 5, counters: PROCESS_MEMORY_COUNTERS()
        )
        let times = { (milliseconds: UInt32) in
            ProfilerWatch.cpu(getProcessTimes: true, lastError: 0,
                              kernel: FILETIME(dwLowDateTime: milliseconds * 10_000, dwHighDateTime: 0),
                              user: FILETIME(dwLowDateTime: milliseconds * 10_000, dwHighDateTime: 0))
        }
        let failedTimes = ProfilerWatch.cpu(getProcessTimes: false, lastError: 6, kernel: FILETIME(), user: FILETIME())
        let error6 = "GetProcessTimes failed: Windows error 6"
        for (name, key, before, after, expectedKey, expectedValue) in [
            ("two valid samples give their difference", "privateBytesDelta",
             memory(16 << 20), memory(64 << 20), "privateBytesDelta", "\(48 << 20)"),
            ("a failed memory sample before leaves the delta unavailable, naming the side", "privateBytesDelta",
             failedMemory, memory(64 << 20), "privateBytesDeltaUnavailable", "before: \(error5)"),
            ("a failed memory sample after leaves the delta unavailable, naming the side", "privateBytesDelta",
             memory(64 << 20), failedMemory, "privateBytesDeltaUnavailable", "after: \(error5)"),
            ("failed memory samples on both sides leave the delta unavailable, naming both", "privateBytesDelta",
             failedMemory, failedMemory, "privateBytesDeltaUnavailable", "before: \(error5); after: \(error5)"),
            ("a failed CPU sample before leaves the CPU time unavailable", "processCPUNanoseconds",
             failedTimes, times(20), "processCPUNanosecondsUnavailable", "before: \(error6)"),
            ("a failed CPU sample after leaves the CPU time unavailable, without a trap", "processCPUNanoseconds",
             times(20), failedTimes, "processCPUNanosecondsUnavailable", "after: \(error6)"),
        ] as [(String, String, ProfilerWatch.Sampled, ProfilerWatch.Sampled, String, String)] {
            let entry = ProfilerWatch.deltaEntry(key, before: before, after: after)
            check(name, entry.key == expectedKey && "\(entry.value)" == expectedValue
                ? nil : "\(entry.key) = \(entry.value), expected \(expectedKey) = \(expectedValue)")
        }
        print(passed ? "self-check passed" : "self-check failed")
        return passed
    }

    /// Signature rows of in-memory fixture scans whose siblings all display
    /// as U+FFFD: `00 D8` and `00 DC` are unpaired surrogates, as is `FF DB`.
    private static func checkSignature(_ check: (String, String?) -> Void) async {
        let low: [UInt8] = [0x00, 0xD8], high: [UInt8] = [0x00, 0xDC]
        func file(_ raw: [UInt8], _ bytes: UInt64, link: UInt64? = nil) -> TraversalEntry {
            TraversalEntry(record: DiscoveredEntry(
                displayName: "\u{FFFD}",
                comparisonName: raw,
                kind: .regularFile,
                reportedBytes: bytes,
                storageIdentity: link.map { .hardLink(StorageObjectKey(scope: VolumeScopeID(low: 1), object: $0)) }
            ))
        }
        func rows(_ entries: [TraversalEntry]) async -> Result<[String], any Error> {
            do { return .success(try await signatureRows(entries)) } catch { return .failure(error) }
        }
        func columns(_ row: String) -> [String] { row.components(separatedBy: "\t") }

        let colliding = [file(low, 4_096), file(high, 8_192)]
        for (order, entries) in [("in discovery order", colliding), ("discovered reversed", Array(colliding.reversed()))] {
            let name = "display-colliding siblings with different sizes keep distinct raw rows, \(order)"
            switch await rows(entries) {
            case let .success(rows):
                let children = rows.dropFirst().prefix(2).map { columns($0).prefix(4).joined(separator: "\t") }
                let expected = [
                    "./00d8\tdisplay=./\u{FFFD}\tkind=\(NodeKind.regularFile.rawValue)\treported=4096",
                    "./00dc\tdisplay=./\u{FFFD}\tkind=\(NodeKind.regularFile.rawValue)\treported=8192",
                ]
                check(name, children == expected ? nil : "rows \(rows)")
            case let .failure(error):
                check(name, "signature failed: \(error)")
            }
        }

        let name = "a single-node raw-name substitution changes the rows"
        switch (await rows([file(low, 4_096)]), await rows([file([0xFF, 0xDB], 4_096)])) {
        case let (.success(first), .success(second)):
            check(name, ProfilerSignature.digest(first) != ProfilerSignature.digest(second)
                ? nil : "both scans gave \(first)")
        case let (.failure(error), _), let (_, .failure(error)):
            check(name, "signature failed: \(error)")
        }

        let owners = "hard links displayed alike name their owner by raw path"
        switch await rows([file(low, 4_096, link: 7), file(high, 4_096, link: 7)]) {
        case let .success(rows):
            let named = Set(rows.dropFirst().prefix(2).map { columns($0).last ?? "" })
            check(owners, named.count == 1 && (named == ["owner=./00d8"] || named == ["owner=./00dc"])
                ? nil : "rows \(rows)")
        case let .failure(error):
            check(owners, "signature failed: \(error)")
        }

        let duplicate = "siblings sharing a raw name are refused"
        do {
            let rows = try await signatureRows([file([7, 0], 4_096), file([7, 0], 8_192)])
            check(duplicate, "not refused: \(rows)")
        } catch let ProfilerSignatureError.duplicatePath(path) {
            check(duplicate, path == "./0700" ? nil : "refused with path \(path)")
        } catch {
            check(duplicate, "unexpected error: \(error)")
        }
    }

    private struct FixtureError: Error, CustomStringConvertible {
        var description: String
    }

    /// Scans a fixture directory of `entries` and returns its signature rows.
    private static func signatureRows(_ entries: [TraversalEntry]) async throws -> [String] {
        let root = ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(displayName: "fixture", kind: .directory, reportedBytes: 0),
                directory: TraversalDirectory { _, _ in TraversalEnumeration(entries: entries) },
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }
        let service = ScanService()
        let handle = try await service.startScan(ScanRequest(
            root: root,
            progress: ProgressPolicy(emitsChangeNotices: false),
            maximumConcurrentDirectories: 1
        ))
        for await event in handle.events {
            switch event {
            case let .finished(value):
                let summary = try await service.summary(handle.id)
                return try await ProfilerSignature.rows(
                    service: service,
                    scan: handle.id,
                    root: summary.root.id,
                    progress: value.progress
                )
            case .failed, .cancelled:
                throw FixtureError(description: "fixture scan ended with \(event)")
            case .started, .changed, .snapshotInvalidated:
                continue
            }
        }
        throw FixtureError(description: "fixture scan ended without a terminal event")
    }
}
