import CDiskitWindows
import DiskitLocalization
import DiskitProductCore
import DiskitScanner
import Foundation
import Synchronization
import WinSDK

/// What a gathered target must still be at every check: its identity, kind
/// and reparse state, and its size, named streams and timestamps, so a
/// confirmed target that changed in place is refused too.
public struct WindowsMutationIdentity: Sendable, Equatable {
    let state: WindowsObjectState
    let size: Int64
    /// A file's or folder's named streams by name and size, sorted by name.
    let streams: [WindowsNamedStream]
    let lastWrite: Int64
    let change: Int64

    public var isDirectory: Bool { state.isDirectory }

    /// The named streams of the object open as `handle`, sorted by name;
    /// none on a file system without them (FAT32, exFAT) or on a share whose
    /// server keeps none, so a copy there refuses an item that has any but
    /// `WindowsMetadataStream` ones.
    static func namedStreams(_ handle: HANDLE, fileSystem: WindowsFileSystemKind) throws -> [WindowsNamedStream] {
        guard fileSystem == .ntfs || fileSystem == .network else { return [] }
        // A buffer from the pool, returned after: a gathered action captures
        // every entry it walks, and a zeroed buffer per capture was needless
        // work. The pool keeps one per query that ran at once; a
        // buffer grown for a long stream list is let go rather than kept.
        var buffer = streamBuffers.withLock { $0.popLast() } ?? [UInt8](unzeroedCount: 4_096)
        defer { if buffer.count == 4_096 { streamBuffers.withLock { $0.append(buffer) } } }
        // A query that writes nothing still parses as no streams, as it did
        // in a zeroed buffer: the parser reads the first record's header.
        buffer.replaceSubrange(0 ..< 24, with: repeatElement(0, count: 24))
        while !GetFileInformationByHandleEx(handle, FileStreamInfo, &buffer, DWORD(buffer.count)) {
            let code = GetLastError()
            if code == DWORD(ERROR_HANDLE_EOF) { return [] }
            if fileSystem == .network, code == DWORD(ERROR_INVALID_PARAMETER) || code == DWORD(ERROR_NOT_SUPPORTED)
                || code == DWORD(ERROR_INVALID_FUNCTION) { return [] }
            guard code == DWORD(ERROR_MORE_DATA) || code == DWORD(ERROR_INSUFFICIENT_BUFFER),
                  buffer.count < 8 * 1_024 * 1_024 else { throw WindowsSystemError(code: code) }
            buffer = [UInt8](unzeroedCount: buffer.count * 2)
            buffer.replaceSubrange(0 ..< 24, with: repeatElement(0, count: 24))
        }
        return try WindowsBufferParser.namedStreams(buffer).sorted { $0.name.lexicographicallyPrecedes($1.name) }
    }

    private static let streamBuffers = Mutex<[[UInt8]]>([])

    static func capture(
        _ handle: HANDLE,
        adapter: WindowsMetadataAdapter,
        fileSystem: WindowsFileSystemKind
    ) throws -> Self {
        let state = try adapter.objectState(handle, fileSystem: fileSystem)
        var basic = FILE_BASIC_INFO()
        guard GetFileInformationByHandleEx(
            handle, FileBasicInfo, &basic, DWORD(MemoryLayout.size(ofValue: basic))
        ) else { throw WindowsSystemError.last() }
        var standard = FILE_STANDARD_INFO()
        guard GetFileInformationByHandleEx(
            handle, FileStandardInfo, &standard, DWORD(MemoryLayout.size(ofValue: standard))
        ) else { throw WindowsSystemError.last() }
        return Self(
            state: state,
            size: state.isDirectory ? 0 : standard.EndOfFile.QuadPart,
            streams: try namedStreams(handle, fileSystem: fileSystem),
            lastWrite: basic.LastWriteTime.QuadPart,
            change: basic.ChangeTime.QuadPart
        )
    }

    /// Whether `current` is still this object; with `contents`, unchanged too.
    func matches(_ current: Self, contents: Bool = true) -> Bool {
        WindowsInspectionCheck.continues(state, as: current.state) && !current.state.isDeletePending
            && (!contents || (size == current.size && streams == current.streams
                && lastWrite == current.lastWrite && change == current.change))
    }
}

/// The named streams a Move drops when its destination holds none: the
/// metadata Windows itself records, from [MS-FSCC] 5.6 "Known Alternate
/// Stream Names": `Zone.Identifier` (5.6.1, the security zone a download
/// came from), `encryptable` (5.6.4, Thumbs.db thumbnail attributes) and
/// `favicon` (5.6.5, an Internet shortcut's icon). Every other stream there,
/// such as document properties (5.6.3), Macintosh resource forks (5.6.6) or
/// compressed data (5.6.7), holds what people or programs wrote, and still
/// refuses the Move.
enum WindowsMetadataStream {
    static let droppable = ["zone.identifier", "encryptable", "favicon"]

    /// `name` is a stream name as the backup API and `FileStreamInfo` give it,
    /// `:name:$DATA`, compared without ASCII case as NTFS compares it.
    static func isDroppable(_ name: [UInt16]) -> Bool {
        let folded = name.map { (0x41...0x5a).contains($0) ? $0 | 0x20 : $0 }
        return droppable.contains { folded == Array(":\($0):$data".utf16) }
    }
}

/// Every entry beneath a source folder, held open from capture through the
/// copy. Each entry is opened beneath its held folder without following a
/// reparse point, and read only through a handle confirmed to reach that
/// object, so the copy reads only these objects and never a path. A folder
/// Move compares the tree again before commit, then locks the same objects
/// before removing them, so nothing that arrived, changed or was replaced
/// after the copy is lost with the source.
struct WindowsTreeManifest {
    struct Entry {
        let name: [UInt16]
        /// The entry itself, opened without following a reparse point.
        let handle: WindowsHandleLease
        /// What the copy reads (a folder's listing, a file's streams).
        let contents: WindowsHandleLease
        let identity: WindowsMutationIdentity
        /// A folder's entries; nil for a file.
        let children: [Entry]?
    }

