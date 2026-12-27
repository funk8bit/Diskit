import DiskitScanner
import WinSDK

enum WindowsFileSystemKind: Equatable, Sendable {
    case ntfs
    case exFAT
    case fat32
    /// A folder on an SMB share, through a mapped drive or a UNC path: read
    /// with the FAT-family queries every server answers, and measured by the
    /// sizes the server reports.
    case network
}

enum WindowsVolumeCapability {
    static func fileSystemKind(
        name: String,
        driveType: UINT
    ) -> WindowsFileSystemKind? {
        guard driveType == UINT(DRIVE_FIXED) ||
              driveType == UINT(DRIVE_REMOVABLE) else {
            return nil
        }
        switch name.uppercased() {
        case "NTFS": return .ntfs
        case "EXFAT": return .exFAT
        case "FAT32": return .fat32
        default: return nil
        }
    }

    /// The kind a scan root on this volume reads as: an SMB share (a remote
    /// drive type, whatever filesystem the server names), or a supported
    /// local volume; nil for anything else.
    static func scanRootKind(
        name: String,
        driveType: UINT
    ) -> WindowsFileSystemKind? {
        driveType == UINT(DRIVE_REMOTE) ? .network : fileSystemKind(name: name, driveType: driveType)
    }

    /// Win32 errors that report a share's connection lost or unreachable,
    /// rather than one item's failure. A network scan stops reading once it
    /// meets one.
    static func isNetworkLoss(code: Int32) -> Bool {
        switch DWORD(bitPattern: code) {
        case DWORD(ERROR_REM_NOT_LIST),
             DWORD(ERROR_BAD_NETPATH),
             DWORD(ERROR_NETWORK_BUSY),
             DWORD(ERROR_DEV_NOT_EXIST),
             DWORD(ERROR_BAD_NET_RESP),
             DWORD(ERROR_UNEXP_NET_ERR),
             DWORD(ERROR_NETNAME_DELETED),
             DWORD(ERROR_BAD_NET_NAME),
             DWORD(ERROR_SEM_TIMEOUT),
             DWORD(ERROR_VC_DISCONNECTED),
             DWORD(ERROR_DEVICE_NOT_CONNECTED),
             DWORD(ERROR_CONNECTION_UNAVAIL),
             DWORD(ERROR_NO_NET_OR_BAD_PATH),
             DWORD(ERROR_NO_NETWORK),
             DWORD(ERROR_CONNECTION_REFUSED),
             DWORD(ERROR_NETWORK_UNREACHABLE),
             DWORD(ERROR_HOST_UNREACHABLE),
             DWORD(ERROR_CONNECTION_ABORTED),
             DWORD(ERROR_NOT_CONNECTED):
            true
        default:
            false
        }
    }

    static func isRemovalOrMediaLoss(code: Int32) -> Bool {
        switch DWORD(bitPattern: code) {
        case DWORD(ERROR_NOT_READY),
             DWORD(ERROR_DEV_NOT_EXIST),
             DWORD(ERROR_NO_SUCH_DEVICE),
             DWORD(ERROR_MEDIA_CHANGED),
             DWORD(ERROR_NO_MEDIA_IN_DRIVE),
             DWORD(ERROR_DEVICE_NOT_CONNECTED),
             DWORD(ERROR_DEVICE_REMOVED):
            true
        default:
            false
        }
    }

    static func mediaClass(
        seekPenaltyDescriptor bytes: [UInt8],
        bytesReturned: Int
    ) -> ScanMediaClass {
        let minimumDescriptorSize = 9
        guard bytesReturned >= minimumDescriptorSize,
              bytesReturned <= bytes.count
        else {
            return .localUnknown
        }
        let version = Int(readUInt32(bytes, 0))
        let size = Int(readUInt32(bytes, 4))
        guard version >= minimumDescriptorSize,
              size >= minimumDescriptorSize,
              size <= bytesReturned
        else {
            return .localUnknown
        }
        return bytes[8] == 0 ? .localSolidState : .localUnknown
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) |
        (UInt32(bytes[offset + 1]) << 8) |
        (UInt32(bytes[offset + 2]) << 16) |
        (UInt32(bytes[offset + 3]) << 24)
    }
}

public enum WindowsAdapterInvariant: Error, Equatable, Sendable {
    case truncatedRecord
    case misalignedRecord
    case invalidNextOffset
    case invalidNameLength
    case invalidNameComponent
    case invalidFileIdentity
    case invalidPipelineOrder
    case negativeSize
    case arithmeticOverflow
}

