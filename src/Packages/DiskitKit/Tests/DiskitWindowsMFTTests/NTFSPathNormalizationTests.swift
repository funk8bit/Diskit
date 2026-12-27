import Testing
import WinSDK
@testable import DiskitWindowsMFT

/// The MFT entry points (inventory `--semantic-path`, the live-tree
/// comparison and the frontend bridge behind WinUI's `--mft-scan`) walk the
/// MFT by the names `NTFSPathIdentity.normalize` returns, matched byte-exact
/// against stored names. Each case supplies a spelling the MFT does not
/// store and expects the stored names back. Reading the MFT itself needs
/// elevated volume access, so these exercise the shared helper on owned
/// folders.
@Suite("NTFS path normalization", .serialized)
struct NTFSPathNormalizationTests {
    @Test func aCasingAliasResolvesToTheStoredNames() throws {
        let rootName = Fixture.uniqueName("Diskit-Case")
        let root = try Fixture.directory(Fixture.temporaryPath + rootName)
        defer { Fixture.remove(root) }
        let child = try Fixture.directory(root + "\\Mixed Case Child")
        defer { Fixture.remove(child) }

        let stored = try NTFSPathIdentity.normalize(path: child)
        let aliased = try NTFSPathIdentity.normalize(
            path: Fixture.temporaryPath + Fixture.swappedCase(rootName)
                + "\\mIXED cASE cHILD"
        )
        #expect(Array(aliased.path.components.suffix(2)) ==
            Fixture.components(rootName, "Mixed Case Child"))
        #expect(aliased.path == stored.path)
        #expect(aliased.identity == stored.identity)
    }

    @Test(.enabled(if: Fixture.shortNamesAvailable,
                   "the temporary folder's volume creates no 8.3 short names"))
    func anEightDotThreeComponentResolvesToTheLongName() throws {
        let rootName = Fixture.uniqueName("diskit long named root")
        let root = try Fixture.directory(Fixture.temporaryPath + rootName)
        defer { Fixture.remove(root) }
        let child = try Fixture.directory(root + "\\Long Child Folder Name")
        defer { Fixture.remove(child) }
        let short = try #require(Fixture.shortPath(child))
        try #require(
            Fixture.lastComponents(short, 2) != Fixture.lastComponents(child, 2),
            "the volume gave the owned folders no short names"
        )

        let stored = try NTFSPathIdentity.normalize(path: child)
        let viaShort = try NTFSPathIdentity.normalize(path: short)
        #expect(Array(viaShort.path.components.suffix(2)) ==
            Fixture.components(rootName, "Long Child Folder Name"))
        #expect(viaShort.path == stored.path)
        #expect(viaShort.identity == stored.identity)
    }

    // A `String` cannot carry an unpaired surrogate, so the folder is
    // supplied by its 8.3 name and must come back with its raw stored name.
    @Test(.enabled(if: Fixture.shortNamesAvailable,
                   "the temporary folder's volume creates no 8.3 short names"))
    func anUnpairedSurrogateComponentKeepsItsRawName() throws {
        let rootName = Fixture.uniqueName("Diskit-Surrogate")
        let root = try Fixture.directory(Fixture.temporaryPath + rootName)
        defer { Fixture.remove(root) }
        let rawName: [UInt16] = Array("lone ".utf16) + [0xD800] + Array(" surrogate folder".utf16)
        let child = Array((root + "\\").utf16) + rawName
        try Fixture.directory(units: child)
        defer { Fixture.remove(units: child) }
        let short = try #require(Fixture.shortPath(units: child))

        let normalized = try NTFSPathIdentity.normalize(path: short)
        #expect(Array(normalized.path.components.suffix(2)) ==
            [Array(rootName.utf16), rawName])
    }

    // The case-insensitive owned root is supplied as an alias, so the fix
    // must normalize it while keeping the case-sensitive variants apart.
    @Test(.enabled(if: Fixture.caseSensitiveFoldersAvailable,
                   "this host cannot mark a folder case-sensitive"))
    func aCaseSensitiveDirectoryKeepsItsCaseVariantsApart() throws {
        let rootName = Fixture.uniqueName("Diskit-Sensitive")
        let root = try Fixture.directory(Fixture.temporaryPath + rootName)
        defer { Fixture.remove(root) }
        try #require(Fixture.markCaseSensitive(root))
        let upper = try Fixture.directory(root + "\\Variant")
        defer { Fixture.remove(upper) }
        let lower = try Fixture.directory(root + "\\variant")
        defer { Fixture.remove(lower) }

        let alias = Fixture.temporaryPath + Fixture.swappedCase(rootName)
        let viaUpper = try NTFSPathIdentity.normalize(path: alias + "\\Variant")
        let viaLower = try NTFSPathIdentity.normalize(path: alias + "\\variant")
        #expect(Array(viaUpper.path.components.suffix(2)) ==
            Fixture.components(rootName, "Variant"))
        #expect(Array(viaLower.path.components.suffix(2)) ==
            Fixture.components(rootName, "variant"))
        #expect(viaUpper.identity != viaLower.identity)
    }

    // Windows would collapse `..`; the entry points refuse it as before.
    @Test func aDotDotComponentIsRefusedBeforeThePathIsOpened() throws {
        let rootName = Fixture.uniqueName("Diskit-DotDot")
        let root = try Fixture.directory(Fixture.temporaryPath + rootName)
        defer { Fixture.remove(root) }
        #expect(throws: NTFSSemanticIndexError.invalidAbsolutePath) {
            try NTFSPathIdentity.normalize(path: root + "\\..\\" + rootName)
        }
    }
}

