import DiskitCommandCore
@testable import DiskitScanner
import DiskitWindowsAdapter
import DiskitWindowsCommand
import Foundation
import WinSDK
import XCTest
@testable import DiskitWindowsCommand

final class WindowsScanCommandTests: XCTestCase {
    func testPublicParserAndUsagePreserveSharedPolicies() {
        XCTAssertEqual(
            WindowsScanCommand.parse(arguments: [
                "diskit-windows", "--follow-links", "--cross-mounts", "C:\\root",
            ]),
            .options(WindowsCommandOptions(
                path: "C:\\root",
                linkPolicy: .followWithinRoot,
                mountPolicy: .crossMountedVolumes
            ))
        )
        XCTAssertEqual(
            WindowsScanCommand.usage,
            "Usage: diskit-windows [--follow-links] [--cross-mounts] [--] PATH"
        )
    }

    func testHandlerInstallsOnlyAfterSuccessfulStartAndUninstalls() async throws {
        let controller = RecordingConsoleController()
        let help = await WindowsScanCommand.execute(
            arguments: ["diskit-windows", "--help"],
            cancellationController: controller
        )
        XCTAssertEqual(help.exitCode, 0)
        XCTAssertEqual(controller.counts, Counts(installs: 0, uninstalls: 0))

        let missing = await WindowsScanCommand.execute(
            arguments: ["diskit-windows", missingPath()],
            cancellationController: controller
        )
        XCTAssertEqual(missing.exitCode, 2)
        XCTAssertEqual(controller.counts, Counts(installs: 0, uninstalls: 0))

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("file.bin"))
        let success = await WindowsScanCommand.execute(
            arguments: ["diskit-windows", root.path],
            cancellationController: controller
        )
        XCTAssertEqual(success.exitCode, 0)
        XCTAssertTrue(success.standardOutput.contains("\"status\":\"finished\""))
        XCTAssertEqual(controller.counts, Counts(installs: 1, uninstalls: 1))
    }

    func testFileRootFailsBeforeHandlerInstallation() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.bin")
        try Data([1]).write(to: file)
        let controller = RecordingConsoleController()
        let result = await WindowsScanCommand.execute(
            arguments: ["diskit-windows", file.path],
            cancellationController: controller
        )
        XCTAssertEqual(result.exitCode, 2)
        XCTAssertEqual(result.standardError, "diskit-windows: unsupportedRootKind\n")
        XCTAssertEqual(controller.counts, Counts(installs: 0, uninstalls: 0))
    }

    func testInjectedConsoleCancellationRetainsPartialJSON() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for directoryIndex in 0 ..< 2 {
            let directory = root.appendingPathComponent("d-\(directoryIndex)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data([1]).write(to: directory.appendingPathComponent("f.bin"))
        }
        // The root's enumeration holds until the console cancellation has been
        // carried out, so the scan cannot finish first.
        let gate = TraversalGate()
        let controller = RecordingConsoleController()
        async let scan = WindowsScanCommand.execute(
            arguments: ["diskit-windows", root.path],
            cancellationController: controller,
            rootToken: { gatedRootToken(atPath: $0, gate: gate) }
        )
        let reached = await gate.waitUntilReached()
        let installed = await controller.waitUntilInstalled()
        let cancelled = await controller.cancelInstalled()
        gate.release()
        let result = await scan
        XCTAssertTrue(reached, "traversal never reached the root's enumeration")
        XCTAssertTrue(installed, "the command never installed its cancellation")
        XCTAssertTrue(cancelled)
        XCTAssertEqual(result.exitCode, 130)
        XCTAssertTrue(result.standardOutput.contains("\"status\":\"cancelled\""))
        XCTAssertTrue(result.standardOutput.contains("\"complete\":false"))
        XCTAssertTrue(result.standardOutput.contains("\"cancellationReason\":\"requested\""))
        XCTAssertEqual(controller.counts, Counts(installs: 1, uninstalls: 1))
    }

    func testConsoleCancellationAfterCompletionKeepsTheFinishedResult() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("file.bin"))
        let controller = RecordingConsoleController()
        let result = await WindowsScanCommand.execute(
            arguments: ["diskit-windows", root.path],
            cancellationController: controller
        )
        // The console event arrives after the scan finished: it finds no
        // active scan and the finished report stands.
        let cancelled = await controller.cancelInstalled()
        XCTAssertTrue(cancelled)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.standardOutput.contains("\"status\":\"finished\""))
        XCTAssertTrue(result.standardOutput.contains("\"nodeCount\":2"))
        XCTAssertFalse(result.standardOutput.contains("cancellationReason"))
        XCTAssertEqual(controller.counts, Counts(installs: 1, uninstalls: 1))
    }

    /// The command's output errors use the adapter's Win32 text: the system's
    /// message, or `Windows error N` for a code the system has none for.
    func testOutputErrorTextIsTheAdapterSystemErrorText() {
        let denied = DWORD(ERROR_ACCESS_DENIED)
        XCTAssertFalse(WindowsOutputError(code: denied).text.isEmpty)
        XCTAssertNotEqual(WindowsOutputError(code: denied).text, "Windows error \(denied)")
        XCTAssertEqual(WindowsOutputError(code: denied).text, WindowsSystemError(code: denied).text)
        let unknown = DWORD(0x2000_0001) // customer-defined: no system message
        XCTAssertEqual(WindowsOutputError(code: unknown).text, "Windows error \(unknown)")
    }

    func testUndeliveredStandardOutputGetsTheOutputFailureStatusAndADiagnostic() {
        XCTAssertEqual(WindowsScanCommand.outputFailureExitCode, 4)
        let report = "{\"schemaVersion\":1}\n"
        func diagnostic(_ code: DWORD) -> String {
            "diskit-windows: cannot write standard output: \(WindowsOutputError(code: code).text)\n"
        }

        // The process has no standard output handle.
        let noHandleError = RecordingStream()
        var status = WindowsScanCommand.deliver(WindowsCommandResult(
            exitCode: 0, standardOutput: report
        )) { handle in
            handle == STD_ERROR_HANDLE
                ? .success(noHandleError.stream)
                : .failure(WindowsOutputError(code: DWORD(ERROR_INVALID_HANDLE)))
        }
        XCTAssertEqual(status, 4)
        XCTAssertEqual(noHandleError.text, diagnostic(DWORD(ERROR_INVALID_HANDLE)))

        // The report is cut short when the reader closes the pipe; the scan's
        // own status (here cancelled) does not survive an undelivered report.
        let closedOutput = RecordingStream(
            limit: 5, failingFrom: 2, failure: .failure(WindowsOutputError(code: DWORD(ERROR_NO_DATA)))
        )
        let closedError = RecordingStream()
        status = WindowsScanCommand.deliver(WindowsCommandResult(
            exitCode: 130, standardOutput: report
        )) { handle in
            .success(handle == STD_ERROR_HANDLE ? closedError.stream : closedOutput.stream)
        }
        XCTAssertEqual(status, 4)
        XCTAssertEqual(closedOutput.text, "{\"sch")
        XCTAssertEqual(closedError.text, diagnostic(DWORD(ERROR_NO_DATA)))

        // A write that succeeds without writing anything ends delivery.
        let stalledOutput = RecordingStream(failingFrom: 1)
        let stalledError = RecordingStream()
        status = WindowsScanCommand.deliver(WindowsCommandResult(
            exitCode: 0, standardOutput: "Usage: diskit-windows\n"
        )) { handle in
            .success(handle == STD_ERROR_HANDLE ? stalledError.stream : stalledOutput.stream)
        }
        XCTAssertEqual(status, 4)
        XCTAssertEqual(stalledOutput.calls, 1)
        XCTAssertEqual(stalledError.text, diagnostic(DWORD(ERROR_WRITE_FAULT)))

        // Neither stream works: the status is all that can be reported.
        var opens = 0
        status = WindowsScanCommand.deliver(WindowsCommandResult(
            exitCode: 0, standardOutput: "{}\n"
        )) { _ in
            opens += 1
            return .failure(WindowsOutputError(code: DWORD(ERROR_INVALID_HANDLE)))
        }
        XCTAssertEqual(status, 4)
        XCTAssertEqual(opens, 2, "One open of standard output and one for the diagnostic.")

        // An undelivered error message also changes the status.
        let failingError = RecordingStream(
            failingFrom: 1, failure: .failure(WindowsOutputError(code: DWORD(ERROR_ACCESS_DENIED)))
        )
        status = WindowsScanCommand.deliver(WindowsCommandResult(
            exitCode: 2, standardError: "diskit-windows: missing PATH\n"
        )) { _ in .success(failingError.stream) }
        XCTAssertEqual(status, 4)
    }

    func testDeliveryContinuesShortWritesInEachStreamsEncoding() {
        // A console takes UTF-16, one unit a call here; a pipe takes UTF-8,
        // three bytes a call.
        let report = "{\"path\":\"C:\\\\é-😀\"}\n"
        let message = "diskit-windows: é-😀\n"
        let console = RecordingStream(isConsole: true, limit: 2)
        let pipe = RecordingStream(limit: 3)
        let status = WindowsScanCommand.deliver(WindowsCommandResult(
            exitCode: 130, standardOutput: report, standardError: message
        )) { handle in
            .success(handle == STD_OUTPUT_HANDLE ? console.stream : pipe.stream)
        }
        XCTAssertEqual(status, 130)
        XCTAssertEqual(console.text, report)
        XCTAssertEqual(console.bytes.count, report.utf16.count * 2)
        XCTAssertEqual(pipe.text, message)
        XCTAssertEqual(pipe.bytes.count, message.utf8.count)

        // Nothing is opened for an empty stream.
        var opened: [DWORD] = []
        let output = RecordingStream()
        XCTAssertEqual(WindowsScanCommand.deliver(WindowsCommandResult(
            exitCode: 0, standardOutput: "Usage\n"
        )) { handle in
            opened.append(handle)
            return .success(output.stream)
        }, 0)
        XCTAssertEqual(opened, [STD_OUTPUT_HANDLE])
        XCTAssertEqual(output.text, "Usage\n")
    }

    func testConsoleEventGateCancelsOnFirstCtrlEventAndLetsASecondTerminate() {
        let gate = WindowsConsoleEventGate()
        let counter = LockedCounter()
        XCTAssertTrue(gate.attach { counter.increment() })
        XCTAssertFalse(gate.attach {})
        XCTAssertFalse(gate.handle(DWORD(CTRL_CLOSE_EVENT)))
        XCTAssertTrue(gate.handle(DWORD(CTRL_C_EVENT)))
        // Unhandled: Windows' default handler ends a stuck cancellation.
        XCTAssertFalse(gate.handle(DWORD(CTRL_C_EVENT)))
        XCTAssertFalse(gate.handle(DWORD(CTRL_BREAK_EVENT)))
        XCTAssertEqual(counter.value, 1)
        gate.detach()
        XCTAssertFalse(gate.handle(DWORD(CTRL_C_EVENT)))
        // A new scan starts with a fresh first event.
        XCTAssertTrue(gate.attach { counter.increment() })
        XCTAssertTrue(gate.handle(DWORD(CTRL_BREAK_EVENT)))
        XCTAssertEqual(counter.value, 2)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-windows-command-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func missingPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("diskit-missing-\(UUID().uuidString)").path
    }
}

