import DiskitCommandCore
import DiskitScanner
import DiskitWindowsAdapter
import Foundation
import WinSDK

public typealias WindowsCommandOptions = ScanCommandOptions
public typealias WindowsArgumentParseResult = ScanCommandArgumentParseResult
public typealias WindowsCommandResult = ScanCommandResult
public typealias WindowsIssueReport = ScanCommandIssueReport
public typealias WindowsScanReport = ScanCommandReport

public enum WindowsScanCommand {
    public static let usage = "Usage: diskit-windows [--follow-links] [--cross-mounts] [--] PATH"

    /// The exit status when the command's output could not be fully written to
    /// standard output or standard error, as for the Linux CLI. It replaces
    /// the scan's own status (0 finished, 2 usage or start error, 3 failed,
    /// 130 cancelled), since the caller did not receive the report that status
    /// describes.
    public static let outputFailureExitCode: Int32 = 4

    public static func parse(arguments: [String]) -> WindowsArgumentParseResult {
        ScanCommandCore.parse(arguments: arguments)
    }

    public static func execute(
        arguments: [String],
        installConsoleHandler: Bool = true
    ) async -> WindowsCommandResult {
        await execute(
            arguments: arguments,
            cancellationController: installConsoleHandler
                ? NativeWindowsConsoleCancellationController.shared
                : nil
        )
    }

    static func execute(
        arguments: [String],
        cancellationController: (any WindowsConsoleCancellationControlling)?,
        rootToken: @escaping @Sendable (String) -> ScanRootToken = { path in
            WindowsMetadataAdapter().scanRootToken(atPath: path)
        }
    ) async -> WindowsCommandResult {
        let installer: (@Sendable (
            ScanService, ScanID
        ) -> ScanCommandCancellationRegistration?)?
        if let cancellationController {
            installer = { service, scan in
                cancellationController.install { await service.cancelScan(scan) }
            }
        } else {
            installer = nil
        }
        return await ScanCommandCore.execute(
            arguments: arguments,
            executableName: "diskit-windows",
            rootToken: rootToken,
            installCancellation: installer
        )
    }

    /// Writes the result's streams to the process's standard handles and
    /// returns the process exit status: the result's own, or
    /// `outputFailureExitCode` when either stream could not be fully written.
    /// A standard-output failure is also reported on standard error, in case
    /// that stream still works.
    public static func deliver(_ result: WindowsCommandResult) -> Int32 {
        deliver(result, open: openStandardStream)
    }

    /// `deliver` with the standard handles opened by `open`, which takes
    /// `STD_OUTPUT_HANDLE` or `STD_ERROR_HANDLE`.
    static func deliver(
        _ result: WindowsCommandResult,
        open: (DWORD) -> Result<WindowsOutputStream, WindowsOutputError>
    ) -> Int32 {
        let outputError = writeAll(result.standardOutput, to: STD_OUTPUT_HANDLE, open)
        let errorError = writeAll(result.standardError, to: STD_ERROR_HANDLE, open)
        if let outputError {
            _ = writeAll(
                "diskit-windows: cannot write standard output: \(outputError.text)\n",
                to: STD_ERROR_HANDLE,
                open
            )
        }
        return outputError == nil && errorError == nil ? result.exitCode : outputFailureExitCode
    }

