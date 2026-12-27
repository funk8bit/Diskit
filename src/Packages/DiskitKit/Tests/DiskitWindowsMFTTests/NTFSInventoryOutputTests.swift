import Testing
import WinSDK
@testable import DiskitWindowsMFT

/// `diskit-windows-mft-inventory` delivers every mode's result through
/// `NTFSInventoryOutput`. A result that does not fully reach standard output
/// must give the output-failure status (4) in place of the mode's own, with
/// a diagnostic on standard error. These drive it through injected standard
/// streams and owned file handles, since redirecting the test process's own
/// handles would disturb the runner.
@Suite("NTFS inventory output")
struct NTFSInventoryOutputTests {
    private static let result = "volume=C:\\\nrecordSlots=12\n"
    private static let diagnosticPrefix =
        "diskit-windows-mft-inventory: cannot write standard output: Windows error "

    @Test func aFailedResultWriteGetsTheOutputFailureStatusAndADiagnostic() {
        let streams = Streams(output: .failing(DWORD(ERROR_ACCESS_DENIED)))
        let status = NTFSInventoryOutput.deliver(Self.result, exitCode: 0, open: streams.open)
        #expect(status == NTFSInventoryOutput.outputFailureExitCode)
        #expect(streams.errorText == Self.diagnosticPrefix + "5\n")
    }

    @Test func aMissingStandardOutputHandleIsAFailure() {
        let errors = Streams.Stream(.accepting)
        let status = NTFSInventoryOutput.deliver(Self.result, exitCode: 0) { standardHandle in
            standardHandle == STD_OUTPUT_HANDLE
                ? NTFSInventoryOutput.stream(for: nil)
                : .success(errors.opened())
        }
        #expect(status == NTFSInventoryOutput.outputFailureExitCode)
        #expect(errors.text == Self.diagnosticPrefix + "\(ERROR_INVALID_HANDLE)\n")
    }

    @Test func anInvalidStandardOutputHandleIsAFailure() {
        let errors = Streams.Stream(.accepting)
        let status = NTFSInventoryOutput.deliver(Self.result, exitCode: 0) { standardHandle in
            standardHandle == STD_OUTPUT_HANDLE
                ? NTFSInventoryOutput.stream(for: INVALID_HANDLE_VALUE)
                : .success(errors.opened())
        }
        #expect(status == NTFSInventoryOutput.outputFailureExitCode)
        #expect(errors.text.hasPrefix(Self.diagnosticPrefix))
    }

    @Test func aPartialThenFailedWriteReturnsTheErrorAfterThePrefix() {
        let direct = Streams(output: .partialThenFailing(5, DWORD(ERROR_NO_DATA)))
        let written = NTFSInventoryOutput.write(Self.result, to: STD_OUTPUT_HANDLE, open: direct.open)
        #expect(failureCode(written) == DWORD(ERROR_NO_DATA))
        #expect(direct.output.bytes == Array(Self.result.utf8.prefix(5)))

        let delivered = Streams(output: .partialThenFailing(5, DWORD(ERROR_NO_DATA)))
        let status = NTFSInventoryOutput.deliver(Self.result, exitCode: 0, open: delivered.open)
        #expect(status == NTFSInventoryOutput.outputFailureExitCode)
        #expect(delivered.errorText == Self.diagnosticPrefix + "\(ERROR_NO_DATA)\n")
    }

    @Test func aWriteOfNothingFailsInsteadOfRetrying() {
        let streams = Streams(output: .writingNothing)
        let written = NTFSInventoryOutput.write(Self.result, to: STD_OUTPUT_HANDLE, open: streams.open)
        #expect(failureCode(written) == DWORD(ERROR_WRITE_FAULT))
        #expect(streams.output.writeCalls == 1)
    }

    @Test func aFailedDiagnosticIsWrittenOnceAndNotReported() {
        let streams = Streams(
            output: .failing(DWORD(ERROR_ACCESS_DENIED)),
            error: .failing(DWORD(ERROR_NO_DATA))
        )
        let status = NTFSInventoryOutput.deliver(Self.result, exitCode: 0, open: streams.open)
        #expect(status == NTFSInventoryOutput.outputFailureExitCode)
        #expect(streams.output.openCalls == 1)
        #expect(streams.error.openCalls == 1)
        #expect(streams.error.writeCalls == 1)
    }

    /// Guard: short writes were already continued before the fix.
    @Test func shortWritesContinueInEachStreamsEncoding() {
        let text = "path=C:\\Größe\\Ünïcode\nequivalent=false\n"
        let file = Streams(output: .shortWrites(1))
        let status = NTFSInventoryOutput.deliver(text, exitCode: 1, open: file.open)
        #expect(status == 1)
        #expect(file.output.bytes == Array(text.utf8))
        #expect(file.error.openCalls == 0)

        let console = Streams(output: .shortWrites(2), console: true)
        let written = NTFSInventoryOutput.write(text, to: STD_OUTPUT_HANDLE, open: console.open)
        #expect(failureCode(written) == nil)
        #expect(console.output.bytes == Array(text.utf16).withUnsafeBytes { Array($0) })
    }

