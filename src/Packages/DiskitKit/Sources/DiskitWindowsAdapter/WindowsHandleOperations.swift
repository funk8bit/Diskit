import CDiskitWindows
import DiskitLocalization
import DiskitScanner
import Synchronization
import WinSDK

/// An object's identity, kind and reparse state, read from one open handle.
struct WindowsObjectState: Equatable, Sendable {
    let identity: WindowsFileIdentity
    let isDirectory: Bool
    let attributes: UInt32
    /// The reparse tag, or zero without the reparse attribute.
    let reparseTag: UInt32
    let isDeletePending: Bool

    var reparseKind: WindowsReparseKind {
        WindowsEntryClassifier.reparseKind(attributes: attributes, tag: reparseTag)
    }

    /// A link, junction, mount point or other name surrogate: a walk never
    /// passes through one, and an action never treats one as its target.
    var isNameSurrogate: Bool { Self.isNameSurrogate(reparseKind) }

    static func isNameSurrogate(_ kind: WindowsReparseKind) -> Bool {
        switch kind {
        case .symbolicLink, .junction, .volumeMount, .unsupportedNameSurrogate: true
        case .ordinary, .metadataOnly, .cloudOrHSM: false
        }
    }
}

/// The links and mount points one scan followed, each keyed by the full
/// identity of the link object itself, with the full identity of the folder
/// the follow reached. An inspection walk passes through only these, and
/// only to the same folder; a Gather walk passes through none.
final class WindowsFollowedLineage: Sendable {
    struct Hop: Equatable, Sendable {
        let target: WindowsFileIdentity
        /// A crossed mount, which starts a new volume and containment root,
        /// rather than a link followed within its root.
        let crossesMount: Bool
    }

    private let hops = Mutex<[WindowsFileIdentity: Hop]>([:])

    func record(link: WindowsFileIdentity, _ hop: Hop) {
        hops.withLock { $0[link] = hop }
    }

    func hop(link: WindowsFileIdentity) -> Hop? {
        hops.withLock { $0[link] }
    }
}

/// The checks a retained inspection target passes at its final step.
enum WindowsInspectionCheck {
    /// Whether the object a walk reached is the scanned one: on the volume
    /// the walk last verified (the scan root's, or a crossed mount's), with
    /// the scanned file ID, and not being deleted.
    static func accepts(
        _ final: WindowsObjectState,
        volumeSerialNumber: UInt64,
        expected: AdapterInspectionIdentity
    ) -> Bool {
        final.identity == WindowsFileIdentity(
            volumeSerialNumber: volumeSerialNumber,
            fileIDHigh: expected.high,
            fileIDLow: expected.low
        ) && !final.isDeletePending
    }

    /// Whether a revalidated object kept the kind and reparse state it had
    /// when the target was first resolved. An empty folder can become a
    /// junction under the same file ID.
    static func continues(_ resolved: WindowsObjectState, as current: WindowsObjectState) -> Bool {
        current.identity == resolved.identity && current.isDirectory == resolved.isDirectory
            && current.reparseTag == resolved.reparseTag
            && current.attributes & UInt32(FILE_ATTRIBUTE_REPARSE_POINT)
                == resolved.attributes & UInt32(FILE_ATTRIBUTE_REPARSE_POINT)
    }
}

enum WindowsOpenKind {
    case directory
    case file
    case any
}

/// The objects a walk reached, held open. `parent` is nil for the scan root.
struct WindowsWalkedTarget {
    let parent: WindowsHandleLease?
    let target: WindowsHandleLease
    let state: WindowsObjectState
}