private struct Counts: Equatable {
    let installs: Int
    let uninstalls: Int
}

private final class RecordingConsoleController:
    WindowsConsoleCancellationControlling,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var installs = 0
    private var uninstalls = 0
    private var installedCancel: (@Sendable () async -> Void)?

    var counts: Counts {
        lock.lock()
        defer { lock.unlock() }
        return Counts(installs: installs, uninstalls: uninstalls)
    }

    func install(
        cancel: @escaping @Sendable () async -> Void
    ) -> ScanCommandCancellationRegistration? {
        lock.lock()
        installs += 1
        installedCancel = cancel
        lock.unlock()
        return ScanCommandCancellationRegistration { [self] in
            lock.lock()
            uninstalls += 1
            lock.unlock()
        }
    }

    /// Whether the command installed its cancellation within `timeout`; false
    /// sooner when the waiting task is cancelled.
    func waitUntilInstalled(timeout: Duration = .seconds(30)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if lock.withLock({ installedCancel != nil }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { installedCancel != nil }
    }

    /// Runs the last installed cancellation to its end, as a console event
    /// would start it; false when none was installed.
    func cancelInstalled() async -> Bool {
        guard let cancel = lock.withLock({ installedCancel }) else { return false }
        await cancel()
        return true
    }
}