    private(set) var entries: [Entry] = []

    /// Refuses a link, junction, mount point or other name surrogate, which
    /// is never followed. Any other reparse point is read as `reader(of:)`
    /// describes. `directory` is a folder's contents handle.
    static func capture(
        _ directory: HANDLE,
        adapter: WindowsMetadataAdapter,
        fileSystem: WindowsFileSystemKind
    ) throws -> Self {
        Self(entries: try entries(of: directory, adapter: adapter, fileSystem: fileSystem))
    }

    /// The tree beneath `directory`, a folder's contents handle, is still
    /// these objects, unchanged, and holds nothing else.
    func revalidate(
        _ directory: HANDLE,
        adapter: WindowsMetadataAdapter,
        fileSystem: WindowsFileSystemKind
    ) throws {
        let current: Self
        do {
            current = try Self.capture(directory, adapter: adapter, fileSystem: fileSystem)
        } catch is GatheredActionError {
            throw WindowsGatheredActions.changed
        }
        guard Self.same(entries, current.entries) else { throw WindowsGatheredActions.changed }
    }

    /// Opens every entry beneath `directory`, itself locked, again with
    /// delete access, sharing only reading, and confirms each is the object
    /// captured, unchanged, in a folder holding nothing else. Until it is
    /// removed, no other open can then write, rename or delete it; an arrival
    /// after this keeps its folder from being removed. Each folder follows
    /// its contents.
    func lock(
        _ directory: HANDLE,
        adapter: WindowsMetadataAdapter,
        fileSystem: WindowsFileSystemKind
    ) throws -> [(path: [UInt16], handle: WindowsHandleLease)] {
        var locked: [(path: [UInt16], handle: WindowsHandleLease)] = []
        try Self.lock(entries, in: directory, prefix: [], into: &locked, adapter: adapter, fileSystem: fileSystem)
        return locked
    }

    /// The handle that reads the contents of `held`, which is `name` beneath
    /// `parent`, opened without following a reparse point and in `state`:
    /// `held` itself for an ordinary object. A reparse point that is not a
    /// name surrogate (a WOF-compressed file, a cloud or HSM placeholder, or
    /// an entry `listed` as one) is opened again through the filter that
    /// interprets it, as `CopyFileExW` would, which may recall a
    /// placeholder; it is read only if that open reached the held object.
    /// A link, junction, mount point or other name surrogate is refused,
    /// never followed.
    static func reader(
        of held: WindowsHandleLease, state: WindowsObjectState, listed: WindowsReparseKind = .ordinary,
        name: [UInt16], in parent: HANDLE?,
        adapter: WindowsMetadataAdapter, fileSystem: WindowsFileSystemKind
    ) throws -> WindowsHandleLease {
        guard !state.isNameSurrogate, !WindowsObjectState.isNameSurrogate(listed), let parent else {
            throw GatheredActionError(ProductMessage(.operation_unsupported_kind))
        }
        guard state.reparseKind != .ordinary || listed != .ordinary else { return held }
        let reader = WindowsHandleLease(try adapter.openRelativeObject(
            parent: parent, component: name,
            access: DWORD(state.isDirectory ? FILE_LIST_DIRECTORY : FILE_READ_DATA) | DWORD(FILE_READ_EA),
            kind: state.isDirectory ? .directory : .file, followReparsePoint: true
        ))
        // The filter may present other attributes; the object is what counts.
        let reached = try adapter.objectState(reader.value, fileSystem: fileSystem)
        guard reached.identity == state.identity, reached.isDirectory == state.isDirectory,
              !reached.isDeletePending else { throw WindowsGatheredActions.changed }
        return reader
    }

    private static func entries(
        of directory: HANDLE,
        adapter: WindowsMetadataAdapter,
        fileSystem: WindowsFileSystemKind
    ) throws -> [Entry] {
        try Task.checkCancellation()
        return try adapter.records(of: directory, fileSystem: fileSystem).map { record in
            let listed = WindowsEntryClassifier.reparseKind(attributes: record.attributes, tag: record.reparseTag)
            guard !WindowsObjectState.isNameSurrogate(listed) else {
                throw GatheredActionError(ProductMessage(.operation_unsupported_kind))
            }
            let name = record.name.withUTF16Units { Array($0) }
            let folder = record.attributes & UInt32(FILE_ATTRIBUTE_DIRECTORY) != 0
            let handle = WindowsHandleLease(try adapter.openRelativeObject(
                parent: directory, component: name,
                access: DWORD(folder ? FILE_LIST_DIRECTORY : FILE_READ_DATA) | DWORD(FILE_READ_EA),
                kind: folder ? .directory : .file
            ))
            let identity = try WindowsMutationIdentity.capture(handle.value, adapter: adapter, fileSystem: fileSystem)
            let contents = try reader(of: handle, state: identity.state, listed: listed, name: name, in: directory,
                                      adapter: adapter, fileSystem: fileSystem)
            return Entry(name: name, handle: handle, contents: contents, identity: identity, children: folder
                ? try entries(of: contents.value, adapter: adapter, fileSystem: fileSystem) : nil)
        }
    }