/// A Win32 error carried with the operation that met it. Package-visible so
/// the Windows command formats its output errors with the same text.
package struct WindowsSystemError: Error, Equatable, ProductMessageError {
    package let code: DWORD

    package init(code: DWORD) { self.code = code }

    static func last() -> Self { Self(code: GetLastError()) }
    static func status(_ status: NTSTATUS) -> Self { Self(code: RtlNtStatusToDosError(status)) }

    var isNotFound: Bool {
        code == DWORD(ERROR_FILE_NOT_FOUND) || code == DWORD(ERROR_PATH_NOT_FOUND)
    }

    /// The system's text for the error, in the user's language, or
    /// `error.windows-code` when the system has none.
    package var productMessage: ProductMessage {
        var buffer = [WCHAR](repeating: 0, count: 512)
        let length = FormatMessageW(
            DWORD(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS),
            nil, code, 0, &buffer, DWORD(buffer.count), nil
        )
        var text = String(decoding: buffer.prefix(Int(length)), as: UTF16.self)
        while let last = text.last, last.isWhitespace { text.removeLast() }
        return text.isEmpty ? ProductMessage(.error_windows_code, arguments: ["code": String(code)])
            : ProductMessage(.error_system_text, arguments: ["detail": text])
    }

    /// The same, as text (diagnostics and tests).
    package var text: String { productMessage.english }
}

extension WindowsMetadataAdapter {
    /// Opens `component` beneath `parent` without following a reparse point,
    /// unless `followReparsePoint`. `disposition` is `FILE_OPEN`, or
    /// `FILE_CREATE` for a new object.
    func openRelativeObject(
        parent: HANDLE,
        component: [UInt16],
        access: DWORD,
        kind: WindowsOpenKind,
        disposition: ULONG = ULONG(FILE_OPEN),
        share: DWORD = DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
        followReparsePoint: Bool = false
    ) throws -> HANDLE {
        // NtCreateFile reads the name and never writes through Buffer.
        try component.withUnsafeBufferPointer { buffer in
            let bytes = USHORT(buffer.count * 2)
            var name = UNICODE_STRING(
                Length: bytes,
                MaximumLength: bytes,
                Buffer: UnsafeMutablePointer(mutating: buffer.baseAddress)
            )
            return try withUnsafeMutablePointer(to: &name) { namePointer in
                var attributes = OBJECT_ATTRIBUTES(
                    Length: ULONG(MemoryLayout<OBJECT_ATTRIBUTES>.size),
                    RootDirectory: parent,
                    ObjectName: namePointer,
                    Attributes: 0,
                    SecurityDescriptor: nil,
                    SecurityQualityOfService: nil
                )
                var statusBlock = IO_STATUS_BLOCK()
                var opened: HANDLE?
                let kindOption: ULONG = switch kind {
                case .directory: fileDirectoryFile
                case .file: fileNonDirectoryFile
                case .any: 0
                }
                let status = NtCreateFile(
                    &opened,
                    ACCESS_MASK(access | DWORD(FILE_READ_ATTRIBUTES | SYNCHRONIZE)),
                    &attributes,
                    &statusBlock,
                    nil,
                    ULONG(FILE_ATTRIBUTE_NORMAL),
                    ULONG(share),
                    disposition,
                    kindOption | fileSynchronousIONonalert | (followReparsePoint ? 0 : fileOpenReparsePoint),
                    nil,
                    0
                )
                guard status >= 0, let opened else { throw WindowsSystemError.status(status) }
                return opened
            }
        }
    }

    func objectState(_ handle: HANDLE, fileSystem: WindowsFileSystemKind) throws -> WindowsObjectState {
        let identity = try queryIdentity(handle, fileSystem: fileSystem, attribution: nil)
        guard let tag = WindowsAttributeTag.query(handle) else { throw WindowsSystemError.last() }
        var standard = FILE_STANDARD_INFO()
        guard GetFileInformationByHandleEx(
            handle, FileStandardInfo, &standard, DWORD(MemoryLayout.size(ofValue: standard))
        ) else { throw WindowsSystemError.last() }
        let reparse = tag.FileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0
        return WindowsObjectState(
            identity: identity,
            isDirectory: tag.FileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0,
            attributes: tag.FileAttributes,
            reparseTag: reparse ? tag.ReparseTag : 0,
            isDeletePending: standard.DeletePending != 0
        )
    }