public struct WindowsRawComponent: Hashable, Sendable {
    /// A listed name's bytes share its listing's buffer, so listing makes
    /// no array per name.
    private var bytes: ArraySlice<UInt8>

    /// Made on each read, unless the name holds a whole array of its own.
    public var utf16LE: [UInt8] { Array(bytes) }

    public init(utf16LE: [UInt8]) throws {
        try self.init(validating: utf16LE[...])
    }

    init(validating utf16LE: ArraySlice<UInt8>) throws {
        guard utf16LE.count.isMultiple(of: 2) else {
            throw WindowsAdapterInvariant.invalidNameLength
        }
        let count = utf16LE.count / 2
        guard count > 0 else { throw WindowsAdapterInvariant.invalidNameComponent }
        var dots = 0
        for offset in stride(from: utf16LE.startIndex, to: utf16LE.endIndex, by: 2) {
            let unit = UInt16(utf16LE[offset]) | (UInt16(utf16LE[offset + 1]) << 8)
            guard unit != 0, unit != 0x002f, unit != 0x005c else {
                throw WindowsAdapterInvariant.invalidNameComponent
            }
            if unit == 0x002e { dots += 1 }
        }
        guard !(count <= 2 && dots == count) else {
            throw WindowsAdapterInvariant.invalidNameComponent
        }
        bytes = utf16LE
    }

    /// A name already validated, whose bytes are a copy in its folder's
    /// packed names, so the folder's next listing call can reuse the listing
    /// buffer; empty until the folder's names are all copied.
    init(copied bytes: ArraySlice<UInt8>) { self.bytes = bytes }

    /// The name's byte count.
    var byteCount: Int { bytes.count }

    /// The name in storage of its own, for a name kept past its listing,
    /// which then holds none of the listing's buffer.
    var detached: WindowsRawComponent {
        var copy = self
        copy.bytes = ArraySlice(Array(bytes))
        return copy
    }

    public var displayName: String {
        withUTF16Units { String(decoding: $0, as: UTF16.self) }
    }

    /// The name as a component of a plain Win32 path, or nil when Win32 path
    /// parsing would not reach this exact item: an unpaired surrogate (the
    /// display form replaces it), a trailing dot or space (stripped), a
    /// reserved device name such as `CON` or `com1.txt`, or a character Win32
    /// parsing treats specially. Shell inspection of such an item is refused
    /// rather than risk acting on a different one.
    public var win32PathComponent: String? {
        let name = displayName
        let special = Set("<>:\"|?*".unicodeScalars)
        guard Array(name.utf16) == withUTF16Units({ Array($0) }),
              let last = name.unicodeScalars.last,
              last != ".", last != " ",
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || special.contains($0) })
        else { return nil }
        var stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)[0]
        while stem.last == " " { stem.removeLast() }
        let device = stem.uppercased()
        if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(device) { return nil }
        if device.count == 4, device.hasPrefix("COM") || device.hasPrefix("LPT"),
           let digit = device.unicodeScalars.last,
           "123456789\u{B9}\u{B2}\u{B3}".unicodeScalars.contains(digit) {
            return nil
        }
        return name
    }

    /// The name as UTF-16 code units, read in place. Windows targets are
    /// little-endian, so UTF-16LE bytes are already native code units.
    func withUTF16Units<Result>(
        _ body: (UnsafeBufferPointer<UInt16>) throws -> Result
    ) rethrows -> Result {
        try bytes.withUnsafeBytes { bytes in
            try bytes.withMemoryRebound(to: UInt16.self, body)
        }
    }
}

public struct WindowsFileIdentity: Hashable, Sendable {
    public let volumeSerialNumber: UInt64
    public let fileIDHigh: UInt64
    public let fileIDLow: UInt64

    public init(volumeSerialNumber: UInt64, fileIDHigh: UInt64, fileIDLow: UInt64) {
        self.volumeSerialNumber = volumeSerialNumber
        self.fileIDHigh = fileIDHigh
        self.fileIDLow = fileIDLow
    }

    static func ntfs(
        volumeSerialNumber: UInt64,
        identifier: [UInt8]
    ) throws -> WindowsFileIdentity {
        try identifier.withUnsafeBytes {
            try ntfs(volumeSerialNumber: volumeSerialNumber, identifierBytes: $0)
        }
    }