    private static func same(_ held: [Entry], _ current: [Entry]) -> Bool {
        let byName = Dictionary(current.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return held.count == current.count && held.allSatisfy { entry in
            guard let found = byName[entry.name], entry.identity.matches(found.identity) else { return false }
            return same(entry.children ?? [], found.children ?? [])
        }
    }

    private static func lock(
        _ entries: [Entry], in directory: HANDLE, prefix: [UInt16],
        into locked: inout [(path: [UInt16], handle: WindowsHandleLease)],
        adapter: WindowsMetadataAdapter, fileSystem: WindowsFileSystemKind
    ) throws {
        try Task.checkCancellation()
        let names = try adapter.records(of: directory, fileSystem: fileSystem).map {
            $0.name.withUTF16Units { Array($0) }
        }
        guard names.count == entries.count, Set(names) == Set(entries.map(\.name)) else {
            throw WindowsGatheredActions.changed
        }
        for entry in entries {
            let folder = entry.children != nil
            let handle = WindowsHandleLease(try adapter.openRelativeObject(
                parent: directory, component: entry.name,
                access: DWORD(DELETE) | (folder ? DWORD(FILE_LIST_DIRECTORY) : 0),
                kind: folder ? .directory : .file, share: DWORD(FILE_SHARE_READ)
            ))
            guard entry.identity.matches(
                try WindowsMutationIdentity.capture(handle.value, adapter: adapter, fileSystem: fileSystem)
            ) else { throw WindowsGatheredActions.changed }
            let path = prefix.isEmpty ? entry.name : prefix + [0x5c] + entry.name
            if let children = entry.children {
                try lock(children, in: handle.value, prefix: path, into: &locked, adapter: adapter, fileSystem: fileSystem)
            }
            locked.append((path, handle))
        }
    }
}

/// A gathered item bound, at gather time, to the object the scan recorded.
/// Every later check walks to it again from the scan root.
public struct WindowsGatheredTarget: Sendable {
    let adapter: WindowsMetadataAdapter
    let rootPath: String
    let rootIdentity: WindowsFileIdentity
    let fileSystem: WindowsFileSystemKind
    let path: [[UInt8]]
    let expected: AdapterInspectionIdentity
    let identity: WindowsMutationIdentity
    let leaf: [UInt16]

    public var isDirectory: Bool { identity.isDirectory }
    var name: String { String(decoding: leaf, as: UTF16.self) }

    /// Walks to the object again and confirms it is unchanged. The object
    /// stays open, with `access` (and list access for a folder) and `share`,
    /// so an action can't reach a different one.
    func hold(
        access: DWORD = 0, share: DWORD = DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
    ) throws -> WindowsWalkedTarget {
        do {
            let walked = try adapter.walk(
                rootPath: rootPath,
                expectedRoot: rootIdentity,
                fileSystem: fileSystem,
                path: path,
                expected: expected,
                access: access | (isDirectory ? DWORD(FILE_LIST_DIRECTORY) : 0),
                finalKind: isDirectory ? .directory : .file,
                share: share
            )
            let current = try WindowsMutationIdentity.capture(
                walked.target.value, adapter: adapter, fileSystem: fileSystem)
            guard identity.matches(current) else { throw WindowsGatheredActions.changed }
            return walked
        } catch {
            throw WindowsGatheredActions.failure(error, .operation_inspect_item)
        }
    }

    /// The item as a plain Win32 path, for the Shell; nil when a name can't
    /// be written as one.
    var win32Path: String? {
        var result = rootPath.replacingOccurrences(of: "/", with: "\\")
        for raw in path {
            guard let component = try? WindowsRawComponent(utf16LE: raw),
                  let name = component.win32PathComponent else { return nil }
            if !result.hasSuffix("\\") { result += "\\" }
            result += name
        }
        return result
    }
}

public enum WindowsGatheredActions {
    public typealias Decide = @Sendable (_ kind: GatheredPromptKind, _ name: String, _ directory: Bool,
                                          _ replacementAllowed: Bool) async throws -> GatheredDecision
    /// The Shell's Recycle Bin, for tests to replace. `cancel` is nonzero
    /// once the task is cancelled.
    typealias Recycle = @Sendable (_ path: String, _ target: WindowsGatheredTarget,
                                   _ cancel: UnsafeMutablePointer<CLong>) -> (result: Int32, hresult: Int32)

    /// The flag a Recycle Bin request reads, shared with the cancellation
    /// handler, which may run on another thread.
    final class RecycleCancel: @unchecked Sendable {
        let flag = UnsafeMutablePointer<CLong>.allocate(capacity: 1)
        init() { flag.initialize(to: 0) }
        deinit { flag.deallocate() }
    }

    static let changed = GatheredActionError(ProductMessage(.operation_changed))

    /// Where a staged Move has reached, by path below the source (empty for
    /// the source itself): before each object's copy and before each removal.
    /// `deleted` follows each child a Delete or a stage cleanup disposes, by
    /// name. In any Move with a confirmed replacement, once it is renamed
    /// aside, `commit` precedes the item's rename into place and `restore`
    /// the replacement's rename back after that fails.
    enum StagedMoveStep: Equatable, Sendable {
        case copy([UInt16])
        case removal([UInt16])
        case deleted([UInt16])
        case commit
        case restore
    }

    /// Called at each staged Move step, for tests to change the source there.
    @TaskLocal static var stagedMoveBarrier: (@Sendable (StagedMoveStep) throws -> Void)?

    /// For tests: the Win32 error an extended disposition request with these
    /// flags reports instead of being made, as a volume without them would;
    /// nil makes the request.
    @TaskLocal static var dispositionFault: (@Sendable (DWORD) -> DWORD?)?

    /// For tests: called each time a folder listing makes its buffer.
    @TaskLocal static var listingBufferMade: (@Sendable () -> Void)?

    static let shellRecycle: Recycle = { path, target, cancel in
        var hresult: CLong = 0
        let identity = target.identity.state.identity
        let result = path.withWindowsWideString {
            du_windows_recycle($0, target.fileSystem == .ntfs ? 0 : 1, identity.volumeSerialNumber,
                               identity.fileIDHigh, identity.fileIDLow, cancel, &hresult)
        }
        return (result, Int32(hresult))
    }

