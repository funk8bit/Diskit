import WinSDK

/// Output for `diskit-windows-mft-inventory`, which writes its result to
/// standard output and its diagnostics to standard error.
public enum NTFSInventoryOutput {
    /// The exit status when the result could not be fully written to standard
    /// output, as for the Windows and Linux CLIs. It replaces the mode's own
    /// status (0 success, 1 failure or, for `--compare-path`, not equivalent),
    /// since the caller did not receive the result that status describes.
    public static let outputFailureExitCode: UInt32 = 4

    /// Writes `result` to standard output and returns `exitCode`, or
    /// `outputFailureExitCode` when it could not be fully written; that failure
    /// is also reported on standard error, in case that stream still works.
    public static func deliver(_ result: String, exitCode: UInt32) -> UInt32 {
        deliver(result, exitCode: exitCode, open: openStandardStream)
    }

    /// Writes all of `value` to a standard handle (`STD_OUTPUT_HANDLE` or
    /// `STD_ERROR_HANDLE`), continuing short writes, and returns success or
    /// the Windows error that stopped it.
    public static func write(
        _ value: String,
        to standardHandle: DWORD
    ) -> Result<Void, NTFSInventoryOutputError> {
        write(value, to: standardHandle, open: openStandardStream)
    }

    /// `deliver` with the standard handles opened by `open`.
    static func deliver(
        _ result: String,
        exitCode: UInt32,
        open: (DWORD) -> Result<NTFSInventoryOutputStream, NTFSInventoryOutputError>
    ) -> UInt32 {
        guard case let .failure(error) = write(result, to: STD_OUTPUT_HANDLE, open: open) else {
            return exitCode
        }
        // Written once: if standard error fails too, nothing is left to report
        // it on, and the status already says the output was lost.
        _ = write(
            "diskit-windows-mft-inventory: cannot write standard output: \(error)\n",
            to: STD_ERROR_HANDLE,
            open: open
        )
        return outputFailureExitCode
    }

    /// `write` with the standard handle opened by `open`. Nothing is opened
    /// for an empty value.
    static func write(
        _ value: String,
        to standardHandle: DWORD,
        open: (DWORD) -> Result<NTFSInventoryOutputStream, NTFSInventoryOutputError>
    ) -> Result<Void, NTFSInventoryOutputError> {
        guard !value.isEmpty else { return .success(()) }
        let stream: NTFSInventoryOutputStream
        switch open(standardHandle) {
        case let .success(opened): stream = opened
        case let .failure(error): return .failure(error)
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
                    return .failure(NTFSInventoryOutputError(code: DWORD(ERROR_WRITE_FAULT)))
                case let .failure(error):
                    return .failure(error)
                }
            }
            return .success(())
        }
    }

    private static func openStandardStream(
        _ standardHandle: DWORD
    ) -> Result<NTFSInventoryOutputStream, NTFSInventoryOutputError> {
        stream(for: GetStdHandle(standardHandle))
    }

    /// The output stream for a standard handle as `GetStdHandle` returns it:
    /// nil when the process has none, `INVALID_HANDLE_VALUE` when it failed.
    static func stream(
        for handle: HANDLE?
    ) -> Result<NTFSInventoryOutputStream, NTFSInventoryOutputError> {
        guard let handle else {
            return .failure(NTFSInventoryOutputError(code: DWORD(ERROR_INVALID_HANDLE)))
        }
        guard handle != INVALID_HANDLE_VALUE else {
            let code = GetLastError()
            return .failure(NTFSInventoryOutputError(
                code: code == 0 ? DWORD(ERROR_INVALID_HANDLE) : code
            ))
        }
        var consoleMode: DWORD = 0
        if GetConsoleMode(handle, &consoleMode) {
            return .success(NTFSInventoryOutputStream(isConsole: true) { bytes in
                guard let baseAddress = bytes.baseAddress else { return .success(0) }
                var written: DWORD = 0
                let units = min(bytes.count / 2, Int(UInt16.max))
                guard WriteConsoleW(handle, baseAddress, DWORD(units), &written, nil) else {
                    return .failure(NTFSInventoryOutputError(code: GetLastError()))
                }
                return .success(Int(written) * 2)
            })
        }
        return .success(NTFSInventoryOutputStream(isConsole: false) { bytes in
            guard let baseAddress = bytes.baseAddress else { return .success(0) }
            var written: DWORD = 0
            let count = min(bytes.count, Int(DWORD.max))
            guard WriteFile(handle, baseAddress, DWORD(count), &written, nil) else {
                return .failure(NTFSInventoryOutputError(code: GetLastError()))
            }
            return .success(Int(written))
        })
    }
}

/// A standard handle opened for output: whether it is a console, which takes
/// UTF-16 text, and one write call with the contract of `WriteFile`: it
/// writes a prefix of the bytes and returns its length, or fails.
struct NTFSInventoryOutputStream {
    let isConsole: Bool
    let write: (UnsafeRawBufferPointer) -> Result<Int, NTFSInventoryOutputError>
}

/// A Windows error met while writing the inventory's output.
public struct NTFSInventoryOutputError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: UInt32

    public var description: String { "Windows error \(code)" }
}