    static func ntfs(
        volumeSerialNumber: UInt64,
        identifierBytes identifier: UnsafeRawBufferPointer
    ) throws -> WindowsFileIdentity {
        guard identifier.count == 16 else {
            throw WindowsAdapterInvariant.invalidFileIdentity
        }
        return WindowsFileIdentity(
            volumeSerialNumber: volumeSerialNumber,
            fileIDHigh: UInt64(littleEndian: identifier.loadUnaligned(
                fromByteOffset: 8, as: UInt64.self
            )),
            fileIDLow: UInt64(littleEndian: identifier.loadUnaligned(
                fromByteOffset: 0, as: UInt64.self
            ))
        )
    }

    static func legacy(
        volumeSerialNumber: UInt32,
        fileIndexHigh: UInt32,
        fileIndexLow: UInt32
    ) -> WindowsFileIdentity {
        WindowsFileIdentity(
            volumeSerialNumber: UInt64(volumeSerialNumber),
            fileIDHigh: 0,
            fileIDLow: UInt64(fileIndexHigh) << 32 | UInt64(fileIndexLow)
        )
    }

    /// False for the all-zero file ID a server reports when it keeps none;
    /// such an identity names no particular object.
    var hasFileID: Bool { fileIDHigh != 0 || fileIDLow != 0 }

    public var storageKey: StorageObjectKey {
        StorageObjectKey(
            scope: VolumeScopeID(high: volumeSerialNumber, low: fileIDHigh),
            object: fileIDLow
        )
    }

    public var inspectionIdentity: AdapterInspectionIdentity {
        AdapterInspectionIdentity(high: fileIDHigh, low: fileIDLow)
    }
}

public struct WindowsDirectoryRecord: Hashable, Sendable {
    public internal(set) var name: WindowsRawComponent
    public let attributes: UInt32
    public let reparseTag: UInt32
    public let logicalSize: UInt64
    public let allocationSize: UInt64
    public let fileIDHigh: UInt64
    public let fileIDLow: UInt64
}

public enum WindowsReparseKind: Hashable, Sendable {
    case ordinary
    case symbolicLink
    case junction
    case volumeMount
    case cloudOrHSM
    case unsupportedNameSurrogate
    case metadataOnly
}

public enum WindowsEntryClassifier {
    /// Tags whose data is held elsewhere even without a recall or offline
    /// attribute: HSM, HSM2, single-instance storage, data deduplication and
    /// Azure File Sync. Such an entry follows the placeholder rule.
    /// `NTFSSemanticIndexer` keeps the same list.
    static let heldElsewhereTags: Set<UInt32> = [
        0xc000_0004, 0x8000_0006, 0x8000_0007, 0x8000_0013, 0x8000_001e,
    ]

    public static func reparseKind(
        attributes: UInt32,
        tag: UInt32,
        isTrueVolumeMount: Bool = false
    ) -> WindowsReparseKind {
        let reparseAttribute: UInt32 = 0x0000_0400
        let recallOrOffline: UInt32 = 0x0000_1000 | 0x0004_0000 | 0x0040_0000
        guard attributes & reparseAttribute != 0 else {
            // Cloud Files can list a placeholder without its reparse attribute
            // (OneDrive to an unelevated scan); recall or offline
            // still marks it.
            return attributes & recallOrOffline != 0 ? .cloudOrHSM : .ordinary
        }
        if tag == 0xa000_000c { return .symbolicLink }
        if tag == 0xa000_0003 { return isTrueVolumeMount ? .volumeMount : .junction }
        if attributes & recallOrOffline != 0 || heldElsewhereTags.contains(tag) { return .cloudOrHSM }
        if tag & 0x2000_0000 != 0 { return .unsupportedNameSurrogate }
        return .metadataOnly
    }

    public static func permitsMetadataOpen(_ kind: WindowsReparseKind) -> Bool {
        kind != .cloudOrHSM
    }

    /// A cloud or HSM placeholder is never opened, so nothing is recalled. It is
    /// not a scan issue: a file counts the allocation its listing
    /// reports, which is what it holds locally. A folder is not listed, for the
    /// same reason, so its contents stay unknown.
    public static func placeholder(
        isDirectory: Bool,
        listedAllocation: UInt64
    ) -> (allocation: UInt64?, issues: [EntryIssue]) {
        isDirectory ? (nil, [.materializationRequired]) : (listedAllocation, [])
    }
}