    /// Binds the inspection target to the object at its path under `root`,
    /// compared as the scanner records it. Only a regular file or a folder,
    /// never a link, junction, mount point or placeholder, can be a target.
    public static func prepare(_ target: InspectionTarget, root: String) throws -> WindowsGatheredTarget {
        try prepare(target, root: root, adapter: WindowsMetadataAdapter())
    }

    static func prepare(
        _ target: InspectionTarget, root: String, adapter: WindowsMetadataAdapter
    ) throws -> WindowsGatheredTarget {
        guard let last = target.relativePathComponents.last else {
            throw GatheredActionError(ProductMessage(.operation_scan_root))
        }
        do {
            let rootHandle = WindowsHandleLease(try adapter.openRoot(root))
            let fileSystem = try adapter.validateSupportedVolume(handle: rootHandle.value, path: root).fileSystem
            let rootIdentity = try adapter.objectState(rootHandle.value, fileSystem: fileSystem).identity
            let walked = try adapter.walk(
                rootPath: root,
                expectedRoot: rootIdentity,
                fileSystem: fileSystem,
                path: target.relativePathComponents,
                expected: target.inspectionIdentity
            )
            guard walked.state.reparseKind == .ordinary || walked.state.reparseKind == .metadataOnly else {
                throw GatheredActionError(ProductMessage(.operation_unsupported_kind))
            }
            let identity = try WindowsMutationIdentity.capture(
                walked.target.value, adapter: adapter, fileSystem: fileSystem)
            let leaf = try WindowsRawComponent(utf16LE: last).withUTF16Units { Array($0) }
            return WindowsGatheredTarget(
                adapter: adapter, rootPath: root, rootIdentity: rootIdentity, fileSystem: fileSystem,
                path: target.relativePathComponents, expected: target.inspectionIdentity,
                identity: identity, leaf: leaf
            )
        } catch {
            throw failure(error, .operation_inspect_item)
        }
    }

    public static func perform(
        action: GatheredAction,
        target: WindowsGatheredTarget,
        destination: String?,
        revalidate: @Sendable () async throws -> Void,
        decide: Decide
    ) async throws {
        try await perform(action: action, target: target, destination: destination,
                          revalidate: revalidate, decide: decide, recycle: shellRecycle)
    }

    static func perform(
        action: GatheredAction,
        target: WindowsGatheredTarget,
        destination: String?,
        revalidate: @Sendable () async throws -> Void,
        decide: Decide,
        recycle: Recycle
    ) async throws {
        try await check(target, revalidate)
        switch action {
        case .delete:
            let choice = try await decide(.delete, target.name, target.isDirectory, false)
            if choice == .cancel { throw CancellationError() }
            guard choice == .delete else {
                throw GatheredActionError(ProductMessage(.operation_skipped), skipped: true)
            }
            try Task.checkCancellation()
            try await revalidate()
            try Task.checkCancellation()
            let held = try target.hold(access: DWORD(DELETE))
            do {
                if target.isDirectory {
                    try target.adapter.deleteContents(of: held.target.value, fileSystem: target.fileSystem,
                                                      cleanup: false)
                }
                try target.adapter.dispose(held.target.value)
            } catch is CancellationError {
                // Only a folder's contents observe it, and some may be gone.
                throw GatheredActionError(ProductMessage(.operation_delete_failed,
                    messages: ["detail": ProductMessage(.operation_cancelled)]), partial: true)
            } catch {
                throw GatheredActionError(ProductMessage(.operation_delete_failed,
                    messages: ["detail": detail(error)]), partial: target.isDirectory)
            }
        case .trash:
            try await check(target, revalidate)
            // The Shell's Recycle Bin takes a path. The object stays open
            // (attributes only, which blocks nobody) and the Shell checks it
            // again as it takes the item. No permanent-delete fallback.
            let held = try target.hold()
            guard let path = target.win32Path else {
                throw GatheredActionError(ProductMessage(.operation_invalid_name))
            }
            // The Shell sees cancellation only as it is about to take the item.
            let cancel = RecycleCancel()
            let outcome = await withTaskCancellationHandler {
                recycle(path, target, cancel.flag)
            } onCancel: {
                du_windows_recycle_cancel(cancel.flag)
            }
            withExtendedLifetime(held) {}
            switch Int(outcome.result) {
            case Int(DU_RECYCLE_DONE):
                return
            case Int(DU_RECYCLE_CANCELLED):
                throw CancellationError()
            case Int(DU_RECYCLE_REFUSED):
                throw GatheredActionError(ProductMessage(.operation_recycle_unavailable))
            case Int(DU_RECYCLE_CHANGED):
                throw changed
            default:
                throw GatheredActionError(ProductMessage(.operation_recycle_failed,
                    messages: ["detail": resultText(outcome.hresult)]))
            }
        case .move:
            guard let destination else {
                throw GatheredActionError(ProductMessage(.operation_choose_destination))
            }
            try await move(target, folderPath: destination,
                           revalidate: revalidate, decide: decide)
        }
    }

    private static func check(_ target: WindowsGatheredTarget, _ revalidate: @Sendable () async throws -> Void) async throws {
        try Task.checkCancellation()
        try await revalidate()
        try Task.checkCancellation()
        _ = try target.hold()
    }

    /// `name` with the shared copy suffix, before a file's extension.
    static func copyName(_ name: [UInt16], directory: Bool, number: Int) -> [UInt16] {
        var base = name
        var ext: [UInt16] = []
        if !directory, let dot = name.lastIndex(of: 0x2e), dot > 0, dot < name.count - 1 {
            base = Array(name[..<dot])
            ext = Array(name[dot...])
        }
        let names = copyNames.withLock { $0 }
        let suffix = number == 1 ? names.suffix : names.number.replacingOccurrences(of: "{number}", with: String(number))
        return base + Array(suffix.utf16) + ext
    }

