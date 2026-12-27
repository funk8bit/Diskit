@testable import DiskitLinuxCommand
import DiskitScanner
import Foundation
import XCTest

/// The SIGINT action that the interrupt test's child process installs before
/// it scans, and the number of calls of its handler.
nonisolated(unsafe) private var priorInterruptAction = sigaction()
nonisolated(unsafe) private var priorInterruptCalls: Int32 = 0

final class DiskitLinuxCommandTests: XCTestCase {
    func testInterruptGateCancelsOnFirstInterruptAndLetsASecondTerminate() {
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var current: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let cancellations = Count()
        let gate = LinuxInterruptGate { cancellations.increment() }
        XCTAssertTrue(gate.handle(), "The first interrupt requests cancellation.")
        // Unhandled: the second interrupt ends a stuck cancellation.
        XCTAssertFalse(gate.handle())
        XCTAssertFalse(gate.handle())
        XCTAssertEqual(cancellations.current, 1)
    }

    func testParserAcceptsPoliciesAndOptionTerminator() {
        XCTAssertEqual(
            LinuxScanCommand.parse(arguments: [
                "diskit-linux", "--follow-links", "--cross-mounts", "/tmp/root",
            ]),
            .options(LinuxCommandOptions(
                path: "/tmp/root",
                linkPolicy: .followWithinRoot,
                mountPolicy: .crossMountedVolumes
            ))
        )
        XCTAssertEqual(
            LinuxScanCommand.parse(arguments: ["diskit-linux", "--", "-fixture"]),
            .options(LinuxCommandOptions(
                path: "-fixture",
                linkPolicy: .doNotFollow,
                mountPolicy: .stayInRootScope
            ))
        )
    }

    func testParserRejectsUnknownMissingAndExtraArguments() {
        XCTAssertEqual(
            LinuxScanCommand.parse(arguments: ["diskit-linux", "--unknown"]),
            .error("unknown option: --unknown")
        )
        XCTAssertEqual(
            LinuxScanCommand.parse(arguments: ["diskit-linux"]),
            .error("missing PATH")
        )
        XCTAssertEqual(
            LinuxScanCommand.parse(arguments: ["diskit-linux", "a", "b"]),
            .error("expected exactly one PATH")
        )
    }

    func testJSONIsStableEscapedAndCategorySorted() {
        let report = LinuxScanReport(
            path: "/tmp/a\"b\\c\n",
            status: "finished",
            metric: "allocatedBytes",
            nodeCount: 3,
            knownBytes: 4_096,
            complete: false,
            issueCount: 3,
            issues: [
                LinuxIssueReport(category: .mountBoundary, count: 1),
                LinuxIssueReport(category: .permissionDenied, count: 2),
            ]
        )
        XCTAssertEqual(
            report.json,
            "{\"schemaVersion\":1,\"path\":\"/tmp/a\\\"b\\\\c\\n\","
                + "\"status\":\"finished\",\"metric\":\"allocatedBytes\","
                + "\"nodeCount\":3,\"knownBytes\":4096,\"complete\":false,"
                + "\"issueCount\":3,\"issues\":[{\"category\":\"permissionDenied\","
                + "\"count\":2},{\"category\":\"mountBoundary\",\"count\":1}]}"
        )
    }

    func testCommandScansRealFixtureAndReportsStartErrors() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskitLinuxCommandTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        XCTAssertTrue(FileManager.default.createFile(
            atPath: fixture.appendingPathComponent("file.bin").path,
            contents: Data(repeating: 1, count: 4_097)
        ))

        let success = await LinuxScanCommand.execute(
            arguments: ["diskit-linux", fixture.path],
            installSignalHandler: false
        )
        XCTAssertEqual(success.exitCode, 0)
        XCTAssertTrue(success.standardError.isEmpty)
        XCTAssertTrue(success.standardOutput.hasPrefix("{\"schemaVersion\":1,"))
        XCTAssertTrue(success.standardOutput.contains("\"status\":\"finished\""))
        XCTAssertTrue(success.standardOutput.contains("\"nodeCount\":2"))