public enum WindowsIdentityValidator {
    public static func accepts(
        enumerated: WindowsFileIdentity,
        opened: WindowsFileIdentity,
        enumeratedDirectory: Bool,
        openedDirectory: Bool,
        deletePending: Bool
    ) -> Bool {
        enumerated == opened && enumeratedDirectory == openedDirectory && !deletePending
    }
}

enum WindowsStorageIdentityPolicy {
    static func requiresStableIdentity(
        enumeratedDirectory: Bool,
        linkCount: UInt32
    ) -> Bool {
        enumeratedDirectory || linkCount > 1
    }
}

/// The attributes and reparse tag of the object open as a handle. Windows'
/// exFAT driver rejects `FileAttributeTagInfo` as an invalid parameter on
/// every item; a FAT-family volume holds no reparse points, so
/// there the attributes come from `FileBasicInfo`, with no tag.
enum WindowsAttributeTag {
    /// Nil, with the last error set, when neither query reads the object.
    static func query(_ handle: HANDLE) -> FILE_ATTRIBUTE_TAG_INFO? {
        var tag = FILE_ATTRIBUTE_TAG_INFO()
        if GetFileInformationByHandleEx(
            handle, FileAttributeTagInfo, &tag, DWORD(MemoryLayout.size(ofValue: tag))
        ) { return tag }
        guard GetLastError() == DWORD(ERROR_INVALID_PARAMETER) else { return nil }
        var basic = FILE_BASIC_INFO()
        guard GetFileInformationByHandleEx(
            handle, FileBasicInfo, &basic, DWORD(MemoryLayout.size(ofValue: basic))
        ) else { return nil }
        // A reparse point needs its tag; without one the fallback cannot stand.
        guard basic.FileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0 else {
            SetLastError(DWORD(ERROR_INVALID_PARAMETER))
            return nil
        }
        return FILE_ATTRIBUTE_TAG_INFO(FileAttributes: basic.FileAttributes, ReparseTag: 0)
    }
}

enum WindowsMetadataPipelineOrder {
    /// The lanes' values in index order. Each lane holds rising indices,
    /// taken from a shared position, and lanes arrive in any
    /// order, so each next index heads one lane; the search starts at the
    /// lane that held the last. Every index must be in its place and the
    /// batches must hold exactly `expectedCount` values, so none is missing
    /// or repeated.
    static func restore<Value>(
        batches: [[(index: Int, value: Value)]],
        expectedCount: Int
    ) throws -> [Value] {
        let width = batches.count
        guard expectedCount >= 0,
              batches.reduce(0, { $0 + $1.count }) == expectedCount else {
            throw WindowsAdapterInvariant.invalidPipelineOrder
        }
        return try withUnsafeTemporaryAllocation(of: Int.self, capacity: width) { rows in
            // Each lane's next row.
            rows.initialize(repeating: 0)
            var ordered: [Value] = []
            ordered.reserveCapacity(expectedCount)
            var lane = 0
            for index in 0 ..< expectedCount {
                var found = false
                for offset in 0 ..< width {
                    let candidate = (lane + offset) % width
                    let row = rows[candidate]
                    guard row < batches[candidate].count, batches[candidate][row].index == index else {
                        continue
                    }
                    ordered.append(batches[candidate][row].value)
                    rows[candidate] = row + 1
                    lane = candidate
                    found = true
                    break
                }
                guard found else { throw WindowsAdapterInvariant.invalidPipelineOrder }
            }
            return ordered
        }
    }
}

public enum WindowsErrorMapper {
    /// A Win32 error as the adapter records it. Filter drivers (AV, EDR, sync)
    /// can fail a file with a customer NTSTATUS such as 0xE0000001, which
    /// `RtlNtStatusToDosError` passes through unchanged; a value conversion
    /// would trap, so the bits are kept instead.
    public static func code(_ error: DWORD) -> Int32 {
        Int32(bitPattern: error)
    }

    public static func entryIssue(code: Int32) -> EntryIssue {
        if WindowsVolumeCapability.isRemovalOrMediaLoss(code: code) {
            return .vanishedOrReplaced
        }
        return switch code {
        case 5, 1314: .permissionDenied
        case 2, 3, 303, 1168: .vanishedOrReplaced
        case 1, 50, 120: .unsupportedMetadata
        default: .recoverableIO(code: code)
        }
    }
}

public struct WindowsCanonicalPath: Hashable, Sendable {
    public let volume: [UInt16]
    public let components: [[UInt16]]