    /// The `operation.copy-suffix` and `operation.copy-number` text in the UI
    /// language, which the frontend sets; English until it does.
    public static let copyNames = Mutex((suffix: ProductMessageKey.operation_copy_suffix.english,
                                         number: ProductMessageKey.operation_copy_number.english))

    /// The first free copy name in `folder`. Stops at a name that cannot be
    /// inspected, such as one too long, and after 10,000 names.
    static func keepBothName(
        in folder: HANDLE, _ name: [UInt16], directory: Bool, adapter: WindowsMetadataAdapter
    ) throws -> [UInt16] {
        for number in 1 ... 10_000 {
            try Task.checkCancellation()
            let candidate = copyName(name, directory: directory, number: number)
            if try probe(folder, candidate, adapter: adapter) == nil { return candidate }
        }
        throw GatheredActionError(ProductMessage(.operation_inspect_destination,
            messages: ["detail": WindowsSystemError(code: DWORD(ERROR_ALREADY_EXISTS)).productMessage]))
    }

    /// The object named `name` in `folder`, or nil when there is none.
    private static func probe(
        _ folder: HANDLE, _ name: [UInt16], adapter: WindowsMetadataAdapter
    ) throws -> WindowsHandleLease? {
        do {
            return WindowsHandleLease(try adapter.openRelativeObject(
                parent: folder, component: name, access: 0, kind: .any))
        } catch let error as WindowsSystemError where error.isNotFound {
            return nil
        } catch {
            throw failure(error, .operation_inspect_destination)
        }
    }

    /// The chosen destination, opened as chosen (an alias is resolved once)
    /// and held for the whole Move.
    private struct Folder {
        let path: String
        let handle: WindowsHandleLease
        let fileSystem: WindowsFileSystemKind
        let state: WindowsObjectState

        init(_ path: String, adapter: WindowsMetadataAdapter) throws {
            let opened = path.withWindowsWideString {
                CreateFileW($0, DWORD(FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE),
                            DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil,
                            DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil)
            }
            guard opened != INVALID_HANDLE_VALUE, let opened else {
                throw GatheredActionError(ProductMessage(.operation_inspect_destination,
                    messages: ["detail": WindowsSystemError.last().productMessage]))
            }
            self.path = path
            handle = WindowsHandleLease(opened)
            fileSystem = Self.identityKind(opened, path: path)
            do {
                state = try adapter.objectState(opened, fileSystem: fileSystem)
            } catch {
                throw GatheredActionError(ProductMessage(.operation_inspect_destination,
                    messages: ["detail": detail(error)]))
            }
            guard state.isDirectory else {
                throw GatheredActionError(ProductMessage(.operation_destination_not_folder))
            }
        }

        /// How the destination volume reports identities, matching the
        /// scanner: file indexes on a share, whatever its server's
        /// filesystem; file IDs on NTFS and ReFS; file indexes elsewhere.
        private static func identityKind(_ handle: HANDLE, path: String) -> WindowsFileSystemKind {
            var volume = [WCHAR](repeating: 0, count: 512)
            let resolved = path.withWindowsWideString { input in
                volume.withUnsafeMutableBufferPointer { GetVolumePathNameW(input, $0.baseAddress, DWORD($0.count)) }
            }
            if resolved, volume.withUnsafeBufferPointer({ GetDriveTypeW($0.baseAddress) }) == UINT(DRIVE_REMOTE) {
                return .network
            }
            var name = [WCHAR](repeating: 0, count: 32)
            let named = name.withUnsafeMutableBufferPointer {
                GetVolumeInformationByHandleW(handle, nil, 0, nil, nil, nil, $0.baseAddress, DWORD($0.count))
            }
            let value = named ? String(decoding: name.prefix { $0 != 0 }, as: UTF16.self) : ""
            return value == "NTFS" || value == "ReFS" ? .ntfs : .fat32
        }

        /// The chosen path still names the held folder.
        func revalidate(adapter: WindowsMetadataAdapter) throws {
            let current = try Folder(path, adapter: adapter)
            guard current.state.identity == state.identity else { throw changed }
        }
    }

    private static func holdReplacement(
        _ folder: Folder, _ name: [UInt16], _ identity: WindowsMutationIdentity, adapter: WindowsMetadataAdapter
    ) throws -> WindowsHandleLease {
        do {
            let handle = WindowsHandleLease(try adapter.openRelativeObject(
                parent: folder.handle.value, component: name, access: DWORD(DELETE), kind: .file))
            let current = try WindowsMutationIdentity.capture(handle.value, adapter: adapter, fileSystem: folder.fileSystem)
            guard identity.matches(current) else { throw changed }
            return handle
        } catch {
            throw failure(error, .operation_inspect_destination)
        }
    }

    /// Renames the open `item` to `name` in the folder, never over an
    /// existing name. A confirmed replacement, held open, is first renamed
    /// aside and deleted only once the item is in place; if the item can't
    /// be put in place, the replacement is renamed back. If that fails too,
    /// it stays aside, never over what took its name, and the partial outcome
    /// names it.
    private static func commit(
        _ item: HANDLE, into folder: Folder, name: [UInt16], replacing replaced: WindowsHandleLease?,
        adapter: WindowsMetadataAdapter
    ) throws {
        guard let replaced else {
            try adapter.rename(item, into: folder.handle.value, name: name)
            return
        }
        let aside = Array((".diskit-replaced-" + UUID().uuidString).utf16)
        try adapter.rename(replaced.value, into: folder.handle.value, name: aside)
        do {
            try stagedMoveBarrier?(.commit)
            try adapter.rename(item, into: folder.handle.value, name: name)
        } catch {
            do {
                try stagedMoveBarrier?(.restore)
                try adapter.rename(replaced.value, into: folder.handle.value, name: name)
            } catch let restoration {
                throw keeping(folder.path, aside, restoration, after: error)
            }
            throw error
        }
        do {
            try adapter.dispose(replaced.value)
        } catch {
            throw GatheredActionError(ProductMessage(.operation_delete_failed,
                messages: ["detail": detail(error)]), partial: true)
        }
    }