/// The native root token, with the root's enumeration held at `gate`: nothing
/// is traversed before the gate opens.
private func gatedRootToken(atPath path: String, gate: TraversalGate) -> ScanRootToken {
    let native = WindowsMetadataAdapter().scanRootToken(atPath: path)
    return ScanRootToken {
        let root = try await native.consume()
        return ResolvedScanRoot(
            record: root.record,
            directory: TraversalDirectory { linkPolicy, mountPolicy in
                gate.hold()
                return try await root.directory.enumerate(
                    linkPolicy: linkPolicy,
                    mountPolicy: mountPolicy
                )
            },
            metric: root.metric,
            mediaClass: root.mediaClass,
            reconciliation: root.reconciliation,
            invalidation: root.invalidation,
            inspection: root.inspection,
            traversalIdentity: root.traversalIdentity
        )
    }
}

/// Holds the first caller of `hold()` until `release()`, for at most `bound`
/// seconds; later callers pass.
private final class TraversalGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var reached = false
    private var released = false
    private let bound: TimeInterval

    init(bound: TimeInterval = 30) {
        self.bound = bound
    }

    func hold() {
        condition.lock()
        defer { condition.unlock() }
        guard !reached else { return }
        reached = true
        let deadline = Date(timeIntervalSinceNow: bound)
        while !released, condition.wait(until: deadline) {}
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    /// Whether a caller reached `hold()` within `timeout`; false sooner when
    /// the waiting task is cancelled.
    func waitUntilReached(timeout: Duration = .seconds(30)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if condition.withLock({ reached }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition.withLock { reached }
    }
}

/// A standard stream for delivery tests: it records what it takes, at most
/// `limit` bytes a call, and from call `failingFrom` on returns `failure`
/// instead (by default, success with nothing written).
private final class RecordingStream {
    private(set) var bytes: [UInt8] = []
    private(set) var calls = 0
    private let isConsole: Bool
    private let limit: Int
    private let failingFrom: Int
    private let failure: Result<Int, WindowsOutputError>

    init(
        isConsole: Bool = false,
        limit: Int = .max,
        failingFrom: Int = .max,
        failure: Result<Int, WindowsOutputError> = .success(0)
    ) {
        self.isConsole = isConsole
        self.limit = limit
        self.failingFrom = failingFrom
        self.failure = failure
    }

    var stream: WindowsOutputStream {
        WindowsOutputStream(isConsole: isConsole) { [self] buffer in
            calls += 1
            guard calls < failingFrom else { return failure }
            let count = min(buffer.count, limit)
            bytes += buffer.prefix(count)
            return .success(count)
        }
    }

    var text: String {
        guard isConsole else { return String(decoding: bytes, as: UTF8.self) }
        let units = stride(from: 0, to: bytes.count - 1, by: 2).map {
            UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8
        }
        return String(decoding: units, as: UTF16.self)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