    /// The real `WriteFile` path: a handle without write access, as when
    /// standard output is redirected to a file opened read-only.
    @Test func aReadOnlyHandleFailsWithTheSystemError() throws {
        let handle = try OwnedFile.open(access: DWORD(GENERIC_READ) | DWORD(DELETE))
        defer { CloseHandle(handle) }
        let errors = Streams.Stream(.accepting)
        let status = NTFSInventoryOutput.deliver(Self.result, exitCode: 0) { standardHandle in
            standardHandle == STD_OUTPUT_HANDLE
                ? NTFSInventoryOutput.stream(for: handle)
                : .success(errors.opened())
        }
        #expect(status == NTFSInventoryOutput.outputFailureExitCode)
        #expect(errors.text == Self.diagnosticPrefix + "\(ERROR_ACCESS_DENIED)\n")
    }

    /// Guard: the real `WriteFile` path delivers a whole result.
    @Test func aWritableHandleReceivesTheWholeResult() throws {
        let handle = try OwnedFile.open(
            access: DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE) | DWORD(DELETE)
        )
        defer { CloseHandle(handle) }
        let errors = Streams.Stream(.accepting)
        let status = NTFSInventoryOutput.deliver(Self.result, exitCode: 0) { standardHandle in
            standardHandle == STD_OUTPUT_HANDLE
                ? NTFSInventoryOutput.stream(for: handle)
                : .success(errors.opened())
        }
        #expect(status == 0)
        var size = LARGE_INTEGER()
        #expect(GetFileSizeEx(handle, &size))
        #expect(size.QuadPart == Int64(Self.result.utf8.count))
        #expect(errors.openCalls == 0)
    }

    private func failureCode(_ result: Result<Void, NTFSInventoryOutputError>) -> UInt32? {
        if case let .failure(error) = result { return error.code }
        return nil
    }
}

/// Injected standard streams that record what reaches them.
private final class Streams {
    enum Behavior {
        case accepting
        case failing(DWORD)
        case shortWrites(Int)
        case partialThenFailing(Int, DWORD)
        case writingNothing
    }

    final class Stream {
        let behavior: Behavior
        let isConsole: Bool
        private(set) var bytes: [UInt8] = []
        private(set) var openCalls = 0
        private(set) var writeCalls = 0

        init(_ behavior: Behavior, console: Bool = false) {
            self.behavior = behavior
            self.isConsole = console
        }

        var text: String { String(decoding: bytes, as: UTF8.self) }

        func opened() -> NTFSInventoryOutputStream {
            openCalls += 1
            return NTFSInventoryOutputStream(isConsole: isConsole) { buffer in
                self.writeCalls += 1
                let accepted: Int
                switch self.behavior {
                case .accepting:
                    accepted = buffer.count
                case let .failing(code):
                    return .failure(NTFSInventoryOutputError(code: code))
                case let .shortWrites(size):
                    accepted = min(size, buffer.count)
                case let .partialThenFailing(size, code):
                    guard self.writeCalls == 1 else {
                        return .failure(NTFSInventoryOutputError(code: code))
                    }
                    accepted = min(size, buffer.count)
                case .writingNothing:
                    accepted = 0
                }
                self.bytes += buffer.prefix(accepted)
                return .success(accepted)
            }
        }
    }

    let output: Stream
    let error: Stream

    init(output: Behavior, error: Behavior = .accepting, console: Bool = false) {
        self.output = Stream(output, console: console)
        self.error = Stream(error)
    }

    var errorText: String { error.text }

    func open(
        _ standardHandle: DWORD
    ) -> Result<NTFSInventoryOutputStream, NTFSInventoryOutputError> {
        .success(standardHandle == STD_OUTPUT_HANDLE ? output.opened() : error.opened())
    }
}

/// A new file under the temporary folder, deleted when its handle closes.
private enum OwnedFile {
    struct Failure: Error, CustomStringConvertible {
        let path: String
        let code: DWORD
        var description: String { "create \(path) failed with Win32 error \(code)" }
    }

    static func open(access: DWORD) throws -> HANDLE {
        var buffer = [WCHAR](repeating: 0, count: Int(MAX_PATH) + 2)
        let length = Int(GetTempPathW(DWORD(buffer.count), &buffer))
        precondition(length > 0 && length < buffer.count, "GetTempPathW failed: \(GetLastError())")
        let path = String(decoding: buffer.prefix(length), as: UTF16.self) +
            "Diskit-InventoryOutput-\(String(UInt64.random(in: .min ... .max), radix: 16))"
        let handle = path.withCString(encodedAs: UTF16.self) {
            CreateFileW(
                $0,
                access,
                0,
                nil,
                DWORD(CREATE_NEW),
                DWORD(FILE_ATTRIBUTE_TEMPORARY) | DWORD(FILE_FLAG_DELETE_ON_CLOSE),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            throw Failure(path: path, code: GetLastError())
        }
        return handle
    }
}