    private static func move(
        _ target: WindowsGatheredTarget, folderPath: String,
        revalidate: @Sendable () async throws -> Void, decide: Decide
    ) async throws {
        let adapter = target.adapter
        let folder = try Folder(folderPath, adapter: adapter)
        do {
            let source = try target.hold()
            if target.isDirectory {
                let sourcePath: WindowsCanonicalPath, folderCanonical: WindowsCanonicalPath
                do {
                    sourcePath = try adapter.canonicalPath(source.target.value)
                    folderCanonical = try adapter.canonicalPath(folder.handle.value)
                } catch {
                    throw failure(error, .operation_inspect_destination)
                }
                guard !sourcePath.contains(folderCanonical) else {
                    throw GatheredActionError(ProductMessage(.operation_descendant))
                }
            }
            if let parent = source.parent,
               try adapter.objectState(parent.value, fileSystem: target.fileSystem).identity == folder.state.identity {
                throw GatheredActionError(ProductMessage(.operation_same_folder), skipped: true)
            }
        } catch {
            throw failure(error, .operation_inspect_item)
        }

        var name = target.leaf
        var replacement: WindowsMutationIdentity?
        if let existing = try probe(folder.handle.value, name, adapter: adapter) {
            let captured = try? WindowsMutationIdentity.capture(existing.value, adapter: adapter, fileSystem: folder.fileSystem)
            if let captured, captured.state.identity == target.identity.state.identity {
                throw GatheredActionError(ProductMessage(.operation_same_identity), skipped: true)
            }
            let allowed = !target.isDirectory && captured.map {
                !$0.isDirectory && ($0.state.reparseKind == .ordinary || $0.state.reparseKind == .metadataOnly)
            } == true
            let choice = try await decide(.collision, target.name, target.isDirectory, allowed)
            switch choice {
            case .cancel: throw CancellationError()
            case .skip: throw GatheredActionError(ProductMessage(.operation_skipped), skipped: true)
            case .keepBoth:
                name = try keepBothName(in: folder.handle.value, name, directory: target.isDirectory, adapter: adapter)
            case .replace:
                guard allowed, let captured else {
                    throw GatheredActionError(ProductMessage(.operation_replace_unavailable))
                }
                replacement = captured
            case .delete: throw GatheredActionError(ProductMessage(.operation_invalid_decision))
            }
        }

        try Task.checkCancellation()
        try await revalidate()
        try Task.checkCancellation()
        if target.identity.state.identity.volumeSerialNumber == folder.state.identity.volumeSerialNumber {
            let source = try target.hold(access: DWORD(DELETE))
            try folder.revalidate(adapter: adapter)
            let replaced = try replacement.map { try holdReplacement(folder, name, $0, adapter: adapter) }
            do {
                try commit(source.target.value, into: folder, name: name, replacing: replaced, adapter: adapter)
                return
            } catch let error as WindowsSystemError where error.code == DWORD(ERROR_NOT_SAME_DEVICE) {
                // Another volume behind the same serial; the staged copy moves across it.
            } catch let error as GatheredActionError {
                throw error
            } catch {
                throw failure(error, .operation_move_item)
            }
        }
        try await stagedMove(target, into: folder, name: name, replacement: replacement, revalidate: revalidate)
    }

    /// Copies onto the destination volume in a stage folder, reading only
    /// the source objects held since the walk, and commits only after
    /// revalidating the source (a folder's whole tree) and a confirmed
    /// replacement. It then locks the source objects that were copied and
    /// removes only those; anything else leaves a partial Move with the
    /// source kept.
    private static func stagedMove(
        _ target: WindowsGatheredTarget, into folder: Folder, name: [UInt16],
        replacement: WindowsMutationIdentity?, revalidate: @Sendable () async throws -> Void
    ) async throws {
        let adapter = target.adapter
        var manifest: WindowsTreeManifest?
        let source: WindowsWalkedTarget, contents: WindowsHandleLease
        func reader(_ walked: WindowsWalkedTarget) throws -> WindowsHandleLease {
            try WindowsTreeManifest.reader(of: walked.target, state: walked.state, name: target.leaf,
                                           in: walked.parent?.value, adapter: adapter, fileSystem: target.fileSystem)
        }
        do {
            // A folder's read access lists it; the copy reads its streams too.
            source = try target.hold(access: DWORD(FILE_READ_DATA | FILE_READ_EA))
            contents = try reader(source)
            manifest = target.isDirectory ? try WindowsTreeManifest.capture(
                contents.value, adapter: adapter, fileSystem: target.fileSystem) : nil
        } catch {
            throw failure(error, .operation_inspect_item)
        }
        let stageName = Array((".diskit-move-" + UUID().uuidString).utf16)
        let stage: WindowsHandleLease
        do {
            stage = WindowsHandleLease(try adapter.openRelativeObject(
                parent: folder.handle.value, component: stageName,
                access: DWORD(DELETE | FILE_LIST_DIRECTORY | FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY),
                kind: .directory, disposition: ULONG(FILE_CREATE)))
        } catch {
            throw failure(error, .operation_move_item)
        }
        // Cleanup follows any outcome, cancellation included, and is never
        // cut short. A stage that survives it has changed the disk, so its
        // location is reported with the outcome.
        var primary: Error?
        do {
            let itemName = Array("item".utf16)
            do {
                // One buffer carries every copied item's data.
                var buffer = [UInt8](unzeroedCount: 64 * 1_024)
                try copy(contents.value, entries: manifest?.entries, path: [], into: stage.value, name: itemName,
                         fileSystems: (target.fileSystem, folder.fileSystem), adapter: adapter, buffer: &buffer)
            } catch let error as GatheredActionError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw failure(error, .operation_move_item)
            }

            try Task.checkCancellation()
            try await revalidate()
            try Task.checkCancellation()
            do {
                let current = try target.hold()
                if let manifest {
                    let listing = try reader(current)
                    try manifest.revalidate(listing.value, adapter: adapter, fileSystem: target.fileSystem)
                }
            } catch {
                throw failure(error, .operation_inspect_item)
            }
            try folder.revalidate(adapter: adapter)
            let replaced = try replacement.map { try holdReplacement(folder, name, $0, adapter: adapter) }
            do {
                let staged = WindowsHandleLease(try adapter.openRelativeObject(
                    parent: stage.value, component: itemName, access: DWORD(DELETE),
                    kind: target.isDirectory ? .directory : .file))
                try commit(staged.value, into: folder, name: name, replacing: replaced, adapter: adapter)
            } catch let error as GatheredActionError {
                throw error
            } catch {
                throw failure(error, .operation_commit_move)
            }
            do {
                // Cancellation after commit is partial success, never silent loss
                // of the fact that the destination now exists.
                try Task.checkCancellation()
                try await revalidate()
                try Task.checkCancellation()
                let locked = try target.hold(access: DWORD(DELETE), share: DWORD(FILE_SHARE_READ))
                var removals = try manifest?.lock(locked.target.value, adapter: adapter, fileSystem: target.fileSystem) ?? []
                // The copy's handles close first: without POSIX delete, a removed
                // entry leaves its folder only when its last handle closes.
                manifest = nil
                removals.reverse()
                while let entry = removals.popLast() {
                    try stagedMoveBarrier?(.removal(entry.path))
                    try adapter.dispose(entry.handle.value)
                }
                try stagedMoveBarrier?(.removal([]))
                try adapter.dispose(locked.target.value)
            } catch {
                throw GatheredActionError(ProductMessage(.operation_partial_move,
                    messages: ["detail": detail(error)]), partial: true)
            }
        } catch { primary = error }
        do {
            try adapter.deleteContents(of: stage.value, fileSystem: folder.fileSystem, cleanup: true)
            try adapter.dispose(stage.value)
        } catch {
            throw keeping(folder.path, stageName, error, after: primary)
        }
        if let primary { throw primary }
    }