    /// Reopens the scan root and walks `path` to the scanned object, one
    /// parent-relative open at a time, never following a reparse point. Every
    /// step stays on the volume verified last; a folder on the way must be a
    /// plain folder, not a link, junction or mount point, except one in
    /// `followed`, which `followScanned` passes through with the scan's
    /// checks to the folder the scan reached; the object reached must carry
    /// the scanned file ID. Gather passes no `followed`. The last folder and
    /// the object stay open, the object with `access` added to attribute
    /// access and opened with `share`.
    func walk(
        rootPath: String,
        expectedRoot: WindowsFileIdentity,
        fileSystem: WindowsFileSystemKind,
        path: [[UInt8]],
        expected: AdapterInspectionIdentity,
        access: DWORD = 0,
        finalKind: WindowsOpenKind = .any,
        share: DWORD = DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
        followed: WindowsFollowedLineage? = nil
    ) throws -> WindowsWalkedTarget {
        let root: WindowsHandleLease
        do {
            root = WindowsHandleLease(try openRoot(rootPath))
        } catch WindowsAdapterError.unsupportedRootKind {
            throw WindowsAdapterError.rootReplaced
        }
        let rootState = try objectState(root.value, fileSystem: fileSystem)
        guard rootState.identity == expectedRoot else {
            throw WindowsAdapterError.rootReplaced
        }
        var parent: WindowsHandleLease?
        var current = root
        var state = rootState
        var fileSystem = fileSystem
        var volume = expectedRoot.volumeSerialNumber
        // Where a followed link must stay: the scan root, or the last crossed
        // mount's root. Resolved when the first followed hop is met.
        var containment: WindowsCanonicalPath?
        for (index, raw) in path.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            let component = try WindowsRawComponent(utf16LE: raw)
            let isLast = index == path.count - 1
            let next = try component.withUTF16Units { units in
                try openRelativeObject(
                    parent: current.value,
                    component: Array(units),
                    access: isLast ? access : DWORD(FILE_LIST_DIRECTORY),
                    kind: isLast ? finalKind : .directory,
                    share: isLast ? share : DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
                )
            }
            parent = current
            current = WindowsHandleLease(next)
            state = try objectState(current.value, fileSystem: fileSystem)
            guard state.identity.volumeSerialNumber == volume else {
                throw WindowsAdapterError.rootReplaced
            }
            if !isLast, state.isNameSurrogate, let parent, let hop = followed?.hop(link: state.identity) {
                let reached = try followScanned(
                    link: current.value,
                    state: state,
                    name: component,
                    in: parent.value,
                    hop: hop,
                    containment: containment ?? canonicalPath(root.value),
                    fileSystem: fileSystem
                )
                current = reached.target
                state = reached.state
                fileSystem = reached.fileSystem
                volume = state.identity.volumeSerialNumber
                containment = reached.containment
            }
            if !isLast && (!state.isDirectory || state.isNameSurrogate) {
                throw WindowsAdapterError.rootReplaced
            }
        }
        guard WindowsInspectionCheck.accepts(state, volumeSerialNumber: volume, expected: expected) else {
            throw WindowsAdapterError.rootReplaced
        }
        return WindowsWalkedTarget(parent: parent, target: current, state: state)
    }

    /// The records of an open folder, which needs list access. A name that
    /// can't be a path component makes the listing incomplete, so it fails.
    /// One listing buffer serves every call for the folder: each call's
    /// names are copied into `names` as it is parsed, so no record holds the
    /// buffer when the next call reuses it (as in