    /// Returns nil once all of `value` is written, or the error that stopped
    /// it. Short writes are continued; nothing is opened for an empty value.
    private static func writeAll(
        _ value: String,
        to standardHandle: DWORD,
        _ open: (DWORD) -> Result<WindowsOutputStream, WindowsOutputError>
    ) -> WindowsOutputError? {
        guard !value.isEmpty else { return nil }
        let stream: WindowsOutputStream
        switch open(standardHandle) {
        case let .success(opened): stream = opened
        case let .failure(error): return error
        }
        // A console takes UTF-16 text; files and pipes get UTF-8.
        let bytes = stream.isConsole
            ? Array(value.utf16).withUnsafeBytes { Array($0) }
            : Array(value.utf8)
        return bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                switch stream.write(UnsafeRawBufferPointer(rebasing: buffer[offset...])) {
                case let .success(written) where written > 0:
                    offset += min(written, buffer.count - offset)
                case .success:
                    // No progress and no error: fail instead of retrying forever.
                    return WindowsOutputError(code: DWORD(ERROR_WRITE_FAULT))
                case let .failure(error):
                    return error
                }
            }
            return nil
        }
    }

    private static func openStandardStream(
        _ standardHandle: DWORD
    ) -> Result<WindowsOutputStream, WindowsOutputError> {
        guard let handle = GetStdHandle(standardHandle) else {
            // The process has no such handle.
            return .failure(WindowsOutputError(code: DWORD(ERROR_INVALID_HANDLE)))
        }
        guard handle != INVALID_HANDLE_VALUE else { return .failure(.last()) }
        var consoleMode: DWORD = 0
        if GetConsoleMode(handle, &consoleMode) {
            return .success(WindowsOutputStream(isConsole: true) { bytes in
                guard let baseAddress = bytes.baseAddress else { return .success(0) }
                var written: DWORD = 0
                let units = min(bytes.count / 2, Int(UInt16.max))
                guard WriteConsoleW(handle, baseAddress, DWORD(units), &written, nil) else {
                    return .failure(.last())
                }
                return .success(Int(written) * 2)
            })
        }
        return .success(WindowsOutputStream(isConsole: false) { bytes in
            guard let baseAddress = bytes.baseAddress else { return .success(0) }
            var written: DWORD = 0
            let count = min(bytes.count, Int(DWORD.max))
            guard WriteFile(handle, baseAddress, DWORD(count), &written, nil) else {
                return .failure(.last())
            }
            return .success(Int(written))
        })
    }
}

/// A standard handle opened for output: whether it is a console, which takes
/// UTF-16 text, and one write call with the contract of `WriteFile`: it
/// writes a prefix of the bytes and returns its length, or fails.
struct WindowsOutputStream {
    let isConsole: Bool
    let write: (UnsafeRawBufferPointer) -> Result<Int, WindowsOutputError>
}

/// A Win32 error met while writing output.
struct WindowsOutputError: Error, Equatable {
    let code: DWORD

    static func last() -> Self { Self(code: GetLastError()) }

    /// The system's text for the error, in the user's language.
    var text: String { WindowsSystemError(code: code).text }
}

protocol WindowsConsoleCancellationControlling: Sendable {
    /// `cancel` returns once the scan's cancellation has been requested.
    func install(
        cancel: @escaping @Sendable () async -> Void
    ) -> ScanCommandCancellationRegistration?
}

final class WindowsConsoleEventGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (@Sendable () -> Void)?
    private var requested = false

    func attach(_ cancellation: @escaping @Sendable () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard self.cancellation == nil else { return false }
        self.cancellation = cancellation
        requested = false
        return true
    }

    func detach() {
        lock.lock()
        cancellation = nil
        requested = false
        lock.unlock()
    }

    func handle(_ controlType: DWORD) -> Bool {
        guard controlType == DWORD(CTRL_C_EVENT) || controlType == DWORD(CTRL_BREAK_EVENT) else {
            return false
        }
        // The first event asks the scan to cancel consistently. A second one
        // while that is still pending is not handled, so Windows' default
        // handler ends the process: a stuck cancellation can always be forced.
        lock.lock()
        let callback = cancellation
        let shouldRequest = callback != nil && !requested
        if shouldRequest { requested = true }
        lock.unlock()
        if shouldRequest { callback?() }
        return shouldRequest
    }
}

private let nativeConsoleEventGate = WindowsConsoleEventGate()

private func diskitWindowsConsoleHandler(_ controlType: DWORD) -> WindowsBool {
    WindowsBool(nativeConsoleEventGate.handle(controlType))
}

private final class NativeWindowsConsoleCancellationController:
    WindowsConsoleCancellationControlling,
    @unchecked Sendable
{
    static let shared = NativeWindowsConsoleCancellationController()

    private init() {}

    func install(
        cancel: @escaping @Sendable () async -> Void
    ) -> ScanCommandCancellationRegistration? {
        guard nativeConsoleEventGate.attach({ Task { await cancel() } }) else { return nil }
        guard SetConsoleCtrlHandler(diskitWindowsConsoleHandler, true) else {
            nativeConsoleEventGate.detach()
            return nil
        }
        let lifetime = NativeConsoleHandlerLifetime()
        return ScanCommandCancellationRegistration { lifetime.uninstall() }
    }
}

private final class NativeConsoleHandlerLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var installed = true

    func uninstall() {
        lock.lock()
        guard installed else {
            lock.unlock()
            return
        }
        installed = false
        _ = SetConsoleCtrlHandler(diskitWindowsConsoleHandler, false)
        nativeConsoleEventGate.detach()
        lock.unlock()
    }

    deinit { uninstall() }
}