    /// Copies the held `source` into `folder` as `name`: a file, or a folder
    /// with the held `entries` beneath it, each with its streams. Every read
    /// goes through a held handle, never a path, so a link planted at any
    /// name after the walk is never followed or read.
    private static func copy(
        _ source: HANDLE, entries: [WindowsTreeManifest.Entry]?, path: [UInt16],
        into folder: HANDLE, name: [UInt16],
        fileSystems: (source: WindowsFileSystemKind, destination: WindowsFileSystemKind),
        adapter: WindowsMetadataAdapter, buffer: inout [UInt8]
    ) throws {
        try Task.checkCancellation()
        try stagedMoveBarrier?(.copy(path))
        let created = WindowsHandleLease(try adapter.openRelativeObject(
            parent: folder, component: name,
            access: DWORD(FILE_WRITE_DATA | FILE_APPEND_DATA | FILE_WRITE_EA | FILE_WRITE_ATTRIBUTES),
            kind: entries == nil ? .file : .directory, disposition: ULONG(FILE_CREATE)))
        for entry in entries ?? [] {
            try copy(entry.contents.value, entries: entry.children,
                     path: path.isEmpty ? entry.name : path + [0x5c] + entry.name,
                     into: created.value, name: entry.name, fileSystems: fileSystems, adapter: adapter,
                     buffer: &buffer)
        }
        // After a folder's entries, whose creation changes its times.
        try copyStreams(from: source, to: created.value, fileSystems: fileSystems, buffer: &buffer)
    }