    public init(utf16: [UInt16]) throws {
        let prefix: [UInt16] = [0x005c, 0x005c, 0x003f, 0x005c]
        guard utf16.starts(with: prefix) else {
            throw WindowsAdapterInvariant.invalidNameComponent
        }
        guard let separator = utf16[prefix.count...].firstIndex(of: 0x005c) else {
            throw WindowsAdapterInvariant.invalidNameComponent
        }
        var volumeEnd = separator
        guard volumeEnd > prefix.count else { throw WindowsAdapterInvariant.invalidNameComponent }
        if utf16[prefix.count ..< separator].map(Self.asciiLowercased) == Array("unc".utf16) {
            // A share, `\\?\UNC\server\share\…`: the server and share name
            // the volume, so the share's root is its volume root.
            let server = separator + 1
            guard let serverEnd = utf16[server...].firstIndex(of: 0x005c), serverEnd > server else {
                throw WindowsAdapterInvariant.invalidNameComponent
            }
            volumeEnd = utf16[(serverEnd + 1)...].firstIndex(of: 0x005c) ?? utf16.endIndex
            guard volumeEnd > serverEnd + 1 else { throw WindowsAdapterInvariant.invalidNameComponent }
        }
        volume = utf16[prefix.count ..< volumeEnd].map(Self.asciiLowercased)
        var parsed: [[UInt16]] = []
        var current: [UInt16] = []
        for unit in utf16.dropFirst(volumeEnd + 1) {
            if unit == 0x005c {
                if !current.isEmpty { parsed.append(current); current.removeAll(keepingCapacity: true) }
            } else {
                current.append(unit)
            }
        }
        if !current.isEmpty { parsed.append(current) }
        components = parsed
    }

    public func contains(_ target: WindowsCanonicalPath) -> Bool {
        guard volume == target.volume, components.count <= target.components.count else {
            return false
        }
        return components.indices.allSatisfy { components[$0] == target.components[$0] }
    }

    public var isVolumeRoot: Bool { components.isEmpty }

    private static func asciiLowercased(_ unit: UInt16) -> UInt16 {
        unit >= 0x0041 && unit <= 0x005a ? unit + 0x20 : unit
    }
}

/// Decides from a link's reparse data, before anything opens through it,
/// whether following it stays on this machine's local storage.
/// The adapter applies it to every link a follow meets, one hop at a time,
/// and checks a drive letter's volume before opening anything on it.
public enum WindowsReparseTarget {
    private static let symbolicLinkTag: UInt32 = 0xA000_000C
    private static let mountPointTag: UInt32 = 0xA000_0003
    private static let relativeFlag: UInt32 = 0x0000_0001

    /// Where a permitted link points. Components are split at `\`, with
    /// `.` dropped and `..` applied; `..` past the start of a relative
    /// target counts in `up`, and past a volume root stops there.
    public enum Target: Equatable, Sendable {
        /// A relative symbolic link: `up` folders above the link's own, or
        /// the root of the link's volume when `rooted`, then `components`.
        case relative(rooted: Bool, up: Int, components: [[UInt16]])
        /// `\??\C:\…`: a drive letter, followed only once its volume is
        /// known to be local.
        case drive(letter: UInt16, components: [[UInt16]])
        /// `\??\Volume{…}\…`, with the volume name as written.
        case volume(name: [UInt16], components: [[UInt16]])
    }

    /// True for a relative symbolic link, or an absolute target on a lettered
    /// drive (`\??\C:\…`) or a volume GUID path (`\??\Volume{…}`). UNC,
    /// device and any other target is refused, so a planted link never makes
    /// the scan connect to a server.
    public static func permitsFollow(_ data: [UInt8]) -> Bool {
        target(data) != nil
    }