/// `enumerateRecords`).
    func records(of directory: HANDLE, fileSystem: WindowsFileSystemKind) throws -> [WindowsDirectoryRecord] {
        var result: [WindowsDirectoryRecord] = []
        var names: [UInt8] = [], ends: [Int] = []
        // Points each record at its name's copy, once all are copied.
        func placed() -> [WindowsDirectoryRecord] {
            var start = 0
            for index in result.indices {
                result[index].name = WindowsRawComponent(copied: names[start ..< ends[index]])
                start = ends[index]
            }
            return result
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        WindowsGatheredActions.listingBufferMade?()
        var first = true
        while true {
            // A call that writes nothing then parses as it did into a new
            // zeroed buffer: the parser reads only the first record header,
            // at most 104 bytes (FileIdBothDirectoryInfo's), before a zero
            // NextEntryOffset ends it.
            buffer.replaceSubrange(0 ..< 104, with: repeatElement(0, count: 104))
            let infoClass: FILE_INFO_BY_HANDLE_CLASS = switch fileSystem {
            case .ntfs: first ? FileIdExtdDirectoryRestartInfo : FileIdExtdDirectoryInfo
            case .exFAT, .fat32, .network: first ? FileIdBothDirectoryRestartInfo : FileIdBothDirectoryInfo
            }
            first = false
            guard GetFileInformationByHandleEx(directory, infoClass, &buffer, DWORD(buffer.count)) else {
                let error = WindowsSystemError.last()
                if error.code == DWORD(ERROR_NO_MORE_FILES) { return placed() }
                throw error
            }
            let start = result.count
            let batch = try fileSystem == .ntfs
                ? WindowsBufferParser.directoryRecordBatch(buffer, into: &result)
                : WindowsBufferParser.legacyDirectoryRecordBatch(buffer, into: &result)
            guard batch.rejectedNames == 0 else { throw WindowsSystemError(code: DWORD(ERROR_INVALID_NAME)) }
            for index in start ..< result.count {
                result[index].name.withUTF16Units { names.append(contentsOf: UnsafeRawBufferPointer($0)) }
                ends.append(names.count)
                result[index].name = WindowsRawComponent(copied: [])
            }
        }
    }

    /// Renames the object open as `handle` (with delete access) to `name` in
    /// the open folder `folder`, refusing an existing name.
    func rename(_ handle: HANDLE, into folder: HANDLE, name: [UInt16]) throws {
        // The Win32 rename takes no folder handle; the NT call does.
        let status = name.withUnsafeBufferPointer {
            du_windows_rename_relative(handle, folder, $0.baseAddress, CUnsignedLong($0.count))
        }
        guard status >= 0 else { throw WindowsSystemError.status(NTSTATUS(status)) }
    }

    /// Deletes the object open as `handle` (with delete access). The name
    /// goes at once where the volume supports POSIX semantics, otherwise
    /// when the last handle closes. A read-only object is deleted too: where
    /// the volume takes no extended disposition, its read-only attribute is
    /// cleared through a handle of its own first, and set again if the
    /// deletion still fails. One whose attribute can't be cleared is refused
    /// as read-only.
    func dispose(_ handle: HANDLE) throws {
        let delete: DWORD = 0x1, posix: DWORD = 0x2, ignoreReadOnly: DWORD = 0x10
        // Without POSIX semantics where the volume lacks them, still ignoring read-only.
        for var flags in [delete | posix | ignoreReadOnly, delete | ignoreReadOnly] {
            let error: WindowsSystemError
            if let injected = WindowsGatheredActions.dispositionFault?(flags) {
                error = WindowsSystemError(code: injected)
            } else if SetFileInformationByHandle(
                handle, FileDispositionInfoEx, &flags, DWORD(MemoryLayout<DWORD>.size)) {
                return
            } else {
                error = WindowsSystemError.last()
            }
            guard error.code == DWORD(ERROR_INVALID_PARAMETER) || error.code == DWORD(ERROR_NOT_SUPPORTED)
                    || error.code == DWORD(ERROR_INVALID_FUNCTION) else { throw error }
        }
        // FILE_DISPOSITION_INFO is one BOOLEAN, DeleteFile, and refuses a
        // read-only object, so that attribute goes first.
        var basic = FILE_BASIC_INFO()
        guard GetFileInformationByHandleEx(
            handle, FileBasicInfo, &basic, DWORD(MemoryLayout.size(ofValue: basic))
        ) else { throw WindowsSystemError.last() }
        let original = basic.FileAttributes, readOnly = DWORD(FILE_ATTRIBUTE_READONLY)
        func setAttributes(_ writer: WindowsHandleLease, _ attributes: DWORD) throws {
            // Zero times and zero attributes leave those unchanged.
            var change = FILE_BASIC_INFO()
            change.FileAttributes = attributes == 0 ? DWORD(FILE_ATTRIBUTE_NORMAL) : attributes
            guard SetFileInformationByHandle(
                writer.value, FileBasicInfo, &change, DWORD(MemoryLayout.size(ofValue: change))
            ) else { throw WindowsSystemError.last() }
        }
        var writer: WindowsHandleLease?
        if original & readOnly != 0 {
            do {
                // An empty name beneath the handle opens the same object again.
                let opened = WindowsHandleLease(try openRelativeObject(
                    parent: handle, component: [], access: DWORD(FILE_WRITE_ATTRIBUTES), kind: .any))
                try setAttributes(opened, original & ~readOnly)
                writer = opened
            } catch let error as WindowsSystemError where error.code == DWORD(ERROR_ACCESS_DENIED) {
                throw WindowsSystemError(code: DWORD(ERROR_FILE_READ_ONLY))
            }
        }
        var deleteFile: UInt8 = 1
        guard SetFileInformationByHandle(handle, FileDispositionInfo, &deleteFile, 1) else {
            let error = WindowsSystemError.last()
            // A failed restoration is reported instead, as it leaves the object changed.
            if let writer { try setAttributes(writer, original) }
            throw error
        }
    }

    /// Deletes everything inside the open folder `directory` (with list
    /// access), child by child through parent-relative handles. A link,
    /// junction or mount point inside is deleted itself, never followed.
    /// A Delete stops at the first error, and at cancellation before each
    /// child's open, descent and disposal. A `cleanup` is never cancelled and
    /// tries every child, throwing the first error once it has.
    func deleteContents(of directory: HANDLE, fileSystem: WindowsFileSystemKind, cleanup: Bool) throws {
        var first: Error?
        // One name buffer for the folder's children.
        var name: [UInt16] = []
        for record in try records(of: directory, fileSystem: fileSystem) {
            do {
                if !cleanup { try Task.checkCancellation() }
                let isDirectory = record.attributes & UInt32(FILE_ATTRIBUTE_DIRECTORY) != 0
                let descend = isDirectory && !WindowsObjectState.isNameSurrogate(
                    WindowsEntryClassifier.reparseKind(attributes: record.attributes, tag: record.reparseTag)
                )
                name.removeAll(keepingCapacity: true)
                record.name.withUTF16Units { name.append(contentsOf: $0) }
                let lease = WindowsHandleLease(try openRelativeObject(
                    parent: directory,
                    component: name,
                    access: DWORD(DELETE) | (descend ? DWORD(FILE_LIST_DIRECTORY) : 0),
                    kind: descend ? .directory : .any
                ))
                if descend { try deleteContents(of: lease.value, fileSystem: fileSystem, cleanup: cleanup) }
                if !cleanup { try Task.checkCancellation() }
                try dispose(lease.value)
                try WindowsGatheredActions.stagedMoveBarrier?(.deleted(name))
            } catch let error where cleanup {
                first = first ?? error
            }
        }
        if let first { throw first }
    }

    /// The object's path with its drive letter (`\\?\C:\…`), for APIs that
    /// take a path.
    static func dosPath(_ handle: HANDLE) throws -> [UInt16] {
        var capacity = 512
        while capacity <= 32_768 {
            var buffer = [WCHAR](repeating: 0, count: capacity)
            let length = buffer.withUnsafeMutableBufferPointer {
                GetFinalPathNameByHandleW(
                    handle, $0.baseAddress, DWORD($0.count),
                    DWORD(FILE_NAME_NORMALIZED | VOLUME_NAME_DOS)
                )
            }
            guard length != 0 else { throw WindowsSystemError.last() }
            if Int(length) < capacity { return Array(buffer.prefix(Int(length))) }
            capacity = Int(length) + 1
        }
        throw WindowsSystemError(code: DWORD(ERROR_FILENAME_EXCED_RANGE))
    }
}