    /// Copies a file's or folder's data, named streams and extended
    /// attributes, then its attributes and timestamps, between open handles.
    /// The backup API reads each stream relative to `source`, never by path.
    /// A named stream the destination does not end up holding, by name and
    /// size, refuses the copy rather than being lost, except that a
    /// destination holding no named streams (FAT32, exFAT, some shares) drops
    /// the `WindowsMetadataStream` ones. Security, object IDs, reparse data,
    /// compression, encryption and the rest stay behind. `buffer`, the
    /// action's, carries the data; BackupRead fills what the copy uses.
    private static func copyStreams(
        from source: HANDLE, to destination: HANDLE,
        fileSystems: (source: WindowsFileSystemKind, destination: WindowsFileSystemKind),
        buffer: inout [UInt8]
    ) throws {
        var readContext: LPVOID?, writeContext: LPVOID?
        func release() {
            var ignored: DWORD = 0
            if readContext != nil { _ = BackupRead(source, nil, 0, &ignored, true, false, &readContext) }
            if writeContext != nil { _ = BackupWrite(destination, nil, 0, &ignored, true, false, &writeContext) }
            readContext = nil
            writeContext = nil
        }
        defer { release() }
        // Read from the destination's volume only once a named stream is met.
        var holdsStreams: Bool?
        func destinationHoldsStreams() throws -> Bool {
            if let holdsStreams { return holdsStreams }
            var flags: DWORD = 0
            guard GetVolumeInformationByHandleW(destination, nil, 0, nil, nil, &flags, nil, 0) else {
                throw WindowsSystemError.last()
            }
            let holds = flags & DWORD(FILE_NAMED_STREAMS) != 0
            holdsStreams = holds
            return holds
        }
        var dropped: [[UInt16]] = []
        // Reads up to `count` bytes, fewer only at the end of the backup data.
        func read(_ count: Int) throws -> Int {
            var total = 0
            while total < count {
                var done: DWORD = 0
                let succeeded = buffer.withUnsafeMutableBufferPointer {
                    BackupRead(source, $0.baseAddress! + total, DWORD(count - total), &done, false, false,
                               &readContext)
                }
                guard succeeded else { throw WindowsSystemError.last() }
                if done == 0 { break }
                total += Int(done)
            }
            return total
        }
        func write(_ count: Int) throws {
            var done: DWORD = 0
            let succeeded = buffer.withUnsafeMutableBufferPointer {
                BackupWrite(destination, $0.baseAddress, DWORD(count), &done, false, false, &writeContext)
            }
            guard succeeded else { throw WindowsSystemError.last() }
            guard Int(done) == count else { throw WindowsSystemError(code: DWORD(ERROR_WRITE_FAULT)) }
        }
        let headerSize = 20 // WIN32_STREAM_ID up to its name
        while true {
            try Task.checkCancellation()
            let header = try read(headerSize)
            if header == 0 { break }
            guard header == headerSize else { throw WindowsSystemError(code: DWORD(ERROR_HANDLE_EOF)) }
            let (id, size, nameSize) = buffer.withUnsafeBytes {
                ($0.loadUnaligned(as: UInt32.self), $0.loadUnaligned(fromByteOffset: 8, as: Int64.self),
                 $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
            }
            var keep = keptStreams.contains(DWORD(id))
            var remaining = Int64(nameSize) + size
            if keep, id == DWORD(BACKUP_ALTERNATE_DATA), try !destinationHoldsStreams() {
                let count = Int(nameSize)
                guard count <= buffer.count, try read(count) == count else {
                    throw WindowsSystemError(code: DWORD(ERROR_HANDLE_EOF))
                }
                let name = buffer.withUnsafeBytes { raw in
                    (0..<count / 2).map { raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self) }
                }
                guard WindowsMetadataStream.isDroppable(name) else { throw WindowsSystemError(code: DWORD(ERROR_NOT_SUPPORTED)) }
                dropped.append(name)
                keep = false
                remaining = size
            }
            if keep { try write(headerSize) }
            while remaining > 0 {
                try Task.checkCancellation()
                let chunk = Int(min(remaining, Int64(buffer.count)))
                guard try read(chunk) == chunk else { throw WindowsSystemError(code: DWORD(ERROR_HANDLE_EOF)) }
                if keep { try write(chunk) }
                remaining -= Int64(chunk)
            }
        }
        // Closing the last stream written could set the times again.
        release()
        guard try WindowsMutationIdentity.namedStreams(destination, fileSystem: fileSystems.destination)
            == WindowsMutationIdentity.namedStreams(source, fileSystem: fileSystems.source)
                .filter({ !dropped.contains($0.name) })
        else { throw WindowsSystemError(code: DWORD(ERROR_NOT_SUPPORTED)) }
        var basic = FILE_BASIC_INFO()
        guard GetFileInformationByHandleEx(
            source, FileBasicInfo, &basic, DWORD(MemoryLayout.size(ofValue: basic))
        ) else { throw WindowsSystemError.last() }
        basic.ChangeTime.QuadPart = 0
        basic.FileAttributes &= DWORD(FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM
            | FILE_ATTRIBUTE_ARCHIVE | FILE_ATTRIBUTE_TEMPORARY | FILE_ATTRIBUTE_NOT_CONTENT_INDEXED)
        guard SetFileInformationByHandle(
            destination, FileBasicInfo, &basic, DWORD(MemoryLayout.size(ofValue: basic))
        ) else { throw WindowsSystemError.last() }
    }

    /// The backup streams a copy writes.
    private static let keptStreams: Set<DWORD> = [
        DWORD(BACKUP_DATA), DWORD(BACKUP_ALTERNATE_DATA), DWORD(BACKUP_EA_DATA), DWORD(BACKUP_SPARSE_BLOCK),
    ]

    /// An adapter or system error as the product message for `key`; a
    /// missing or replaced object reads as changed.
    static func failure(_ error: Error, _ key: ProductMessageKey) -> Error {
        switch error {
        case is CancellationError, is GatheredActionError:
            return error
        case let error as WindowsSystemError where error.isNotFound:
            return changed
        case WindowsAdapterError.rootReplaced, WindowsAdapterError.rootUnavailable:
            return changed
        case is WindowsAdapterInvariant:
            return GatheredActionError(ProductMessage(.operation_invalid_name))
        default:
            return GatheredActionError(ProductMessage(key, messages: ["detail": detail(error)]))
        }
    }

    /// A partial outcome for `name` left in the folder at `folder` for
    /// `error`: a stage its cleanup could not remove, or a replacement that
    /// could not be renamed back. It names it after `primary`, the Move's own
    /// error or cancellation, if any.
    static func keeping(_ folder: String, _ name: [UInt16], _ error: Error, after primary: Error?) -> Error {
        let separator = folder.hasSuffix("\\") || folder.hasSuffix("/") ? "" : "\\"
        let stage = ProductMessage(.operation_kept_item,
            arguments: ["path": folder + separator + String(decoding: name, as: UTF16.self)],
            messages: ["detail": detail(error)])
        return GatheredActionError(ProductMessage(.operation_failed, messages: ["detail": primary.map {
            ProductMessage(.list_join_sentence, messages: ["first": detail($0), "second": stage])
        } ?? stage]), partial: true)
    }

    static func detail(_ error: Error) -> ProductMessage {
        switch error {
        case is CancellationError: ProductMessage(.operation_cancelled)
        case let error as GatheredActionError: error.localizedMessage ?? ProductMessage(error: error)
        default: ProductMessage(error: error)
        }
    }

    private static func resultText(_ hresult: Int32) -> ProductMessage {
        let value = UInt32(bitPattern: hresult)
        if value & 0xffff_0000 == 0x8007_0000 { return WindowsSystemError(code: DWORD(value & 0xffff)).productMessage }
        return ProductMessage(.error_hresult, arguments: ["code": "0x" + String(value, radix: 16, uppercase: true)])
    }
}
