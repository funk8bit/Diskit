import DiskitCommandCore
import DiskitLinuxAdapter
import DiskitScanner
import Dispatch
import Foundation
import Glibc

public typealias LinuxCommandOptions = ScanCommandOptions
public typealias LinuxArgumentParseResult = ScanCommandArgumentParseResult
public typealias LinuxCommandResult = ScanCommandResult
public typealias LinuxIssueReport = ScanCommandIssueReport
public typealias LinuxScanReport = ScanCommandReport

public enum LinuxScanCommand {
    public static let usage = "Usage: diskit-linux [--follow-links] [--cross-mounts] [--] PATH"

    /// The exit status when the command's output could not be fully written to
    /// standard output or standard error. It replaces the scan's own status
    /// (0 finished, 2 usage or start error, 3 failed, 130 cancelled), since
    /// the caller did not receive the report that status describes.
    public static let outputFailureExitCode: Int32 = 4

    public static func parse(arguments: [String]) -> LinuxArgumentParseResult {
        ScanCommandCore.parse(arguments: arguments)
    }

    public static func execute(
        arguments: [String],
        installSignalHandler: Bool = true
    ) async -> LinuxCommandResult {
        await ScanCommandCore.execute(
            arguments: arguments,
            executableName: "diskit-linux",
            rootToken: { path in LinuxMetadataAdapter().scanRootToken(atPath: path) },
            installCancellation: installSignalHandler ? installInterruptHandler : nil
        )
    }

    /// Writes the result's streams and returns the process exit status: the
    /// result's own, or `outputFailureExitCode` when either stream could not
    /// be fully written. A standard-output failure is also reported on
    /// standard error, in case that stream still works. `write` has the
    /// contract of write(2), `errno` included.
    public static func deliver(
        _ result: LinuxCommandResult,
        write: (Int32, UnsafeRawBufferPointer) -> Int = { Glibc.write($0, $1.baseAddress, $1.count) }
    ) -> Int32 {
        let outputError = writeAll(result.standardOutput, to: STDOUT_FILENO, write)
        let errorError = writeAll(result.standardError, to: STDERR_FILENO, write)
        if let outputError {
            _ = writeAll(
                "diskit-linux: cannot write standard output: \(String(cString: strerror(outputError)))\n",
                to: STDERR_FILENO,
                write
            )
        }
        return outputError == nil && errorError == nil ? result.exitCode : outputFailureExitCode
    }

    /// Returns nil once all of `value` is written, or the error that stopped
    /// it. Interrupted and short writes are continued.
    private static func writeAll(
        _ value: String,
        to descriptor: Int32,
        _ write: (Int32, UnsafeRawBufferPointer) -> Int
    ) -> Int32? {
        var bytes = Array(value.utf8)[...]
        while !bytes.isEmpty {
            let (written, error) = bytes.withUnsafeBytes { (write(descriptor, $0), errno) }
            if written > 0 {
                bytes = bytes.dropFirst(written)
            } else if written == 0 {
                // No progress and no error: fail instead of retrying forever.
                return EIO
            } else if error != EINTR {
                return error
            }
        }
        return nil
    }

    private static func installInterruptHandler(
        service: ScanService,
        scan: ScanID
    ) -> ScanCommandCancellationRegistration? {
        registerInterruptHandler { Task { await service.cancelScan(scan) } }
    }

    /// Routes SIGINT to `cancel` until the registration is uninstalled, which
    /// must happen exactly once. Registrations may overlap: SIGINT gets back
    /// the action it had before the first one when the last one is uninstalled.
    static func registerInterruptHandler(
        cancel: @escaping @Sendable () -> Void
    ) -> ScanCommandCancellationRegistration {
        let gate = LinuxInterruptGate(cancel: cancel)
        LinuxInterruptAction.shared.hold()
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            // The first interrupt asks the scan to cancel consistently. A second
            // one while that is still pending ends the process as an unhandled
            // interrupt would, so a stuck cancellation can always be forced,
            // as on Windows. The source coalesces signals, so each one
            // it counted passes the gate.
            for _ in 0..<max(1, source.data) where !gate.handle() { terminateByInterrupt() }
        }
        let lifetime = LinuxSignalLifetime(source)
        source.activate()
        return ScanCommandCancellationRegistration { lifetime.cancel() }
    }

    /// Restores SIGINT's default action and delivers it to this thread, which
    /// ends the process with the conventional interrupted status.
    private static func terminateByInterrupt() -> Never {
        signal(SIGINT, SIG_DFL)
        var interrupt = sigset_t()
        sigemptyset(&interrupt)
        sigaddset(&interrupt, SIGINT)
        pthread_sigmask(SIG_UNBLOCK, &interrupt, nil)
        raise(SIGINT)
        _exit(128 + SIGINT)
    }
}

/// Handles only the first interrupt of a scan: it requests cancellation and
/// returns true. Every later one returns false and is left to end the process.
final class LinuxInterruptGate: @unchecked Sendable {
    private let lock = NSLock()
    private let cancel: @Sendable () -> Void
    private var requested = false

    init(cancel: @escaping @Sendable () -> Void) {
        self.cancel = cancel
    }

    func handle() -> Bool {
        lock.lock()
        let first = !requested
        requested = true
        lock.unlock()
        if first { cancel() }
        return first
    }
}

private final class LinuxSignalLifetime: @unchecked Sendable {
    private let source: DispatchSourceSignal
    private let cancelled = DispatchSemaphore(value: 0)

    init(_ source: DispatchSourceSignal) {
        self.source = source
        source.setCancelHandler { [cancelled] in cancelled.signal() }
    }

    /// Waits for the cancel handler, so dispatch has let go of the signal
    /// before this registration's hold on SIGINT's action is released.
    func cancel() {
        source.cancel()
        cancelled.wait()
        LinuxInterruptAction.shared.release()
    }
}

/// SIGINT's action while interrupt registrations exist. The first one saves
/// the action in force and ignores the signal, leaving it to the dispatch
/// sources; the last one to go restores the saved action. The lock serializes
/// overlapping registrations.
private final class LinuxInterruptAction: @unchecked Sendable {
    static let shared = LinuxInterruptAction()
    private let lock = NSLock()
    private var holders = 0
    private var saved = sigaction()
    /// The action in force while registered. Dispatch replaces the ignored
    /// action with a handler of its own for the process's first SIGINT source
    /// and leaves it in place afterwards. In case it does not install it
    /// again, what is found on restoring is kept for the next registration.
    private var registered = sigaction()

    init() {
        registered.__sigaction_handler.sa_handler = SIG_IGN
    }

    // sigaction fails only for an invalid signal or address, so a failure
    // here is a programming error.
    func hold() {
        lock.lock()
        defer { lock.unlock() }
        if holders == 0 {
            let status = sigaction(SIGINT, &registered, &saved)
            precondition(status == 0, "sigaction(SIGINT) failed")
        }
        holders += 1
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        holders -= 1
        if holders == 0 {
            let status = sigaction(SIGINT, &saved, &registered)
            precondition(status == 0, "sigaction(SIGINT) failed")
        }
    }
}