    /// The target `permitsFollow` accepts, or nil for a refused one.
    public static func target(_ data: [UInt8]) -> Target? {
        guard data.count >= 16 else { return nil }
        let tag = readUInt32(data, 0)
        let pathStart: Int
        var relative = false
        switch tag {
        case symbolicLinkTag:
            guard data.count >= 20 else { return nil }
            pathStart = 20
            relative = readUInt32(data, 16) & relativeFlag != 0
        case mountPointTag:
            pathStart = 16
        default:
            return nil
        }
        let offset = Int(readUInt16(data, 8))
        let length = Int(readUInt16(data, 10))
        let start = pathStart + offset
        guard length > 0, length.isMultiple(of: 2), start + length <= data.count else { return nil }
        let units = stride(from: start, to: start + length, by: 2).map { readUInt16(data, $0) }
        let backslash: UInt16 = 0x5C
        if relative {
            // Relative to the link's folder or its drive root; never a server.
            guard !(units.count >= 2 && units[0] == backslash && units[1] == backslash) else { return nil }
            let (up, components) = normalized(units[...])
            return .relative(rooted: units.first == backslash, up: up, components: components)
        }
        let prefix: [UInt16] = Array("\\??\\".utf16)
        guard units.starts(with: prefix) else { return nil }
        let rest = Array(units.dropFirst(prefix.count))
        if rest.count >= 2, isASCIILetter(rest[0]), rest[1] == 0x3A,
           rest.count == 2 || rest[2] == backslash {
            return .drive(letter: rest[0], components: normalized(rest.dropFirst(2)).components)
        }
        let volume = Array("volume{".utf16)
        guard rest.count > volume.count,
              zip(rest.prefix(volume.count), volume).allSatisfy({ lowercased($0) == $1 }) else { return nil }
        let name = rest.prefix { $0 != backslash }
        return .volume(name: Array(name), components: normalized(rest.dropFirst(name.count)).components)
    }

    private static func normalized(_ units: ArraySlice<UInt16>) -> (up: Int, components: [[UInt16]]) {
        var up = 0
        var components: [[UInt16]] = []
        for part in units.split(separator: 0x5C) where part != [0x2E] {
            if part == [0x2E, 0x2E] {
                if components.isEmpty { up += 1 } else { components.removeLast() }
            } else {
                components.append(Array(part))
            }
        }
        return (up, components)
    }

    private static func isASCIILetter(_ unit: UInt16) -> Bool {
        (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
    }

    private static func lowercased(_ unit: UInt16) -> UInt16 {
        (0x41...0x5A).contains(unit) ? unit + 0x20 : unit
    }

    private static func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(readUInt16(bytes, offset)) | UInt32(readUInt16(bytes, offset + 2)) << 16
    }
}

/// A named data stream of a file or folder: its name (`:name:$DATA`) and size.
struct WindowsNamedStream: Sendable, Equatable {
    let name: [UInt16]
    let size: Int64
}

public enum WindowsBufferParser {
    private static let directoryHeaderSize = 88
    private static let legacyDirectoryHeaderSize = 104
    private static let streamHeaderSize = 24
    private static let unnamedDataStream = Array("::$DATA".utf16)

    public static func directoryRecords(_ bytes: [UInt8]) throws -> [WindowsDirectoryRecord] {
        var records: [WindowsDirectoryRecord] = []
        _ = try directoryRecordBatch(bytes, into: &records)
        return records
    }

    /// One buffer's records, appended to the caller's `records`, so a
    /// listing of several buffers makes no array per buffer. A
    /// name that can't be a path component (empty, or containing NUL, `/` or
    /// `\`) skips only that record and is counted in `rejectedNames`; a
    /// malformed buffer still throws.
    static func directoryRecordBatch(
        _ bytes: [UInt8],
        into records: inout [WindowsDirectoryRecord]
    ) throws -> (parsedBytes: Int, rejectedNames: Int) {
        if bytes.isEmpty { return (0, 0) }
        var offset = 0
        var parsedBytes = 0
        var rejectedNames = 0
        while true {
            guard offset.isMultiple(of: 8) else { throw WindowsAdapterInvariant.misalignedRecord }
            guard bytes.count - offset >= directoryHeaderSize else {
                throw WindowsAdapterInvariant.truncatedRecord
            }
            let next = Int(readUInt32(bytes, offset))
            let nameLength = Int(readUInt32(bytes, offset + 60))
            guard nameLength.isMultiple(of: 2) else { throw WindowsAdapterInvariant.invalidNameLength }
            let minimumEnd = try checkedAdd(
                offset,
                try checkedAdd(directoryHeaderSize, nameLength)
            )
            let recordEnd = next == 0 ? minimumEnd : try checkedAdd(offset, next)
            guard recordEnd <= bytes.count, recordEnd >= offset + directoryHeaderSize,
                  recordEnd - offset >= directoryHeaderSize + nameLength
            else { throw WindowsAdapterInvariant.invalidNextOffset }
            if next != 0 {
                guard next >= directoryHeaderSize, next.isMultiple(of: 8) else {
                    throw WindowsAdapterInvariant.invalidNextOffset
                }
            }
            let logical = readInt64(bytes, offset + 40)
            let allocation = readInt64(bytes, offset + 48)
            guard logical >= 0, allocation >= 0 else { throw WindowsAdapterInvariant.negativeSize }
            let start = offset + directoryHeaderSize
            let rawName = bytes[start ..< start + nameLength]
            if !isDotEntry(rawName) {
                guard let component = try? WindowsRawComponent(validating: rawName) else {
                    rejectedNames += 1
                    parsedBytes = max(parsedBytes, recordEnd)
                    if next == 0 { return (parsedBytes, rejectedNames) }
                    offset = recordEnd
                    continue
                }
                records.append(WindowsDirectoryRecord(
                    name: component,
                    attributes: readUInt32(bytes, offset + 56),
                    reparseTag: readUInt32(bytes, offset + 68),
                    logicalSize: UInt64(logical),
                    allocationSize: UInt64(allocation),
                    fileIDHigh: readUInt64(bytes, offset + 80),
                    fileIDLow: readUInt64(bytes, offset + 72)
                ))
            }
            parsedBytes = max(parsedBytes, recordEnd)
            if next == 0 { return (parsedBytes, rejectedNames) }
            offset = recordEnd
        }
    }