        let missing = await LinuxScanCommand.execute(
            arguments: ["diskit-linux", fixture.appendingPathComponent("missing").path],
            installSignalHandler: false
        )
        XCTAssertEqual(missing.exitCode, 2)
        XCTAssertTrue(missing.standardOutput.isEmpty)
        XCTAssertEqual(missing.standardError, "diskit-linux: unavailableRoot\n")
    }

    func testUndeliveredStandardOutputGetsTheOutputFailureStatusAndADiagnostic() {
        XCTAssertEqual(LinuxScanCommand.outputFailureExitCode, 4)
        let diagnostic = "diskit-linux: cannot write standard output: No space left on device\n"

        // Nothing can be written, as with a full device.
        var standardError: [UInt8] = []
        var status = LinuxScanCommand.deliver(
            LinuxCommandResult(exitCode: 0, standardOutput: "{\"schemaVersion\":1}\n")
        ) { descriptor, bytes in
            guard descriptor == STDERR_FILENO else { errno = ENOSPC; return -1 }
            standardError += bytes
            return bytes.count
        }
        XCTAssertEqual(status, 4)
        XCTAssertEqual(String(decoding: standardError, as: UTF8.self), diagnostic)

        // The report is cut short after a partial write; the scan's own status
        // (here cancelled) does not survive an undelivered report.
        var standardOutput: [UInt8] = []
        standardError = []
        status = LinuxScanCommand.deliver(
            LinuxCommandResult(exitCode: 130, standardOutput: "{\"schemaVersion\":1}\n")
        ) { descriptor, bytes in
            if descriptor == STDERR_FILENO {
                standardError += bytes
                return bytes.count
            }
            guard standardOutput.isEmpty else { errno = ENOSPC; return -1 }
            standardOutput += bytes.prefix(5)
            return 5
        }
        XCTAssertEqual(status, 4)
        XCTAssertEqual(String(decoding: standardOutput, as: UTF8.self), "{\"sch")
        XCTAssertEqual(String(decoding: standardError, as: UTF8.self), diagnostic)

        // Neither stream works: the status is all that can be reported.
        var calls = 0
        status = LinuxScanCommand.deliver(
            LinuxCommandResult(exitCode: 0, standardOutput: "{}\n")
        ) { _, _ in
            calls += 1
            errno = EBADF
            return -1
        }
        XCTAssertEqual(status, 4)
        XCTAssertEqual(calls, 2, "One attempt on standard output and one for the diagnostic.")

        // An undelivered error message also changes the status.
        status = LinuxScanCommand.deliver(
            LinuxCommandResult(exitCode: 2, standardError: "diskit-linux: missing PATH\n")
        ) { _, _ in
            errno = EIO
            return -1
        }
        XCTAssertEqual(status, 4)
    }

    func testDeliveryContinuesInterruptedAndShortWrites() {
        var streams: [Int32: [UInt8]] = [:]
        var calls = 0
        let status = LinuxScanCommand.deliver(LinuxCommandResult(
            exitCode: 3,
            standardOutput: "{\"status\":\"failed\"}\n",
            standardError: "diskit-linux: note\n"
        )) { descriptor, bytes in
            calls += 1
            // Every other call is interrupted; the rest accept three bytes.
            guard calls.isMultiple(of: 2) else { errno = EINTR; return -1 }
            streams[descriptor, default: []] += bytes.prefix(3)
            return min(3, bytes.count)
        }
        XCTAssertEqual(status, 3, "A fully delivered result keeps its own status.")
        XCTAssertEqual(
            String(decoding: streams[STDOUT_FILENO] ?? [], as: UTF8.self),
            "{\"status\":\"failed\"}\n"
        )
        XCTAssertEqual(
            String(decoding: streams[STDERR_FILENO] ?? [], as: UTF8.self),
            "diskit-linux: note\n"
        )
    }

    private static let interruptChildVariable = "DISKIT_LINUX_COMMAND_INTERRUPT_CHILD"

    /// SIGINT's action is process-wide, so the checks run in a child: this
    /// test binary started again with only this test selected. The child
    /// installs a known handler, scans with real signal registration and
    /// checks that the handler is back afterwards, then does the same around
    /// overlapping registrations. It signals only itself.
    func testScanRestoresThePriorInterruptActionInASubprocess() async throws {
        if let fixture = ProcessInfo.processInfo.environment[Self.interruptChildVariable] {
            Self.installPriorInterruptAction()
            let result = await LinuxScanCommand.execute(arguments: ["diskit-linux", fixture])
            Self.finishInterruptChild(scan: result)
        }

        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskitLinuxCommandTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath()
        child.arguments = [
            "DiskitLinuxCommandTests.DiskitLinuxCommandTests/"
                + "testScanRestoresThePriorInterruptActionInASubprocess",
        ]
        child.environment = ProcessInfo.processInfo.environment
            .merging([Self.interruptChildVariable: fixture.path]) { $1 }
        let output = Pipe()
        child.standardOutput = output
        child.standardError = output
        let exited = expectation(description: "the child exits")
        child.terminationHandler = { _ in exited.fulfill() }
        // Swift's worker threads block SIGINT, and a child may inherit the
        // mask of the thread that starts it. Start this one as a shell would,
        // with SIGINT unblocked.
        var interrupt = sigset_t()
        var mask = sigset_t()
        sigemptyset(&interrupt)
        sigaddset(&interrupt, SIGINT)
        pthread_sigmask(SIG_UNBLOCK, &interrupt, &mask)
        let started = Result { try child.run() }
        pthread_sigmask(SIG_SETMASK, &mask, nil)
        try started.get()
        // The child prints a few lines, far less than a pipe holds, so its
        // output is read after it exits.
        if await XCTWaiter().fulfillment(of: [exited], timeout: 300) != .completed {
            kill(child.processIdentifier, SIGKILL)
            _ = await XCTWaiter().fulfillment(of: [exited], timeout: 60)
            XCTFail("The child did not finish within 300 seconds.")
        }
        let text = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
        )
        XCTAssertEqual(child.terminationReason, .exit, text)
        XCTAssertEqual(child.terminationStatus, 0, text)
        XCTAssertTrue(text.contains("interrupt-child: passed\n"), text)
    }

    /// Child only. The handler's mask and flags are part of the action that
    /// has to come back.
    private static func installPriorInterruptAction() {
        priorInterruptCalls = 0
        priorInterruptAction.__sigaction_handler.sa_handler = { _ in priorInterruptCalls += 1 }
        sigaddset(&priorInterruptAction.sa_mask, SIGUSR1)
        priorInterruptAction.sa_flags = SA_RESTART
        guard sigaction(SIGINT, &priorInterruptAction, nil) == 0 else {
            failInterruptChild("could not install the prior action")
        }
    }

    /// Child only: reports through standard output and the exit status.
    private static func finishInterruptChild(scan: LinuxCommandResult) -> Never {
        guard scan.exitCode == 0 else {
            failInterruptChild("the scan exited \(scan.exitCode): \(scan.standardError)")
        }
        expectPriorInterruptHandler(calls: 1, "after a scan")

        let first = DispatchSemaphore(value: 0)
        let second = DispatchSemaphore(value: 0)
        let earlier = LinuxScanCommand.registerInterruptHandler { first.signal() }
        let later = LinuxScanCommand.registerInterruptHandler { second.signal() }
        earlier.uninstall()
        // One registration is left, so an interrupt still requests its
        // cancellation and does not reach the prior handler.
        kill(getpid(), SIGINT)
        guard second.wait(timeout: .now() + 60) == .success else {
            failInterruptChild("the remaining registration did not receive an interrupt")
        }
        guard first.wait(timeout: .now()) == .timedOut, priorInterruptCalls == 1 else {
            failInterruptChild("an interrupt reached an uninstalled registration or the prior handler")
        }
        later.uninstall()
        expectPriorInterruptHandler(calls: 2, "after overlapping registrations")

        print("interrupt-child: passed")
        exit(0)
    }

    /// Checks that SIGINT has the prior action again, then that an interrupt
    /// runs its handler, making `calls` in all.
    private static func expectPriorInterruptHandler(calls: Int32, _ moment: String) {
        var current = sigaction()
        let handler = { (action: sigaction) in
            unsafeBitCast(action.__sigaction_handler.sa_handler, to: Int.self)
        }
        guard sigaction(SIGINT, nil, &current) == 0,
              handler(current) == handler(priorInterruptAction),
              sigismember(&current.sa_mask, SIGUSR1) == 1,
              current.sa_flags & SA_RESTART != 0
        else {
            failInterruptChild(
                "SIGINT does not have its prior action \(moment): handler \(handler(current)), "
                    + "expected \(handler(priorInterruptAction)); flags \(current.sa_flags)"
            )
        }
        // This thread may have SIGINT blocked, as Swift's worker threads do.
        // Unblocked here, the interrupt runs the handler on this thread
        // before `raise` returns.
        var interrupt = sigset_t()
        var mask = sigset_t()
        sigemptyset(&interrupt)
        sigaddset(&interrupt, SIGINT)
        pthread_sigmask(SIG_UNBLOCK, &interrupt, &mask)
        raise(SIGINT)
        pthread_sigmask(SIG_SETMASK, &mask, nil)
        guard priorInterruptCalls == calls else {
            failInterruptChild("the prior handler did not run \(moment)")
        }
    }

    private static func failInterruptChild(_ message: String) -> Never {
        print("interrupt-child: failed: \(message)")
        exit(1)
    }
}