/// Owned folders under the process's temporary folder, made and removed
/// with Win32 calls so the supplied spellings reach Windows unchanged.
private enum Fixture {
    struct Failure: Error, CustomStringConvertible {
        let operation: String
        let path: String
        let code: DWORD
        var description: String { "\(operation) \(path) failed with Win32 error \(code)" }
    }

    /// The temporary folder with its trailing separator.
    static let temporaryPath: String = {
        var buffer = [WCHAR](repeating: 0, count: Int(MAX_PATH) + 2)
        let length = Int(GetTempPathW(DWORD(buffer.count), &buffer))
        precondition(length > 0 && length < buffer.count, "GetTempPathW failed: \(GetLastError())")
        return String(decoding: buffer.prefix(length), as: UTF16.self)
    }()

    static func uniqueName(_ prefix: String) -> String {
        "\(prefix)-\(String(UInt64.random(in: .min ... .max), radix: 16))"
    }

    static func directory(_ path: String) throws -> String {
        try directory(units: Array(path.utf16))
        return path
    }

    /// Takes raw UTF-16 units, so a name may hold an unpaired surrogate.
    static func directory(units: [UInt16]) throws {
        guard wide(units, { CreateDirectoryW($0, nil) }) else {
            throw Failure(
                operation: "create folder",
                path: String(decoding: units, as: UTF16.self),
                code: GetLastError()
            )
        }
    }

    static func remove(_ path: String) {
        remove(units: Array(path.utf16))
    }

    static func remove(units: [UInt16]) {
        if !wide(units, { RemoveDirectoryW($0) }) {
            Issue.record(Failure(
                operation: "remove folder",
                path: String(decoding: units, as: UTF16.self),
                code: GetLastError()
            ))
        }
    }

    static func swappedCase(_ name: String) -> String {
        String(decoding: name.utf16.map { unit in
            switch unit {
            case 0x41...0x5A: unit + 0x20
            case 0x61...0x7A: unit - 0x20
            default: unit
            }
        }, as: UTF16.self)
    }

    static func components(_ names: String...) -> [[UInt16]] {
        names.map { Array($0.utf16) }
    }

    static func lastComponents(_ path: String, _ count: Int) -> [Substring] {
        Array(path.split(separator: "\\").suffix(count))
    }

    static func shortPath(_ path: String) -> String? {
        shortPath(units: Array(path.utf16))
    }

    static func shortPath(units: [UInt16]) -> String? {
        var buffer = [WCHAR](repeating: 0, count: 32_768)
        let length = Int(wide(units) { GetShortPathNameW($0, &buffer, DWORD(buffer.count)) })
        guard length != 0, length < buffer.count else { return nil }
        return String(decoding: buffer.prefix(length), as: UTF16.self)
    }

    static let shortNamesAvailable: Bool = {
        let probe = temporaryPath + uniqueName("diskit short name probe")
        guard (try? directory(probe)) != nil else { return false }
        defer { _ = wide(probe) { RemoveDirectoryW($0) } }
        guard let short = shortPath(probe) else { return false }
        return lastComponents(short, 1) != lastComponents(probe, 1)
    }()

    /// Marks an empty owned folder case-sensitive. False when the host
    /// cannot (the filesystem or Windows lacks per-directory case sensitivity).
    static func markCaseSensitive(_ path: String) -> Bool {
        let handle = wide(path) {
            CreateFileW(
                $0,
                DWORD(FILE_WRITE_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else { return false }
        defer { CloseHandle(handle) }
        var info = FILE_CASE_SENSITIVE_INFO(Flags: ULONG(FILE_CS_FLAG_CASE_SENSITIVE_DIR))
        return SetFileInformationByHandle(
            handle, FileCaseSensitiveInfo, &info, DWORD(MemoryLayout.size(ofValue: info))
        )
    }

    static let caseSensitiveFoldersAvailable: Bool = {
        let probe = temporaryPath + uniqueName("diskit-case-probe")
        guard (try? directory(probe)) != nil else { return false }
        defer { _ = wide(probe) { RemoveDirectoryW($0) } }
        return markCaseSensitive(probe)
    }()

    private static func wide<Result>(
        _ path: String,
        _ body: (UnsafePointer<WCHAR>) -> Result
    ) -> Result {
        wide(Array(path.utf16), body)
    }

    private static func wide<Result>(
        _ units: [UInt16],
        _ body: (UnsafePointer<WCHAR>) -> Result
    ) -> Result {
        (units + [0]).withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