    public static func legacyDirectoryRecords(
        _ bytes: [UInt8]
    ) throws -> [WindowsDirectoryRecord] {
        var records: [WindowsDirectoryRecord] = []
        _ = try legacyDirectoryRecordBatch(bytes, into: &records)
        return records
    }

    /// As `directoryRecordBatch`, for the FAT family's and shares' records.
    static func legacyDirectoryRecordBatch(
        _ bytes: [UInt8],
        into records: inout [WindowsDirectoryRecord]
    ) throws -> (parsedBytes: Int, rejectedNames: Int) {
        if bytes.isEmpty { return (0, 0) }
        var offset = 0
        var parsedBytes = 0
        var rejectedNames = 0
        while true {
            guard offset.isMultiple(of: 8) else {
                throw WindowsAdapterInvariant.misalignedRecord
            }
            guard bytes.count - offset >= legacyDirectoryHeaderSize else {
                throw WindowsAdapterInvariant.truncatedRecord
            }
            let next = Int(readUInt32(bytes, offset))
            let nameLength = Int(readUInt32(bytes, offset + 60))
            guard nameLength.isMultiple(of: 2) else {
                throw WindowsAdapterInvariant.invalidNameLength
            }
            let minimumEnd = try checkedAdd(
                offset,
                try checkedAdd(legacyDirectoryHeaderSize, nameLength)
            )
            let recordEnd = next == 0 ? minimumEnd : try checkedAdd(offset, next)
            guard recordEnd <= bytes.count,
                  recordEnd >= offset + legacyDirectoryHeaderSize,
                  recordEnd - offset >= legacyDirectoryHeaderSize + nameLength
            else {
                throw WindowsAdapterInvariant.invalidNextOffset
            }
            if next != 0 {
                guard next >= legacyDirectoryHeaderSize, next.isMultiple(of: 8) else {
                    throw WindowsAdapterInvariant.invalidNextOffset
                }
            }
            let logical = readInt64(bytes, offset + 40)
            let allocation = readInt64(bytes, offset + 48)
            guard logical >= 0, allocation >= 0 else {
                throw WindowsAdapterInvariant.negativeSize
            }
            let start = offset + legacyDirectoryHeaderSize
            let rawName = bytes[start ..< start + nameLength]
            if !isDotEntry(rawName) {
                guard let component = try? WindowsRawComponent(validating: rawName) else {
                    rejectedNames += 1
                    parsedBytes = max(parsedBytes, recordEnd)
                    if next == 0 { return (parsedBytes, rejectedNames) }
                    offset = recordEnd
                    continue
                }
                let attributes = readUInt32(bytes, offset + 56)
                records.append(WindowsDirectoryRecord(
                    name: component,
                    attributes: attributes,
                    // EaSize holds a reparse point's tag, which an SMB share
                    // can list; FAT-family volumes have no reparse points.
                    reparseTag: attributes & 0x0000_0400 != 0 ? readUInt32(bytes, offset + 64) : 0,
                    logicalSize: UInt64(logical),
                    allocationSize: UInt64(allocation),
                    fileIDHigh: 0,
                    fileIDLow: readUInt64(bytes, offset + 96)
                ))
            }
            parsedBytes = max(parsedBytes, recordEnd)
            if next == 0 { return (parsedBytes, rejectedNames) }
            offset = recordEnd
        }
    }

    /// Whether a listed name is `.` or `..`, read in place.
    private static func isDotEntry(_ name: ArraySlice<UInt8>) -> Bool {
        guard name.count == 2 || name.count == 4 else { return false }
        return stride(from: name.startIndex, to: name.endIndex, by: 2).allSatisfy {
            name[$0] == 0x2e && name[$0 + 1] == 0
        }
    }

    public static func streamAllocation(_ bytes: [UInt8], fallback: UInt64) throws -> UInt64 {
        if bytes.isEmpty { return fallback }
        var total: UInt64 = 0
        var offset = 0
        while true {
            guard offset.isMultiple(of: 8) else { throw WindowsAdapterInvariant.misalignedRecord }
            guard bytes.count - offset >= streamHeaderSize else {
                throw WindowsAdapterInvariant.truncatedRecord
            }
            let next = Int(readUInt32(bytes, offset))
            let nameLength = Int(readUInt32(bytes, offset + 4))
            guard nameLength.isMultiple(of: 2) else { throw WindowsAdapterInvariant.invalidNameLength }
            let recordEnd = next == 0 ? bytes.count : try checkedAdd(offset, next)
            guard recordEnd <= bytes.count, recordEnd >= offset + streamHeaderSize,
                  recordEnd - offset >= streamHeaderSize + nameLength
            else { throw WindowsAdapterInvariant.invalidNextOffset }
            if next != 0 {
                guard next >= streamHeaderSize, next.isMultiple(of: 8) else {
                    throw WindowsAdapterInvariant.invalidNextOffset
                }
            }
            let allocation = readInt64(bytes, offset + 16)
            guard allocation >= 0 else { throw WindowsAdapterInvariant.negativeSize }
            let (sum, overflow) = total.addingReportingOverflow(UInt64(allocation))
            guard !overflow else { throw WindowsAdapterInvariant.arithmeticOverflow }
            total = sum
            if next == 0 { return total }
            offset = recordEnd
        }
    }

    /// The named streams in a `FileStreamInfo` buffer, as each name
    /// (`:name:$DATA`) and size, in buffer order; the unnamed data stream and
    /// unused (zeroed) records are left out.
    static func namedStreams(_ bytes: [UInt8]) throws -> [WindowsNamedStream] {
        var streams: [WindowsNamedStream] = []
        var offset = 0
        while offset < bytes.count {
            guard offset.isMultiple(of: 8) else { throw WindowsAdapterInvariant.misalignedRecord }
            guard bytes.count - offset >= streamHeaderSize else {
                throw WindowsAdapterInvariant.truncatedRecord
            }
            let next = Int(readUInt32(bytes, offset))
            let nameLength = Int(readUInt32(bytes, offset + 4))
            guard nameLength.isMultiple(of: 2) else { throw WindowsAdapterInvariant.invalidNameLength }
            let recordEnd = next == 0 ? bytes.count : try checkedAdd(offset, next)
            guard recordEnd <= bytes.count, recordEnd - offset >= streamHeaderSize + nameLength,
                  next == 0 || next.isMultiple(of: 8)
            else { throw WindowsAdapterInvariant.invalidNextOffset }
            let size = readInt64(bytes, offset + 8)
            guard size >= 0 else { throw WindowsAdapterInvariant.negativeSize }
            let start = offset + streamHeaderSize
            let name = stride(from: start, to: start + nameLength, by: 2).map {
                UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8
            }
            if !name.isEmpty, name != unnamedDataStream {
                streams.append(WindowsNamedStream(name: name, size: size))
            }
            if next == 0 { break }
            offset = recordEnd
        }
        return streams
    }

    private static func checkedAdd(_ lhs: Int, _ rhs: Int) throws -> Int {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw WindowsAdapterInvariant.arithmeticOverflow }
        return value
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 |
            UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    private static func readUInt64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0 ..< 8 { value |= UInt64(bytes[offset + index]) << UInt64(index * 8) }
        return value
    }

    private static func readInt64(_ bytes: [UInt8], _ offset: Int) -> Int64 {
        Int64(bitPattern: readUInt64(bytes, offset))
    }
}

extension Array where Element == UInt8 {
    /// `count` bytes for a system call to write before anything reads them,
    /// left as allocated: zeroing them first is needless work.
    init(unzeroedCount count: Int) {
        self.init(unsafeUninitializedCapacity: count) { _, initialized in initialized = count }
    }
}
